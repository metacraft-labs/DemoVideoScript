#!/usr/bin/env bash
# tests/release_web_has_no_test_hook.sh <notes_web.js> — fails when a build of the
# conformance application's web page carries its test-only input hook
# (`-d:notesTestHooks`: every input held before it is handled). The hook
# emulates a loaded host for a test; a release page must not be able to hold
# input at all. It looks for the marker string only the hook contains, and for
# the hook's define name, which the compiler would otherwise keep in no form.
set -euo pipefail
js="${1:?usage: release_web_has_no_test_hook.sh <notes_web.js>}"
[ -s "${js}" ] || {
	echo "release-web: ${js} is missing or empty" >&2
	exit 2
}
if grep -qF 'notesTestHooks' "${js}"; then
	echo "release-web: ${js} carries the test-only input hook (notesTestHooks):" >&2
	grep -oF 'notesTestHooks: input held before handling' "${js}" | head -1 >&2 || true
	exit 1
fi
echo "release-web: ${js} carries no test-only input hook"
