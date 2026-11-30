#!/usr/bin/env python3
"""DVS-2 verification gate: the runner, the protocol and the reference backend.

Each arm is a defect in the runner's own semantics (capability check, stage
boundary, synchronisation, matching, timing) or in the transport, and must turn
`just test` red. See mutation_engine.py for the protocol.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mutation_engine import Arm, main  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
R = "src/demo_video_script/runner.nim"
E = "src/demo_video_script/eval.nim"
J = "src/demo_video_script/jsonlines.nim"
A = "conformance/refapp/refapp_backend.nim"
N = "conformance/app/notes_core.nim"
SU = "src/demo_video_script/surface.nim"
I = "src/demo_video_script/inputs.nim"

CHECK = '''  if missing.len > 0:
    r.res.unsupported = missing
    var parts: seq[string]
    for u in missing: parts.add "step " & u.path & " needs " & u.capability
    finish(roUnsupported, "not applicable on backend '" & r.hello.backend & "': " & parts.join("; "))
'''
STAGE = '''  # the stage, then the stage channel closes (unless a live session's already did)
  try:
    if not opts.staged:
      for call in sc.stage:
        var args = (if call.args == nil: newJObject() else: call.args.toJson)
        args["$base"] = %opts.scenarioDir
        args["$timeoutMs"] = %opts.stageTimeoutMs
        if opts.environment.len > 0:
          var env = newJObject()
          for (k, v) in opts.environment: env[k] = %v
          args["$env"] = env
        b.stage(call.use, args)
      b.endStage()
  except BackendError as e:
    finish(roError, "stage: " & e.msg)
'''

ARMS = [
    Arm("R1", R, CHECK + STAGE, STAGE + CHECK, "the capability check moved after the stage"),
    Arm("R2", R, "        b.stage(call.use, args)\n      b.endStage()",
        "        b.stage(call.use, args)\n      discard", "the stage channel left open"),
    Arm("R3", R, "  if not s.settle: return\n", "  return\n", "the implicit settled removed"),
    Arm("R4", R, "      if not evalMatcher(m, vals[p]):", "      if evalMatcher(m, vals[p]):",
        "a matcher's verdict inverted"),
    Arm("R5", E, "  of relAbove: a.y + a.h <= b.y + t", "  of relAbove: b.y + b.h <= a.y + t",
        "a geometry relation's comparison swapped"),
    Arm("R6", R, '    finish(roUnsupported, "not applicable', '    finish(roPassed, "not applicable',
        "unsupported reported as passed"),
    Arm("R7", R, '      fail("waited " & $timeout & " ms; the condition never held: " & last)',
        "      return", "a wait that passes on timeout"),
    Arm("R8", R, "if s.dwell > 0 and opts.mode == tmRealistic:", "if s.dwell > 0:",
        "dwell enacted in fast mode"),
    Arm("R9", R, "  r.opts.seed * 1_000_003 + r.seedCounter", "  1_000_003 + r.seedCounter",
        "the pacing seed ignored"),
    Arm("R10", E, "      of qEvery: (if not r: return %false)\n", "      of qEvery: discard\n",
        "a named assertion's quantifier always true"),
    Arm("R11", R, "  if o.absent == 1:", "  if o.absent == 2:", "absent no longer observed"),
    Arm("R12", R, "    if again != result:", "    if false:",
        "the side-effect probe of reads disabled"),
    Arm("J1", J, 'j{"id"}.getInt(-1) != c.nextId or', "false or",
        "a response to another request accepted"),
    Arm("J2", J, "        c.dead = true\n        c.drainErr()",
        "        c.dead = false\n        c.drainErr()\n        return \"\"",
        "a backend's exit read as an empty answer"),
    Arm("J3", J, "  max(floorMs, configuredMs)", "  floorMs",
        "a call's own limit caps the run's DVS_BACKEND_TIMEOUT_MS"),
    Arm("A1", A, "    if st.stageClosed:", "    if false:", "the backend accepts stage calls after end-stage"),
    Arm("I1", I, "  if d != nil:\n    result = e.at(", "  if false:\n    result = e.at(",
        "the input timeline ignores where the backend says a pointer action landed"),
    Arm("I2", I, "    result.add c.key.toUpperAscii", "    result.add c.key",
        "a chord's letter named as typed, not as a person reads it (Ctrl+k)"),
    Arm("I3", I, "      if k < keyDelaysMs.len: t += keyDelaysMs[k]", "      discard",
        "typed characters noted without their key delays"),
    Arm("I4", I, "      p[0].getFloat + bendStart.x * (1 - f) + bend.x * f,",
        "      p[0].getFloat,", "a path's moves not bent onto where its action landed"),
    Arm("R10", R, "      r.pointer = (ps[^1][\"x\"].getFloat, ps[^1][\"y\"].getFloat, true)",
        "      discard", "the next path planned from the target's centre, not where the action landed"),
    Arm("J4", J, "        if d != nil and d.kind == JObject and d.len > 0: res[\"delivered\"] = d",
        "        discard d", "the JSON-lines host drops a backend's delivered positions"),
    Arm("N1", N, "      let t = (if e.time > 0: e.time else: app.now)", "      let t = app.now",
        "a double-click timed on the handling clock, not the window system's"),
    Arm("K1", R, '  if r.b.children != nil and "observe.children" in r.capSet:', "  if false:",
        "a backend's children call ignored: a predicate locates and reads each child"),
    Arm("K2", SU, "    if c.role != role: continue\n", "",
        "a children read that takes children of every role"),
    Arm("N2", N, "            if final == 'M':\n", "            if true:\n",
        "a wheel notch's release taken as a second notch"),
    Arm("W1", R, '    if last == "": return\n    if notches >= limit:', "    if notches >= limit:",
        "wheel until does not stop when its observation holds: it turns on to the limit"),
    Arm("W2", R, "    if notches >= limit:", "    if notches > limit:",
        "wheel until turns one notch past its limit"),
    Arm("W3", R, "  one.amount = 1\n  while true:",
        "  one.amount = 1\n  discard r.sendInput(one, sr)\n  inc notches\n  while true:",
        "wheel until turns a notch before its first check, even when it already holds"),
]

if __name__ == "__main__":
    main("dvs2", ROOT, ARMS, ["just", "test"])
