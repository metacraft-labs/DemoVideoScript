## Justfile - DemoVideoScript.
##
## Build outputs go under BUILD_DIR (default: build/, ignored by git).

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

alias t := test
alias fmt := format

build_dir := env_var_or_default("BUILD_DIR", "build")
dvs := build_dir / "bin/dvs"
uxs := build_dir / "bin/uxs"
nim_flags := "--hints:off --styleCheck:usages --styleCheck:error --path:src"
unit_suites := "test_grammar test_yaml test_predicates test_regex test_pacing test_surface test_notes_core"
bin := build_dir / "bin"

# Build `dvs` (and its `uxs` alias), the reference backend (`dvs-refapp` over JSON lines, `dvs-ref`
# with it in process) and the deliberately broken backend the transport tests
# use. The test suites never build these themselves.
build:
    @mkdir -p {{bin}}
    nim c {{nim_flags}} -d:release --nimcache:{{build_dir}}/nimcache/dvs -o:{{dvs}} src/dvs.nim
    ln -sf dvs {{uxs}}
    nim c {{nim_flags}} -d:release --nimcache:{{build_dir}}/nimcache/dvs-refapp -o:{{bin}}/dvs-refapp conformance/refapp/dvs_refapp.nim
    nim c {{nim_flags}} -d:release --nimcache:{{build_dir}}/nimcache/dvs-ref -o:{{bin}}/dvs-ref conformance/refapp/dvs_ref.nim
    nim c {{nim_flags}} --nimcache:{{build_dir}}/nimcache/broken-backend -o:{{bin}}/broken-backend tests/support/broken_backend.nim
    nim c {{nim_flags}} -d:release --nimcache:{{build_dir}}/nimcache/notes-tui -o:{{bin}}/notes-tui conformance/app/notes_tui.nim
    just build-web

# The conformance application's native-window build (Linux, X11).
build-x11:
    @mkdir -p {{bin}}
    nim c {{nim_flags}} -d:release --nimcache:{{build_dir}}/nimcache/notes-x11 -o:{{bin}}/notes-x11 conformance/app/notes_x11.nim

# The conformance application's web build: build/web/{index.html,notes_web.js}.
build-web:
    @mkdir -p {{build_dir}}/web
    nim js {{nim_flags}} -d:release --nimcache:{{build_dir}}/nimcache/notes-web -o:{{build_dir}}/web/notes_web.js conformance/app/notes_web.nim
    cp conformance/app/web/index.html {{build_dir}}/web/index.html

# The release web page carries no test-only input hook (`-d:notesTestHooks`).
check-release-web: build-web
    bash tests/release_web_has_no_test_hook.sh {{build_dir}}/web/notes_web.js

# A test build of the web page that handles its input one event every `ms`, as
# a loaded host can (the hook `check-release-web` keeps out of releases).
build-web-delayed ms="600":
    @mkdir -p {{build_dir}}/web-delayed
    nim js {{nim_flags}} -d:release -d:notesTestHooks -d:notesHandleDelayMs={{ms}} --nimcache:{{build_dir}}/nimcache/notes-web-delayed -o:{{build_dir}}/web-delayed/notes_web.js conformance/app/notes_web.nim
    cp conformance/app/web/index.html {{build_dir}}/web-delayed/index.html

# The web page in node over a minimal DOM: its pending-input count, and a
# double-click, at once and with every input held 600 ms (tests/web_page_test.mjs).
test-web-page: build-web (build-web-delayed "600")
    node tests/web_page_test.mjs {{build_dir}}/web/notes_web.js
    node tests/web_page_test.mjs {{build_dir}}/web-delayed/notes_web.js --held 600

# Unit suites, the command-line suite against the built binary, and the
# schema/parser agreement check against independent reference implementations.
test: build check-release-web test-web-page test-mutation-engine test-unit test-cli test-schema-agreement test-neutrality-self test-neutrality test-runner test-recordings test-protocol test-conformance test-actions

# The mutation engine's fail-safes: a red clean run, a hanging arm and its limit.
test-mutation-engine:
    python3 tests/mutation/test_mutation_engine.py

test-unit:
    @mkdir -p {{build_dir}}/test-bin
    @for t in {{unit_suites}}; do \
      echo "== $t"; \
      nim c -r {{nim_flags}} --nimcache:{{build_dir}}/nimcache/$t -o:{{build_dir}}/test-bin/$t tests/$t.nim; \
    done

