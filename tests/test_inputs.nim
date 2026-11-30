## The input timeline (`inputs.nim`): what each input step sent, as the
## scenario named it, for an input overlay.
##
## The unit checks build a step's events from the step and what the runner
## planned for it. The run checks run a conformance scenario through the built
## command-line binaries on the reference backend, in process (`dvs-ref`) and
## over JSON lines (`dvs-refapp`), with recording on, and read the manifest
## the run wrote. The reference backend reports where its pointer actions
## landed (`delivered`), so over JSON lines that answer crosses a real
## process boundary. No stand-ins.

import std/[json, os, osproc, strutils, unittest, sequtils]
import demo_video_script/[model, grammar, inputs, scenario]

let root = currentSourcePath().parentDir.parentDir
let bin = getEnv("DVS_BIN_DIR", root / "build/bin")
let pack = root / "conformance/pack/notes-app.pack.yaml"

proc step(yamlText: string): Step =
  ## One step, parsed as a scenario's.
  let (sc, d) = parseScenarioText("scenario: 1\nname: t\npack: notes-app\nsteps:\n  - " &
                                  yamlText & "\n", "t.yaml")
  doAssert sc.steps.len == 1, $d
  sc.steps[0]

suite "a step's inputs":

  test "a chord is named as a person reads it":
    check keyLabel(parseChord("Ctrl+k")) == "Ctrl+K"
    check keyLabel(parseChord("Shift+PageDown")) == "Shift+PageDown"
    check keyLabel(parseChord("F10")) == "F10"
    check keyLabel(parseChord("g")) == "g"
    check keyLabel(parseChord("Ctrl+Shift+p")) == "Ctrl+Shift+P"

  test "a chord sequence is one event per chord, as sent":
    let s = step("chord: \"Ctrl+k g c\"")
    let ev = stepInputs(s, parseChordSequence("Ctrl+k g c"), @[], nil, nil, {}, nil)
    check ev.getElems.mapIt(it["label"].getStr) == @["Ctrl+K", "g", "c"]
    check ev.getElems.allIt(it["kind"].getStr == "key" and it["atMs"].getFloat == 0)

  test "typed text is its characters, each after its delay":
    let s = step("type: \"héllo\"")
    let ev = stepInputs(s, @[], @[100.0, 50, 50, 25, 25], nil, nil, {}, nil)
    check ev.getElems.mapIt(it["text"].getStr) == @["h", "é", "l", "l", "o"]
    check ev.getElems.mapIt(it["atMs"].getFloat) == @[100.0, 150, 200, 225, 250]

  test "a click follows its path and lands where the backend says":
    let s = step("click: { at: search-field, button: right, modifiers: [Ctrl] }")
    let path = %*[[1.0, 1.0, 0.0], [5.0, 3.0, 120.0]]
    let ev = stepInputs(s, @[], @[], nil, path, {modCtrl},
                        %*{"pointer": [{"action": "click", "x": 7.5, "y": 3.5, "cursor": "pointer"}]})
    check ev.getElems.mapIt(it["action"].getStr) == @["move", "move", "click"]
    let c = ev[2]
    check c["x"].getFloat == 7.5 and c["y"].getFloat == 3.5
    check c["atMs"].getFloat == 120
    check c["button"].getStr == "right"
    check c["modifiers"].getElems.mapIt(it.getStr) == @["Ctrl"]
    check c["cursor"].getStr == "pointer"
    # without the backend's word: where the path ended, the target's centre
    let bare = stepInputs(s, @[], @[], nil, path, {}, nil)
    check bare[2]["x"].getFloat == 5 and bare[2]["y"].getFloat == 3
    # and with no path either (a fast run): no position at all
    check not stepInputs(s, @[], @[], nil, nil, {}, nil)[0].hasKey("x")

  test "a drag presses, moves with the button held, and releases":
    let s = step("drag: { from: search-field, to: note-list }")
    let ev = stepInputs(s, @[], @[], %*[[0.0, 0.0, 0.0], [2.0, 2.0, 80.0]],
                        %*[[2.0, 2.0, 0.0], [9.0, 9.0, 100.0]], {}, nil)
    check ev.getElems.mapIt(it["action"].getStr) ==
      @["move", "move", "press", "move", "move", "release"]
    check not ev[1].hasKey("drag")
    check ev[3]["drag"].getBool and ev[4]["drag"].getBool
    check ev[2]["atMs"].getFloat == 80 and ev[5]["atMs"].getFloat == 180
    check ev[5]["x"].getFloat == 9

  test "a path is bent onto where its action landed, with no jump":
    # The runner plans a path to the target's centre; the backend delivered
    # the press at an anchor (a drag handle) 30 units left of it. The moves
    # are bent in proportion to their time: the first stays, the last ends
    # on the delivered point.
    let s = step("drag: { from: search-field, to: note-list }")
    let ev = stepInputs(s, @[], @[], %*[[100.0, 0.0, 0.0], [100.0, 50.0, 50.0], [100.0, 100.0, 100.0]],
                        %*[[100.0, 100.0, 0.0], [200.0, 100.0, 100.0]], {},
                        %*{"pointer": [{"action": "press", "x": 70.0, "y": 100.0},
                                       {"action": "release", "x": 200.0, "y": 100.0}]})
    check ev[0]["x"].getFloat == 100            # where the approach started
    check ev[1]["x"].getFloat == 85             # half way: half the bend
    check ev[2]["x"].getFloat == 70             # on the handle
    check ev[3]["action"].getStr == "press" and ev[3]["x"].getFloat == 70
    # the drag's path starts where the press landed, not at its centre
    check ev[4]["drag"].getBool and ev[4]["x"].getFloat == 70
    check ev[^1]["action"].getStr == "release" and ev[^1]["x"].getFloat == 200

  test "a click's path ends where the backend delivered the click":
    let s = step("click: search-field")
    let ev = stepInputs(s, @[], @[], nil, %*[[0.0, 0.0, 0.0], [10.0, 10.0, 40.0], [20.0, 20.0, 80.0]],
                        {}, %*{"pointer": [{"action": "click", "x": 24.0, "y": 12.0}]})
    check ev[0]["x"].getFloat == 0 and ev[0]["y"].getFloat == 0   # the start stays
    check ev[1]["x"].getFloat == 12 and ev[1]["y"].getFloat == 6  # half the miss (4, -8)
    check ev[2]["x"].getFloat == 24 and ev[2]["y"].getFloat == 12 # on the click
    check ev[3]["action"].getStr == "click" and ev[3]["x"].getFloat == 24

  test "the wheel names its direction and amount":
    let s = step("wheel: { at: note-list, direction: down, amount: 3 }")
    let ev = stepInputs(s, @[], @[], nil, nil, {},
                        %*{"pointer": [{"action": "wheel", "x": 4.5, "y": 2.5}]})
    check ev[0]["direction"].getStr == "down" and ev[0]["amount"].getInt == 3
    check ev[0]["x"].getFloat == 4.5

