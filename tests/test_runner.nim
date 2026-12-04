## The runner against the reference backend, in process (`dvs-ref`) and over
## JSON lines (`dvs-refapp`), through the built command-line binaries: every
## check runs real processes over real files.
##
## The one stand-in is tests/support/broken_backend.nim, a real process that
## breaks the protocol on purpose; its header says why it is not a mock.

import std/[json, os, osproc, strutils, unittest, streams, sequtils, strtabs, math]
import demo_video_script/[scenario, backend, runner, jsonlines]
from demo_video_script/pack as packmod import parsePackFile

let root = currentSourcePath().parentDir.parentDir
let bin = getEnv("DVS_BIN_DIR", root / "build/bin")
let dvsRef = bin / "dvs-ref"
let refapp = bin / "dvs-refapp"
let broken = bin / "broken-backend"
let pack = root / "conformance/pack/notes-app.pack.yaml"

proc run(args: openArray[string]; env: openArray[(string, string)] = []): tuple[output: string, code: int] =
  var e = newStringTable()
  for k, v in envPairs(): e[k] = v
  for (k, v) in env: e[k] = v
  let p = startProcess(dvsRef, args = args, env = e, options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  (output, code)

proc runJson(scenario, backend: string; extra: seq[string] = @[];
             env: openArray[(string, string)] = []): JsonNode =
  let (o, _) = run(@["run", scenario, "--pack", pack, "--backend", backend, "--json",
                     "--record", "off"] & extra, env)
  for line in o.splitLines:
    if line.startsWith("{"): return parseJson(line)
  raise newException(ValueError, "no result: " & o)

proc statuses(r: JsonNode): seq[string] =
  for s in r["steps"]: result.add s["path"].getStr & ":" & s["status"].getStr

suite "the runner on the reference backend":
  test "the corpus passes in process and over JSON lines, with identical step results":
    for f in walkFiles(root / "conformance/scenarios/*.yaml"):
      checkpoint f
      let a = runJson(f, "refapp")
      let b = runJson(f, "cmd:" & refapp)
      check a["outcome"].getStr == "passed"
      check b["outcome"].getStr == "passed"
      check statuses(a) == statuses(b)

  test "an inapplicable scenario is unsupported, names the capability, and runs nothing":
    let tmp = getTempDir() / "dvs-unsupported-" & $getCurrentProcessId()
    createDir(tmp)
    defer: removeDir(tmp)
    copyFile(root / "tests/runner/unsupported-ext.yaml", tmp / "s.yaml")
    let r = runJson(tmp / "s.yaml", "refapp")
    check r["outcome"].getStr == "unsupported"
    check r["unsupported"][0]["capability"].getStr == "ext.termassert"
    check r["unsupported"][0]["step"].getStr == "2"
    check not fileExists(tmp / "stage-ran.txt")   # the stage never ran
    check r["steps"].len == 0

  test "two clients: steps go to the client they name, a span is read more than once, client actions run":
    let f = root / "tests/runner/two-clients.yaml"
    let a = runJson(f, "refapp")
    let b = runJson(f, "cmd:" & refapp)
    checkpoint $a
    check a["outcome"].getStr == "passed"
    check b["outcome"].getStr == "passed"
    check statuses(a) == statuses(b)
    var clients: seq[string]
    for s in a["steps"]: clients.add s{"client"}.getStr
    check clients[0] == "a" and clients[1] == "b"
    # the `holds:` step read its observation again and again over its span
    var held = false
    for s in a["steps"]:
      if s{"observed"}{"reads"}.getInt(0) >= 2: held = true
    check held

  test "an act step makes its change outside the application between two steps":
    removeFile("/tmp/dvs-act-test-file")
    defer: removeFile("/tmp/dvs-act-test-file")
    let r = runJson(root / "tests/runner/act-writes-a-file.yaml", "cmd:" & refapp)
    check r["outcome"].getStr == "passed"
    check readFile("/tmp/dvs-act-test-file") == "written by another program\n"
    check r["steps"][1]["kind"].getStr == "act"

  test "a scenario with an act step is unsupported on a backend that makes no changes outside":
    let r = runJson(root / "tests/runner/act-writes-a-file.yaml", "cmd:" & refapp & " --without=act")
    check r["outcome"].getStr == "unsupported"
    var caps: seq[string]
    for u in r["unsupported"]: caps.add u["capability"].getStr
    check "act" in caps

  test "a scenario with one client reloads it as main":
    let r = runJson(root / "tests/runner/reload-main.yaml", "cmd:" & refapp)
    check r["outcome"].getStr == "passed"

  test "a predicate over a role's children costs one children call, not a locate and a read per child":
    # the calls on the wire (DVS_PROTOCOL_TRANSCRIPT), with the reference
    # backend reading children in one call and with it withholding that
    proc calls(extra: string): (JsonNode, seq[JsonNode]) =
      let t = getTempDir() / "dvs-children-" & $getCurrentProcessId()
      defer: removeFile(t)
      let r = runJson(root / "tests/runner/children-predicates.yaml", "cmd:" & refapp & extra,
                      env = [("DVS_PROTOCOL_TRANSCRIPT", t)])
      var cs: seq[JsonNode]
      for line in lines(t):
        if line.startsWith("> "): cs.add parseJson(line[2 .. ^1])
      (r, cs)
    proc childLocates(cs: seq[JsonNode]): int =
      for c in cs:
        if c["call"].getStr == "locate" and c["locator"].hasKey("parent"): inc result
    proc childrenCalls(cs: seq[JsonNode]): int =
      for c in cs:
        if c["call"].getStr == "children" and c.hasKey("instance"): inc result
    proc childrenAtCalls(cs: seq[JsonNode]): int =
      for c in cs:
        if c["call"].getStr == "children" and c.hasKey("locator"): inc result
    proc topLocates(cs: seq[JsonNode]): int =
      for c in cs:
        if c["call"].getStr == "locate" and not c["locator"].hasKey("parent"): inc result
    let (atOnce, ac) = calls("")
    let (batched, bc) = calls(" --without=observe.children.by-locator")
    let (single, sc) = calls(" --without=observe.children,observe.children.by-locator")
    for r in [atOnce, batched, single]:
      checkpoint $r
      check r["outcome"].getStr == "failed"
      check r["steps"][0]["status"].getStr == "passed"
      check r["steps"][1]["status"].getStr == "failed"
    # two assertions over three notes: two calls. Located one at a time, even
    # read lazily, they cost seven locates: at-most(3) locates a fourth note
    # to know there is none, and shows-only(home) every note up to Recipes,
    # the one not tagged home
    # with the parent named by its locator, each observation is ONE reading:
    # one children call that resolves the note list and reads its notes, no
    # locate of the list and no locate of a note
    check childrenAtCalls(ac) == 2
    check childrenCalls(ac) == 0
    check childLocates(ac) == 0
    check topLocates(bc) - topLocates(ac) == 2
    check childrenCalls(bc) == 2
    check childrenAtCalls(bc) == 0
    check childLocates(bc) == 0
    check childrenCalls(sc) == 0
    check childLocates(sc) == 7
    # what the failing observation records is every child that came back,
    # the same either way
    let kidsA = atOnce["steps"][1]["observed"]["assert:shows-only(home)"]["children"]["note"]
    let kidsB = batched["steps"][1]["observed"]["assert:shows-only(home)"]["children"]["note"]
    let kidsS = single["steps"][1]["observed"]["assert:shows-only(home)"]["children"]["note"]
    check kidsB.len == 3
    check kidsB == kidsS
    check kidsA == kidsB
    check kidsB[2]["tags"] == %["food"]

  test "wheel until: a notch at a time, stopping at the first that shows the row":
    for backend in ["refapp", "cmd:" & refapp]:
      checkpoint backend
      # thirty notes, twelve rows on screen: Note 20 comes on screen at the
      # eighth notch
      let few = runJson(root / "tests/runner/wheel-until-few.yaml", backend)
      checkpoint $few
      check few["outcome"].getStr == "passed"
      check few["steps"][0]["observed"]["notches"].getInt == 8
      # already on screen: no notch
      let zero = runJson(root / "tests/runner/wheel-until-zero.yaml", backend)
      check zero["outcome"].getStr == "passed"
      check zero["steps"][0]["observed"]["notches"].getInt == 0
      # never on screen: the step fails at the notch limit, saying so
      let never = runJson(root / "tests/runner/wheel-until-never.yaml", backend)
      checkpoint $never
      check never["outcome"].getStr == "failed"
      check never["steps"][0]["observed"]["notches"].getInt == 5
      check ("wheeled 'note-list' down 5 notches (the limit) and " &
             "'note-list/note[title=\"Note 99\"]' never held: ") in never["steps"][0]["message"].getStr

  test "wheel until on a list that scrolls past its end stops before the row leaves again":
    # the list lets the wheel scroll its last note to the top, as some text
    # views do: more notches are not always closer, and one too many
    # scrolls a row away again
    for backend in ["refapp", "cmd:" & refapp]:
      checkpoint backend
      let r = runJson(root / "tests/runner/wheel-past-end-until.yaml", backend)
      checkpoint $r
      check r["outcome"].getStr == "passed"
      # the first notch that shows it, the thirteenth: no further
      check r["steps"][0]["observed"]["notches"].getInt == 13
      # the control: a fixed wheel to the end loses the row on this list
      let control = runJson(root / "tests/runner/wheel-past-end-control.yaml", backend)
      checkpoint $control
      check control["outcome"].getStr == "passed"

  test "a client action with settle: false is not followed by settled, and one without it is":
    proc settledAfterReload(file: string): bool =
      let t = getTempDir() / "dvs-reload-" & $getCurrentProcessId()
      defer: removeFile(t)
      let r = runJson(root / file, "cmd:" & refapp, env = [("DVS_PROTOCOL_TRANSCRIPT", t)])
      check r["outcome"].getStr == "passed"
      var calls: seq[JsonNode]
      for line in lines(t):
        if line.startsWith("> "): calls.add parseJson(line[2 .. ^1])
      for k, c in calls:
        if c["call"].getStr == "client" and c["op"].getStr == "reload":
          for n in k + 1 ..< calls.len:
            if calls[n]["call"].getStr == "await":
              return calls[n]["condition"].getStr == "settled"
      check false
    check not settledAfterReload("tests/runner/reload-main-unsettled.yaml")
    check settledAfterReload("tests/runner/reload-main.yaml")

  test "a scenario with two clients is unsupported, before its stage, on a backend with one client":
    let r = runJson(root / "tests/runner/two-clients.yaml", "cmd:" & refapp & " --without=client.multi")
    check r["outcome"].getStr == "unsupported"
    var caps: seq[string]
    for u in r["unsupported"]: caps.add u["capability"].getStr
    check "client.multi" in caps
    check r["steps"].len == 0

  test "the calls after a client is selected go to that client":
    let t = getTempDir() / "dvs-clients-" & $getCurrentProcessId()
    defer: removeFile(t)
    let r = runJson(root / "tests/runner/two-clients.yaml", "cmd:" & refapp,
                    env = [("DVS_PROTOCOL_TRANSCRIPT", t)])
    check r["outcome"].getStr == "passed"
    var ops: seq[string]
    for line in lines(t):
      if line.startsWith("> "):
        let c = parseJson(line[2 .. ^1])
        if c["call"].getStr == "client": ops.add c["op"].getStr & ":" & c["name"].getStr
    check ops[0] == "adopt:a"
    check ops[1] == "open:b"
    check "duplicate:c" in ops and "reload:a" in ops and "close:b" in ops
    # every step addressed to another client than the last one is preceded by a select
    check ops.countIt(it.startsWith("select:")) >= 4

  test "a missing drag is unsupported where the scenario has no alternative, and the alternative runs where it has one":
    let r = runJson(root / "conformance/scenarios/drag-to-reorder.yaml", "refapp-no-drag")
    check r["outcome"].getStr == "unsupported"
    check r["unsupported"][0]["capability"].getStr == "input.pointer.drag"
    let t = runJson(root / "conformance/scenarios/presentation-tour.yaml", "refapp-no-drag")
    check t["outcome"].getStr == "passed"
    var variants: seq[string]
    for s in t["steps"]:
      if s.hasKey("variant"): variants.add s["variant"].getStr
    check variants == @["input.pointer.drag"]

  test "applicability is known from the hello alone, before anything runs":
    let (sc, _) = parseScenarioFile(root / "conformance/scenarios/drag-to-reorder.yaml")
    let (pk, _) = parsePackFile(pack)
    var hello = Hello(backend: "probe", capabilities: @["input.key", "input.chord",
      "input.text", "input.pointer.click", "observe.text", "observe.geometry"])
    let missing = applicability(sc, pk, hello)
    check missing.len > 0
    var caps: seq[string]
    for m in missing: caps.add m.capability
    check "input.pointer.drag" in caps
    hello.capabilities.add "input.pointer.drag"
    hello.capabilities.add "input.pointer.move"
    check applicability(sc, pk, hello).len == 0

  test "a staged session is driven on, step by step, without staging it again":
    let (sc, _) = parseScenarioFile(root / "conformance/scenarios/rename-through-dialog.yaml")
    let (pk, _) = parsePackFile(pack)
    let b = spawnJsonLinesBackend(refapp)
    defer: b.close()
    var first = sc
    first.steps = sc.steps[0 .. 1]
    let opts = RunOptions(mode: tmFast, scenarioDir: root / "conformance/scenarios")
    check runScenario(first, pk, b, opts).outcome == roPassed
    # the rest, one step at a time, on the same session
    var staged = opts
    staged.staged = true
    for k in 2 ..< sc.steps.len:
      var one = sc
      one.steps = @[sc.steps[k]]
      let r = runScenario(one, pk, b, staged)
      checkpoint $k & ": " & r.message
      check r.outcome == roPassed

  test "a dwell that the scenario depends on: green in realistic mode, red in fast mode, reported":
    let fast = runJson(root / "tests/runner/dwell-dependent.yaml", "refapp", @["--mode", "fast"])
    let real = runJson(root / "tests/runner/dwell-dependent.yaml", "refapp", @["--mode", "realistic"])
    check fast["outcome"].getStr == "failed"
    check real["outcome"].getStr == "passed"
    check fast["timingDependent"].getBool
    check real["timingDependent"].getBool

  test "a wait never passes by timing out, and reports the last observed state":
    let r = runJson(root / "tests/runner/wait-timeout.yaml", "refapp")
    check r["outcome"].getStr == "failed"
    let s = r["steps"][0]
    check s["status"].getStr == "failed"
    check "never held" in s["message"].getStr
    check "count is 3" in s["message"].getStr
    check r["steps"][1]["status"].getStr == "not-run"

  test "a window that redraws between a locate and a read or an input: located again, not failed":
    # refapp-churning answers the first read and the first aimed input after
    # every input with not-found, as an element that re-laid itself out does; the
    # observation or input locates its target again. A wait that never holds
    # still fails as one.
    for f in toSeq(walkFiles(root / "conformance/scenarios/*.yaml")):
      let r = runJson(f, "refapp-churning")
      checkpoint f & ": " & $r["steps"]
      check r["outcome"].getStr == "passed"
    let w = runJson(root / "tests/runner/wait-timeout.yaml", "refapp-churning")
    check w["outcome"].getStr == "failed"
    check "never held" in w["steps"][0]["message"].getStr

  test "a chord bound to nothing fails; it never falls back to invoking the operation":
    let r = runJson(root / "tests/runner/chord-unbound.yaml", "refapp")
    check r["outcome"].getStr == "failed"
    check "nothing is bound" in r["steps"][0]["message"].getStr

  test "a key the backend cannot deliver is refused, not replaced":
    let r = runJson(root / "tests/runner/meta-refused.yaml", "refapp")
    check r["outcome"].getStr == "failed"
    check "refused" in r["steps"][0]["message"].getStr

  test "each planted defect turns at least one scenario red":
    let files = toSeq(walkFiles(root / "conformance/scenarios/*.yaml"))
    for d in ["stale-read", "off-by-one", "early-sync", "read-side-effect"]:
      var red = 0
      for f in files:
        let r = runJson(f, "refapp-" & d, @["--probe-reads"])
        if r["outcome"].getStr in ["failed", "error"]: inc red
      checkpoint d
      check red > 0

  test "a read with a side effect is named as one (reads are probed twice)":
    let r = runJson(root / "conformance/scenarios/archive-from-keyboard.yaml",
                    "refapp-read-side-effect", @["--probe-reads"])
    check r["outcome"].getStr == "failed"
    check "a read has a side effect" in $r["steps"]

  test "realistic runs with the same seed pace identically; another seed paces differently":
    let tmp = getTempDir() / "dvs-seed-" & $getCurrentProcessId()
    createDir(tmp)
    defer: removeDir(tmp)
    proc timings(seed, name: string): seq[string] =
      let t = tmp / name
      discard runJson(root / "conformance/scenarios/presentation-tour.yaml", "cmd:" & refapp,
                      @["--mode", "realistic", "--seed", seed], [("DVS_PROTOCOL_TRANSCRIPT", t)])
      for line in lines(t):
        if line.startsWith("> ") and "\"timing\"" in line:
          result.add $parseJson(line[2 .. ^1])["action"]["timing"]
    let a = timings("7", "a")
    let b = timings("7", "b")
    let c = timings("8", "c")
    check a.len > 0
    check a == b
    check a != c

  test "a fast run plans no pointer path; a realistic one plans a timed path to every later target":
    # A fast run is what a test suite runs: the backend puts the pointer on
    # its target at once, and no input waits on a pacing time.
    let tmp = getTempDir() / "dvs-fastpath-" & $getCurrentProcessId()
    createDir(tmp)
    defer: removeDir(tmp)
    proc sends(mode, name: string): seq[JsonNode] =
      let t = tmp / name
      discard runJson(root / "conformance/scenarios/presentation-tour.yaml", "cmd:" & refapp,
                      @["--mode", mode, "--seed", "7"], [("DVS_PROTOCOL_TRANSCRIPT", t)])
      for line in lines(t):
        if line.startsWith("> "):
          let c = parseJson(line[2 .. ^1])
          if c["call"].getStr == "send": result.add c["action"]
    var pointer = 0
    for a in sends("fast", "fast"):
      check not a.hasKey("timing")
      if a.hasKey("click") or a.hasKey("move") or a.hasKey("drag"): inc pointer
    check pointer > 0
    var paths = 0
    var clicks = 0
    for a in sends("realistic", "real"):
      if a.hasKey("click"):
        inc clicks
        # the first pointer action has none: the pointer's start is unknown
        if clicks == 1:
          check a{"timing"}{"path"} == nil
          continue
        check a{"timing"}{"path"} != nil
        let p = a["timing"]["path"]
        var last = -1.0
        for q in p:
          check q[2].getFloat >= last
          last = q[2].getFloat
        inc paths
    check paths > 0

  test "the next pointer path starts where the backend says the last action landed":
    # The runner plans a path from where the pointer is. A click at an anchor
    # (a note's handle, at its left edge) lands away from the note's centre;
    # the backend says where (`delivered`), and the next path starts there,
    # not at the centre the runner aimed for.
    let t = getTempDir() / "dvs-landed-" & $getCurrentProcessId()
    defer: removeFile(t)
    let r = runJson(root / "tests/runner/click-at-anchor-then-click.yaml", "cmd:" & refapp,
                    @["--mode", "realistic", "--seed", "3"], [("DVS_PROTOCOL_TRANSCRIPT", t)])
    check r["outcome"].getStr == "passed"
    var sends: seq[JsonNode]
    var answers: seq[JsonNode]
    var pendingSend = -1
    for line in lines(t):
      if line.startsWith("> "):
        let c = parseJson(line[2 .. ^1])
        if c["call"].getStr == "send":
          sends.add c["action"]
          pendingSend = c["id"].getInt
      elif line.startsWith("< ") and pendingSend >= 0:
        let a = parseJson(line[2 .. ^1])
        if a{"id"}.getInt == pendingSend:
          answers.add a
          pendingSend = -1
    check sends.len == 2 and answers.len == 2
    let landed = answers[0]{"delivered"}{"pointer"}[0]
    let next = sends[1]{"timing"}{"path"}
    check next != nil and next.len >= 2
    checkpoint "landed at " & $landed & ", next path starts at " & $next[0]
    check abs(next[0][0].getFloat - landed["x"].getFloat) < 1e-6
    check abs(next[0][1].getFloat - landed["y"].getFloat) < 1e-6

  test "the pointer never jumps: each path starts where the last action left it, in small steps":
    # The input timeline a recording's pointer is drawn from, across a run of
    # clicks at anchors and centres, a drag by its handle and a right click.
    # In a terminal's cells measured as a hand's pixels (9 × 18 a cell), no
    # two consecutive pointer events are further apart than a hand moves in
    # one 60 Hz frame at speed, and no path starts away from the action before.
    let dir = getTempDir() / "dvs-continuity-" & $getCurrentProcessId()
    defer: removeDir(dir)
    let (o, code) = run(["run", root / "tests/runner/pointer-tour.yaml", "--pack", pack,
                         "--backend", "refapp", "--mode", "realistic", "--seed", "11",
                         "--record", "always", "--out", dir])
    checkpoint o
    check code == 0
    let m = parseFile(dir / "manifest.json")
    var events: seq[(float, float, float, string)]   # time, x, y, action
    for st in m["steps"]:
      for e in st{"inputs"}.getElems:
        if e{"kind"}.getStr == "pointer" and e{"x"} != nil:
          events.add (st["inputsSentMs"].getFloat + e["atMs"].getFloat, e["x"].getFloat,
                      e["y"].getFloat, e["action"].getStr)
    check events.len > 40
    var worst = 0.0
    var at = ""
    for k in 1 ..< events.len:
      let d = sqrt(((events[k][1] - events[k-1][1]) * 9) ^ 2 +
                   ((events[k][2] - events[k-1][2]) * 18) ^ 2)
      if d > worst:
        worst = d
        at = events[k-1][3] & " -> " & events[k][3] & " at " & $events[k][0]
    checkpoint "the largest step: " & $worst & " px (" & at & ")"
    check worst <= 40.0

  test "the stage channel closes before the first step, and every input is followed by settled":
    let t = getTempDir() / "dvs-order-" & $getCurrentProcessId()
    defer: removeFile(t)
    let r = runJson(root / "conformance/scenarios/presentation-tour.yaml", "cmd:" & refapp,
                    env = [("DVS_PROTOCOL_TRANSCRIPT", t)])
    check r["outcome"].getStr == "passed"
    var calls: seq[JsonNode]
    for line in lines(t):
      if line.startsWith("> "): calls.add parseJson(line[2 .. ^1])
    var endStage = -1
    var lastStage = -1
    var firstStep = -1
    for k, c in calls:
      case c["call"].getStr
      of "stage": lastStage = k
      of "end-stage": endStage = k
      of "locate", "send", "read":
        if firstStep < 0: firstStep = k
      else: discard
    check lastStage >= 0 and endStage > lastStage and firstStep > endStage
    var sends, settledAfter = 0
    for k, c in calls:
      if c["call"].getStr == "send" and not c["action"].hasKey("ext"):
        inc sends
        if k + 1 < calls.len and calls[k + 1]["call"].getStr == "await" and
            calls[k + 1]["condition"].getStr == "settled":
          inc settledAfter
    # (the one input with `settle: false` is followed by an explicit wait on settled)
    check sends == 5
    check settledAfter == sends

suite "recordings":
  test "a recorded run leaves a manifest, per-step state and stills":
    let dir = getTempDir() / "dvs-rec-" & $getCurrentProcessId()
    defer: removeDir(dir)
    let (o, code) = run(["run", root / "conformance/scenarios/archive-from-keyboard.yaml",
                         "--pack", pack, "--backend", "refapp", "--record", "always", "--out", dir])
    checkpoint o
    check code == 0
    let m = parseFile(dir / "manifest.json")
    check m["format"].getStr == "demo-video-script.run.v1"
    check m["outcome"].getStr == "passed"
    check m["backend"]["backend"].getStr == "refapp"
    check m["steps"].len == 9
    for s in m["steps"]:
      check s["endMs"].getFloat >= s["startMs"].getFloat
    check m["steps"][1]["resolved"]["target"]["role"].getStr == "note"
    check m["steps"][4]["resolved"]["chord"].getStr == "Ctrl+d"
    check m["steps"][6]["observed"]["values"]["count"].getInt == 2
    check fileExists(dir / "steps/1-state.json")
    check fileExists(dir / "steps/9-after-archive.txt")
    check "Groceries" notin readFile(dir / "steps/9-after-archive.txt")

  test "a failing run keeps its recording by default, with the failing observation":
    let dir = getTempDir() / "dvs-fail-" & $getCurrentProcessId()
    defer: removeDir(dir)
    let (o, code) = run(["run", root / "tests/runner/wait-timeout.yaml", "--pack", pack,
                         "--backend", "refapp", "--out", dir])
    check code == 1
    check ("recording: " & dir) in o
    check fileExists(dir / "manifest.json")
    check fileExists(dir / "failure/observation.json")
    check fileExists(dir / "failure/surface.txt")
    check parseFile(dir / "manifest.json")["outcome"].getStr == "failed"

  test "a passing run leaves nothing unless asked":
    let dir = getTempDir() / "dvs-pass-" & $getCurrentProcessId()
    let (_, code) = run(["run", root / "conformance/scenarios/context-menu-pin.yaml", "--pack",
                         pack, "--backend", "refapp", "--out", dir])
    check code == 0
    check not dirExists(dir)

  test "virtual timing: recorded at fast speed, the realistic timeline computed":
    let r = runJson(root / "conformance/scenarios/presentation-tour.yaml", "refapp",
                    @["--mode", "virtual"])
    check r["outcome"].getStr == "passed"
    var actual, virt = 0.0
    for s in r["steps"]:
      actual = max(actual, s["endMs"].getFloat)
      virt = max(virt, s["virtualEndMs"].getFloat)
      check s["virtualEndMs"].getFloat >= s["virtualStartMs"].getFloat
    # the dwell (1 s), lead-ins and typing pace are on the timeline, not enacted
    check virt > actual + 1000
    check actual < 1000

  test "a recorded run notes where each callout points when it starts":
    let dir = getTempDir() / "dvs-callouts-" & $getCurrentProcessId()
    defer: removeDir(dir)
    let (o, code) = run(["run", root / "conformance/scenarios/presentation-tour.yaml", "--pack",
                         pack, "--backend", "refapp", "--record", "always", "--out", dir])
    check code == 0
    let m = parseFile(dir / "manifest.json")
    var found: seq[JsonNode]
    for st in m["steps"]:
      if st.hasKey("resolved") and st["resolved"].hasKey("callouts"):
        found.add %*{"path": st["path"], "callouts": st["resolved"]["callouts"]}
    checkpoint o
    # the beat's callout starts with the beat's first step
    check found.len == 1
    check found[0]["path"].getStr == "2.1"
    let c = found[0]["callouts"][0]
    check c["locator"].getStr == "note-list/note[title=\"Recipes\"]"
    check c["text"].getStr == "This one"
    check c["outcome"].getStr == "one"
    check c["geometry"]["w"].getFloat > 0

suite "the JSON-lines transport":
  test "a raised DVS_BACKEND_TIMEOUT_MS raises a step call's limit, and a lower one never lowers it":
    # send, record and act wait at least 120 s (client: its load wait), and
    # as long as the run allows when it allows more: a recording's stop that
    # finishes a long run's video took longer than 120 s, and the run was cut
    # short with DVS_BACKEND_TIMEOUT_MS at 600 000. A stage call keeps its own
    # limit, --stage-timeout, lower or higher.
    check callLimitMs(120_000, 600_000) == 600_000
    check callLimitMs(120_000, 30_000) == 120_000

  for mode in ["non-json", "exit", "silent", "wrong-id"]:
    test "a backend that answers '" & mode & "' yields an error naming it":
      let r = runJson(root / "tests/runner/broken-backend.yaml", "cmd:" & broken & " " & mode,
                      env = [("DVS_BACKEND_TIMEOUT_MS", "1500")])
      check r["outcome"].getStr == "error"
      check "broken" in r["message"].getStr or "broken" in $r["steps"]
      if mode == "exit":
        # reported as an exit, with the backend's own last words
        check "exited with status 3" in $r["steps"]
        check "exiting in the middle of a step" in $r["steps"]

  test "a backend lost at a middle step: the run's message names that step and the backend's report":
    # Not the last step's (empty) message: the steps after it are not run.
    let r = runJson(root / "tests/runner/backend-exits-mid-scenario.yaml", "cmd:" & broken & " exit-later",
                    env = [("DVS_BACKEND_TIMEOUT_MS", "1500")])
    check r["outcome"].getStr == "error"
    check statuses(r) == @["1:passed", "2:failed", "3:not-run"]
    let message = r["message"].getStr
    checkpoint "message: " & message
    check message.startsWith("step 2 (click) ")
    check "exited with status 3" in message
    check "exiting in the middle of a step" in message
    check r["steps"][1]["message"].getStr in message

  test "the stage channel closes: a stage call after end-stage is refused":
    let p = startProcess(refapp, options = {})
    p.inputStream.write("""{"id":1,"call":"end-stage"}""" & "\n" &
                        """{"id":2,"call":"stage","use":"launch-app","with":{}}""" & "\n" &
                        """{"id":3,"call":"shutdown"}""" & "\n")
    p.inputStream.flush()
    let lines = p.outputStream.readAll().strip.splitLines
    discard p.waitForExit()
    p.close()
    check parseJson(lines[0])["ok"].getBool
    let second = parseJson(lines[1])
    check not second["ok"].getBool
    check second["error"]["kind"].getStr == "stage-closed"

  test "extension properties on root, beat and step pass through verbatim into manifest.json":
    let tmp = getTempDir() / "dvs-runner-extras-" & $getCurrentProcessId()
    createDir(tmp)
    defer: removeDir(tmp)
    let scPath = tmp / "with-extras.uxs.yaml"
    writeFile(scPath, """
scenario: 1
name: runner/with-extras
pack: notes-app
avatar:
  presenter: alex
x-root-tag: v1
stage:
  - use: seed-notes
    with: { fixture: """ & (root / "conformance/fixtures/three-notes.json") & """ }
  - use: launch-app
steps:
  - beat: intro
    emotive: { mood: calm }
    zooms: [{ scale: 1.4 }]
    steps:
      - expect: { at: note-list, count: 3 }
        x-step-meta: { kind: opening }
      - click: 'note-list/note[title="Groceries"]'
        avatar: { gesture: point }
""")
    let outDir = tmp / "run-out"
    let (o, code) = run(["run", scPath, "--pack", pack, "--backend", "cmd:" & refapp,
                         "--record", "always", "--out", outDir, "--json"])
    checkpoint o
    check code == 0
    let m = parseFile(outDir / "manifest.json")
    check m["outcome"].getStr == "passed"
    check m["scenario"]["extras"]["avatar"]["presenter"].getStr == "alex"
    check m["scenario"]["extras"]["x-root-tag"].getStr == "v1"
    check m["beats"]["intro"]["extras"]["emotive"]["mood"].getStr == "calm"
    check m["beats"]["intro"]["extras"]["zooms"][0]["scale"].getFloat == 1.4
    check m["steps"][0]["extras"]["x-step-meta"]["kind"].getStr == "opening"
    check m["steps"][1]["extras"]["avatar"]["gesture"].getStr == "point"