# The command-line suite needs the binary; `test` builds it first.
test-cli:
    @mkdir -p {{build_dir}}/test-bin
    DVS_BIN={{dvs}} nim c -r {{nim_flags}} --nimcache:{{build_dir}}/nimcache/test_cli -o:{{build_dir}}/test-bin/test_cli tests/test_cli.nim

# The runner against the reference backend, in process and over JSON lines.
test-runner:
    DVS_BIN_DIR={{bin}} nim c -r {{nim_flags}} --nimcache:{{build_dir}}/nimcache/test_runner -o:{{build_dir}}/test-bin/test_runner tests/test_runner.nim
    DVS_BIN_DIR={{bin}} nim c -r {{nim_flags}} --nimcache:{{build_dir}}/nimcache/test_inputs -o:{{build_dir}}/test-bin/test_inputs tests/test_inputs.nim
    DVS_BIN_DIR={{bin}} nim c -r {{nim_flags}} --nimcache:{{build_dir}}/nimcache/test_orphans -o:{{build_dir}}/test-bin/test_orphans tests/test_orphans.nim

# Recordings, retention, lanes, deterministic captures and citations (§9).
test-recordings:
    @mkdir -p {{build_dir}}/test-bin
    DVS_BIN_DIR={{bin}} nim c -r {{nim_flags}} --nimcache:{{build_dir}}/nimcache/test_recordings -o:{{build_dir}}/test-bin/test_recordings tests/test_recordings.nim

# Every protocol message, both directions, against the published schema.
test-protocol:
    python3 tests/protocol_conformance.py {{dvs}} conformance/pack/notes-app.pack.yaml "cmd:{{bin}}/dvs-refapp" conformance/scenarios/*.yaml

# The conformance suite (fast and realistic) with every planted defect.
test-conformance:
    {{bin}}/dvs-ref conformance --pack conformance/pack/notes-app.pack.yaml --backend "cmd:{{bin}}/dvs-refapp" \
      --defect stale-read="cmd:{{bin}}/dvs-refapp --defect=stale-read" \
      --defect off-by-one="cmd:{{bin}}/dvs-refapp --defect=off-by-one" \
      --defect early-sync="cmd:{{bin}}/dvs-refapp --defect=early-sync" \
      --defect read-side-effect="cmd:{{bin}}/dvs-refapp --defect=read-side-effect" \
      conformance/scenarios/*.yaml

test-schema-agreement:
    python3 tests/schema_agreement.py {{dvs}}

# The neutrality scan must fail on a planted word, or it checks nothing.
test-neutrality-self:
    #!/usr/bin/env bash
    set -euo pipefail
    planted=$(mktemp --suffix=.md)
    trap 'rm -f "$planted"' EXIT
    echo "Click the editor pane." > "$planted"  # neutrality: allow (the planted word of the self-test)
    if bash tests/neutrality_scan.sh "$planted" >/dev/null 2>&1; then
      echo "neutrality scan did not catch a planted word" >&2; exit 1
    fi
    echo "neutrality scan catches a planted word"

lint: lint-schemas lint-nim lint-corpus lint-neutrality lint-nix

# The committed schemas equal the generator's output.
lint-schemas:
    python3 tools/generate_schemas.py --check

lint-nim:
    nim check {{nim_flags}} src/dvs.nim
    nim check {{nim_flags}} src/uxs.nim
    @for t in {{unit_suites}} test_cli test_runner; do nim check {{nim_flags}} tests/$t.nim; done
    nim check {{nim_flags}} conformance/refapp/dvs_ref.nim

# The conformance corpus lints clean against its pack.
lint-corpus: build
    {{dvs}} lint --pack conformance/pack/notes-app.pack.yaml conformance/scenarios/*.yaml

lint-neutrality:
    bash tests/neutrality_scan.sh

# The neutrality scan over every tracked file, as a test: the self-test alone
# shows the scan works, not that the tree passes it.
test-neutrality: lint-neutrality

lint-nix:
    nixfmt --check flake.nix

format: format-nix format-schemas

format-nix:
    nixfmt flake.nix

format-schemas:
    python3 tools/generate_schemas.py

clean:
    rm -rf {{build_dir}}

# The upload-failed-runs action's collect step, on real recordings (needs ffmpeg).
test-actions:
    bash tests/upload_failed_runs_test.sh