proc runManifest(backend, scenario, mode: string): JsonNode =
  let dir = getTempDir() / "dvs-inputs-" & $getCurrentProcessId() & "-" &
            backend.replace("/", "_").replace(":", "_") & "-" & mode
  removeDir(dir)
  let (o, code) = execCmdEx(quoteShellCommand(@[bin / "dvs-ref", "run", scenario, "--pack", pack,
    "--backend", backend, "--mode", mode, "--record", "always", "--out", dir]))
  doAssert code == 0, o
  var m: JsonNode
  for f in walkDirRec(dir):
    if f.endsWith("manifest.json"): m = parseFile(f)
  removeDir(dir)
  doAssert m != nil, "no manifest in " & dir & ": " & o
  m

proc summary(m: JsonNode): seq[string] =
  ## Each input step's events in a line: kinds, labels, texts and positions.
  for s in m["steps"]:
    if not s.hasKey("inputs"): continue
    var parts: seq[string]
    for e in s["inputs"]:
      case e["kind"].getStr
      of "key": parts.add e["label"].getStr
      of "text": parts.add "'" & e["text"].getStr & "'"
      else:
        if e["action"].getStr == "move": continue
        parts.add e["action"].getStr & (if e.hasKey("x"): "@" & $e["x"].getFloat & "," &
                                         $e["y"].getFloat else: "")
    result.add s["path"].getStr & " " & s["kind"].getStr & ": " & parts.join(" ")

suite "the inputs a run noted":
  let tour = root / "conformance/scenarios/presentation-tour.yaml"

  test "the presentation tour's inputs, in process and over JSON lines":
    for mode in ["virtual", "realistic"]:
      let a = runManifest("refapp", tour, mode)
      let b = runManifest("cmd:" & bin / "dvs-refapp", tour, mode)
      checkpoint mode
      checkpoint $a.summary
      # the scenario's own inputs, each where the backend delivered it (the
      # centre of the cell it acted on)
      check a.summary == @[
        "2.1 click: click@29.5,5.5",
        "3.1 click: click@33.5,2.5",
        "3.2 type: 'r' 'e' 'c'",
        "4 drag: press@29.5,3.5 release@29.5,3.5",
        "5 key: Esc"]
      check a.summary == b.summary
      for s in a["steps"]:
        if s.hasKey("inputs"):
          check s["inputsSentMs"].getFloat >= s["startMs"].getFloat
          check s["inputsSentMs"].getFloat <= s["endMs"].getFloat
          var last = -1.0
          for e in s["inputs"]:
            check e["atMs"].getFloat >= last
            last = e["atMs"].getFloat
      # the typed text carries its pacing, the same in both runs (seeded)
      proc typed(m: JsonNode): seq[float] =
        for s in m["steps"]:
          if s["kind"].getStr == "type":
            for e in s["inputs"]: result.add e["atMs"].getFloat
      check typed(a).len == 3
      check typed(a) == typed(b)
      check typed(a)[0] > 0
      # a paced click moved there first: the path is the scenario's pacing.
      # The first click (2.1) has none: the runner does not yet know where
      # the pointer is. The second (3.1) starts where the first landed, and
      # its path is bent onto where the backend delivered the click, which is
      # not the target's centre: no jump at either end.
      var firstClick: JsonNode
      for s in a["steps"]:
        if s["path"].getStr == "2.1":
          firstClick = s["inputs"][^1]
          check s["inputs"].len == 1
        if s["path"].getStr == "3.1":
          let ev = s["inputs"].getElems
          check ev.len > 2
          check ev[0]["action"].getStr == "move"
          check ev[0]["x"].getFloat == firstClick["x"].getFloat
          check ev[0]["y"].getFloat == firstClick["y"].getFloat
          check ev[^2]["action"].getStr == "move" and ev[^1]["action"].getStr == "click"
          check abs(ev[^2]["x"].getFloat - ev[^1]["x"].getFloat) < 1e-9
          check abs(ev[^2]["y"].getFloat - ev[^1]["y"].getFloat) < 1e-9

  test "steps that send nothing note nothing":
    let m = runManifest("refapp", tour, "fast")
    for s in m["steps"]:
      check s.hasKey("inputs") == (s["kind"].getStr in
        ["key", "chord", "type", "press", "release", "move", "hover", "click", "drag", "wheel"])
