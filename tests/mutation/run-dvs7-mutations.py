#!/usr/bin/env python3
"""DVS-7 verification gate: test-run recordings and documentation captures.

Each arm is a defect in where a recording goes, which runs are kept, what a
deterministic capture checks, how a citation resolves, how a lane judges its
runs, what a passing run keeps of its captures, a stage call's time limit, or
how long the settle after an input waits while the application is still
changing;
the kill command builds the binaries and runs the recordings suite (real runs
of the reference backend, in process and over JSON lines).
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mutation_engine import Arm, main  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
REC = "src/demo_video_script/recordings.nim"
CLI = "src/demo_video_script/cli.nim"
R = "src/demo_video_script/runner.nim"
J = "src/demo_video_script/jsonlines.nim"
E = "src/demo_video_script/eval.nim"

ARMS = [
    Arm("C1", REC, "    if k < policy.runs: continue", "    if k < policy.runs - 1: continue",
        "retention keeping one run too few"),
    Arm("C2", REC, "    if r.failed and r.started >= horizon: continue", "    discard horizon",
        "retention deleting a failure younger than the horizon"),
    Arm("C3", CLI, "      group = runGroupDir(buildDir, sc.name, name)",
        "      group = runGroupDir(getTempDir(), sc.name, name)",
        "a recording written outside the build directory"),
    Arm("C4", REC, "    if d.isInside(loc):", "    if false:",
        "a recording allowed into a shared state directory"),
    Arm("C5", R, "    elif readFile(f) != readFile(g):", "    elif false:",
        "a volatile region ignored"),
    Arm("C6", R, "          args[\"mask\"] = r.pinnedInstances()\n",
        "          discard\n", "a declared volatile region not masked"),
    Arm("C7", R, "    let took = (if opts.deterministic: 0.0 else: sr.endMs - sr.startMs)",
        "    let took = sr.endMs - sr.startMs", "the machine's time in a deterministic timeline"),
    Arm("C8", REC, '    if s{"kind"}.getStr == "capture" and s{"name"}.getStr == capture:',
        '    if s{"kind"}.getStr == "capture":', "a citation resolved without its capture name"),
    Arm("C9", CLI, "      of roUnsupported:\n        if applicable:",
        "      of roUnsupported:\n        if false:",
        "a lane passing an unexpected unsupported"),
    Arm("C10", R, '        writeFile(opts.runDir / "failure" / "backend.log",',
        '        if false: writeFile(opts.runDir / "failure" / "backend.log",',
        "a failure bundle without the backend's log"),
    Arm("C11", R, "    elif opts.runDir != \"\" and dirExists(opts.runDir) and r.captureFiles.len > 0:",
        "    elif false:", "a passing run's captures deleted with its recording"),
    Arm("C12", R, "    if f.absolutePath.normalizedPath notin keep: removeFile(f)", "    discard f",
        "a passing run's recording kept beside its captures"),
    Arm("C13", J, '    let limit = (if args != nil and args{"$timeoutMs"}.getInt(0) > 0: args["$timeoutMs"].getInt',
        "    let limit = (if false: 0", "a stage call's limit ignored"),
    Arm("C14", R, '        args["$timeoutMs"] = %opts.stageTimeoutMs\n', "",
        "the stage not given its time limit"),
    Arm("C15", CLI, "                                                  stageTimeoutMs: stageTimeoutMs))",
        "                                                  stageTimeoutMs: 0))",
        "a lane's stage-timeout ignored"),
    Arm("C16", R, "  if r.b.awaitProgress == nil:\n", "  if true:\n",
        "reported progress ignored: the settle fails at the settle timeout, as the fixed bound did"),
    Arm("C17", R, "    if r.ms - started >= float(r.opts.settleCapMs):",
        "    if false:", "no settle cap: an application still changing is waited on without end"),
    Arm("C18", J, 'AwaitOutcome(met: j{"met"}.getBool, progress: j{"progress"}.getBool,',
        'AwaitOutcome(met: j{"met"}.getBool, progress: false,',
        "a backend's reported progress dropped by the JSON-lines client"),
    Arm("C19", CLI, "                                                  settleCapMs: settleCapMs,\n", "",
        "a lane's settle-cap ignored"),
    Arm("C20", J, ', reason: j{"reason"}.getStr)', ")",
        "the backend's reading of a settle dropped by the JSON-lines client"),
    Arm("C21", R, '" ms after the input" & (if o.reason.len > 0:', '" ms after the input" & (if false:',
        "the settle cap's message ignoring what the backend last saw"),
    Arm("C22", R, "    if r.ms > deadline: r.overran(timeout, waitStart, checkStart, last)\n", "",
        "a check still in flight at a wait's deadline passing the wait (the overrun ignored)"),
    Arm("C23", E, "    # one child at a time, stopping at the first that decides\n",
        "    discard env.children.countAll(p.ofRole)\n",
        "a quantifier reading every child before it decides (some/every/none not lazy)"),
    Arm("C24", E, "      while have <= n and env.children.childAt(p.lhs.countRole, have).isSome: inc have\n",
        "      have = min(env.children.countAll(p.lhs.countRole), n + 1)\n",
        "a count compared with a number reading every child"),
    Arm("C25", REC, '    if (o.get.mode and Mode(0o002)) != Mode(0): return ""   # a directory everyone writes to\n',
        "", "a user's directory under one everyone writes to (/var/tmp) taken as private"),
    Arm("C26", REC, "    if o.get.uid == me and not shared: return at",
        "    if not shared: return at", "another user's directory in /var taken as the user's own"),
    Arm("C27", REC, "    let shared = (o.get.mode and Mode(0o022)) != Mode(0)",
        "    let shared = false", "a directory the user shares with its group taken as private"),
    Arm("C28", REC, "      if what == SharedSystem and ownPrivateDir(d, loc, me, statOf).len > 0: continue\n",
        "", "a runner's private work directory under /var refused (no recording in CI)"),
]

if __name__ == "__main__":
    main("dvs7", ROOT, ARMS, ["just", "build", "test-recordings"])
