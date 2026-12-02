## Test-run recordings and documentation captures (§9): where a run directory
## goes and what a failed one holds, which runs the next one keeps, test lanes,
## deterministic captures and citations. Every check runs the built `dvs-ref`
## (the runner with the reference backend in process) or `dvs-refapp` (the same
## backend over JSON lines) on real files; the retention check builds a run
## history of real directories with real timestamps.

import std/[json, os, osproc, strutils, unittest, streams, strtabs, times, sequtils, algorithm, monotimes, options, tables]
from std/posix import kill, SIGKILL, Pid, Uid, Mode
import demo_video_script/recordings

let root = currentSourcePath().parentDir.parentDir
let bin = getEnv("DVS_BIN_DIR", root / "build/bin")
let dvsRef = bin / "dvs-ref"
let refapp = bin / "dvs-refapp"
let pack = root / "conformance/pack/notes-app.pack.yaml"
let here = root / "tests/recordings"

proc run(args: openArray[string]; env: openArray[(string, string)] = []): tuple[output: string, code: int] =
  var e = newStringTable()
  for k, v in envPairs(): e[k] = v
  for (k, v) in env: e[k] = v
  let p = startProcess(dvsRef, args = args, env = e, options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  (output, code)

proc runWithin(args: openArray[string]; deadlineMs: int): tuple[output: string, code: int] =
  ## `run`, ended (with its process group) when it outlives `deadlineMs`: a
  ## settle that never ends is a failure here, never a hang. Exit -9 then.
  let outFile = getTempDir() / ("dvs-rec-within-" & $getCurrentProcessId() & ".out")
  var cmd = "exec setsid " & quoteShell(dvsRef)
  for a in args: cmd.add " " & quoteShell(a)
  cmd.add " > " & quoteShell(outFile) & " 2>&1 < /dev/null"
  let p = startProcess("/bin/sh", args = ["-c", cmd], options = {})
  let deadline = getMonoTime() + initDuration(milliseconds = deadlineMs)
  var code = -1
  while true:
    code = p.peekExitCode
    if code != -1: break
    if getMonoTime() > deadline:
      discard posix.kill(-Pid(p.processID), SIGKILL)
      discard p.waitForExit()
      code = -9
      break
    sleep(100)
  p.close()
  result = ((try: readFile(outFile) except IOError: ""), code)
  removeFile(outFile)

proc scratch(name: string): string =
  result = getTempDir() / ("dvs-rec-" & name & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc runDirs(build, scenario, backend: string): seq[string] =
  let g = build / "scenario-runs" / scenario / backend
  if dirExists(g):
    for kind, p in walkDir(g):
      if kind == pcDir: result.add p
  result.sort()

suite "test-run recordings":
  test "a failing run leaves its recording under the build directory, and names it":
    let build = scratch("fail")
    defer: removeDir(build)
    for backend in ["refapp", "cmd:" & refapp]:
      let (o, code) = run(["run", here / "broken-expectation.yaml", "--pack", pack, "--backend",
                           backend], [("BUILD_DIR", build)])
      checkpoint o
      check code == 1
    let dirs = runDirs(build, "recordings-broken-expectation", "refapp")
    check dirs.len == 2
    for d in dirs:
      let m = parseJson(readFile(d / "manifest.json"))
      check m["outcome"].getStr == "failed"
      check m["runId"].getStr == d.lastPathPart
      check m["startedAt"].getStr.endsWith("Z")
      check fileExists(d / "steps/1-state.json")
      check fileExists(d / "steps/2-state.json")
      check fileExists(d / "steps/1-key.txt")
      check fileExists(d / "failure/observation.json")
      check parseJson(readFile(d / "failure/observation.json"))["step"]["index"].getInt == 2
      check fileExists(d / "failure/surface.txt")
      check fileExists(d / "failure/backend.log")
    # the runner prints where each failed run went
    let (o, _) = run(["run", here / "broken-expectation.yaml", "--pack", pack, "--backend", "refapp"],
                     [("BUILD_DIR", build)])
    let printed = o.splitLines.filterIt(it.startsWith("recording: "))
    check printed.len == 1
    check printed[0]["recording: ".len .. ^1] in runDirs(build, "recordings-broken-expectation", "refapp")

  test "a passing run leaves no recording unless asked":
    let build = scratch("pass")
    defer: removeDir(build)
    # archive-from-keyboard has a capture step: its run keeps the capture and
    # a manifest naming it, and none of the recording
    let f = root / "conformance/scenarios/archive-from-keyboard.yaml"
    check run(["run", f, "--pack", pack, "--backend", "refapp"], [("BUILD_DIR", build)]).code == 0
    var dirs = runDirs(build, "notes-archive-from-keyboard", "refapp")
    check dirs.len == 1
    var files: seq[string]
    for p in walkDirRec(dirs[0], relative = true): files.add p
    checkpoint $files
    check "manifest.json" in files
    check files.anyIt(it.startsWith("steps/"))
    check files.allIt(it == "manifest.json" or
                      (it.startsWith("steps/") and not it.endsWith("-state.json")))
    check run(["run", f, "--pack", pack, "--backend", "refapp", "--record", "always"],
              [("BUILD_DIR", build)]).code == 0
    dirs = runDirs(build, "notes-archive-from-keyboard", "refapp")
    check dirs.len == 2
    check parseJson(readFile(dirs[1] / "manifest.json"))["outcome"].getStr == "passed"
    check fileExists(dirs[1] / "steps/1-state.json")

  test "a recording is never written to the home directory or a shared state directory":
    let home = scratch("home")
    defer: removeDir(home)
    let f = root / "conformance/scenarios/archive-from-keyboard.yaml"
    for (dir, why) in [(home, "is not written to"),
                       (home / ".local/state/runs", "state directory"),
                       (home / ".config/runs", "configuration directory"),
                       (home / ".cache/runs", "cache directory")]:
      let (o, code) = run(["run", f, "--pack", pack, "--backend", "refapp", "--record", "always",
                           "--out", dir],
                          [("HOME", home), ("XDG_STATE_HOME", ""), ("XDG_CONFIG_HOME", ""),
                           ("XDG_CACHE_HOME", ""), ("XDG_DATA_HOME", "")])
      checkpoint o
      check code == 2
      check why in o
      check not fileExists(dir / "manifest.json")

  test "retention keeps the last five runs and every failure younger than seven days":
    let build = scratch("retention")
    defer: removeDir(build)
    let group = build / "scenario-runs/notes-archive-from-keyboard/refapp"
    # a history of real run directories: (age, outcome)
    let history = [(1.0, "passed"), (2.0, "failed"), (3.0, "passed"), (4.0, "passed"),
                   (5.0, "passed"),                       # the five newest
                   (6.0, "passed"), (30.0, "failed"),     # older than the five, failure < 7 days
                   (24.0 * 6.5, "failed"),                # 6.5 days: kept
                   (24.0 * 7.5, "failed"),                # 7.5 days: deleted
                   (24.0 * 9.0, "passed")]                # deleted
    let t0 = now().utc
    var names: seq[string]
    for (hoursAgo, outcome) in history:
      let t = t0 - initDuration(seconds = int64(hoursAgo * 3600))
      let id = t.format("yyyyMMdd'T'HHmmss'.'fff'Z'")
      createDir(group / id)
      writeFile(group / id / "manifest.json", $(%*{"outcome": outcome, "runId": id,
        "startedAt": t.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")}))
      names.add id
    # one more run, recorded: it is the newest, and the next run's retention applies
    let f = root / "conformance/scenarios/archive-from-keyboard.yaml"
    check run(["run", f, "--pack", pack, "--backend", "refapp", "--record", "always"],
              [("BUILD_DIR", build)]).code == 0
    var kept: seq[string]
    for kind, p in walkDir(group): kept.add p.lastPathPart
    # the new run, then the four newest of the history, then the failures within 7 days
    check names[0] in kept and names[1] in kept and names[2] in kept and names[3] in kept
    check names[4] notin kept     # sixth newest, passed
    check names[5] notin kept     # passed, not among the newest five
    check names[6] in kept        # failed 30 hours ago
    check names[7] in kept        # failed 6.5 days ago
    check names[8] notin kept     # failed 7.5 days ago
    check names[9] notin kept
    check kept.len == 7

suite "test lanes":
  test "an unsupported scenario the lane expects to run fails the lane":
    let build = scratch("lane1")
    defer: removeDir(build)
    let (o, code) = run(["lane", here / "expects-drag.lane.yaml", "--build", build])
    checkpoint o
    check code == 1
    check "PROBLEM notes/drag-to-reorder (fast): unsupported, but the lane expects it to run" in o
    check "input.pointer.drag" in o

  test "an unsupported scenario the lane expects is listed in its summary":
    let build = scratch("lane2")
    defer: removeDir(build)
    let (o, code) = run(["lane", here / "knows-no-drag.lane.yaml", "--build", build])
    checkpoint o
    check code == 0
    check "lane knows-no-drag: 1 passed, 1 unsupported as expected, 0 problem(s)" in o
    check "expected unsupported: notes/drag-to-reorder (input.pointer.drag)" in o

suite "the settle timeout":
  # The one stand-in: tests/support/broken_backend.nim `unsettled`, a real
  # process on the real protocol whose application never settles, so the
  # step ends when the runner's settle timeout says, and the message names it;
  # and `slow-settle`, whose application redraws for 7 s after an input and
  # reports the progress.
  let broken = bin / "broken-backend"
  let scenario = root / "tests/runner/broken-backend.yaml"

  test "--settle-timeout is how long the implicit settled after an input may take":
    let build = scratch("settle1")
    defer: removeDir(build)
    let (o, code) = run(["run", scenario, "--pack", pack, "--backend", "cmd:" & broken & " unsettled",
                         "--build", build, "--settle-timeout", "900"])
    checkpoint o
    check code == 1
    check "did not settle within 900 ms" in o

  test "a lane's settle-timeout reaches its runs":
    let build = scratch("settle2")
    defer: removeDir(build)
    let lane = build / "settle.lane.yaml"
    writeFile(lane, "lane: 1\nname: settle\npack: " & pack & "\nbackend: \"cmd:" & broken &
              " unsettled\"\nsettle-timeout: 700\napplicable:\n  - " & scenario & "\n")
    let (o, code) = run(["lane", lane, "--build", build])
    checkpoint o
    check code == 1
    check "did not settle within 700 ms" in o

  test "an application still changing past the settle timeout is waited on, up to the cap":
    # `slow-settle` redraws for 7 s after the input: a fixed 5 s bound failed
    # it; reported progress keeps the runner waiting until it settles
    let build = scratch("settle3")
    defer: removeDir(build)
    let (o, code) = runWithin(["run", scenario, "--pack", pack, "--backend", "cmd:" & broken & " slow-settle",
                         "--build", build], 60_000)
    checkpoint o
    check code == 0

  test "a settle cap of the old fixed bound fails the same application":
    let build = scratch("settle4")
    defer: removeDir(build)
    let (o, code) = runWithin(["run", scenario, "--pack", pack, "--backend", "cmd:" & broken & " slow-settle",
                         "--build", build, "--settle-cap", "5000"], 60_000)
    checkpoint o
    check code == 1
    check "did not settle within 5000 ms after the input: it was still changing" in o

  test "a settle at the cap says what the backend last saw":
    # `quiet-unsettled`: unchanged, but never for the quiet span; the message
    # carries the backend's own reading rather than "still changing"
    let build = scratch("settle6")
    defer: removeDir(build)
    let (o, code) = runWithin(["run", scenario, "--pack", pack, "--backend", "cmd:" & broken & " quiet-unsettled",
                         "--build", build, "--settle-timeout", "1000", "--settle-cap", "3000"], 60_000)
    checkpoint o
    check code == 1
    check "did not settle within 3000 ms after the input (the settle cap): it was unchanged for " &
          "the last 250 ms of the wait, short of the 300 ms quiet span" in o
    check "still changing" notin o

  test "a lane's settle-cap reaches its runs":
    # a cap is never shorter than the settle timeout, so the lane shortens both
    let build = scratch("settle5")
    defer: removeDir(build)
    let lane = build / "cap.lane.yaml"
    writeFile(lane, "lane: 1\nname: cap\npack: " & pack & "\nbackend: \"cmd:" & broken &
              " slow-settle\"\nsettle-timeout: 2000\nsettle-cap: 4000\napplicable:\n  - " & scenario & "\n")
    let (o, code) = runWithin(["lane", lane, "--build", build], 60_000)
    checkpoint o
    check code == 1
    check "did not settle within 4000 ms after the input: it was still changing" in o

suite "a wait's timeout":
  test "a wait whose check is still reading at its deadline overran, even if the check then holds":
    # refapp-slow-read takes 400 ms for every read; the wait's condition holds
    # from the start, and its timeout is 100 ms. The first check starts before
    # the deadline and returns after it: that is an overrun, not a pass.
    let wait = root / "tests/runner/wait-overrun.yaml"
    let (o, code) = run(["run", wait, "--pack", pack, "--backend", "refapp-slow-read", "--json", "--record", "off"])
    checkpoint o
    check code == 1
    check "overran its 100 ms timeout" in o
    check "found the condition holding only after the deadline" in o
    # the same wait, read quickly, passes: the failure is the overrun
    check run(["run", wait, "--pack", pack, "--backend", "refapp", "--record", "off"]).code == 0

  test "a wait that overran without the condition ever holding says so in one sentence":
    # four notes are never there: the overrun message names what the check saw
    let wait = root / "tests/runner/wait-overrun-never.yaml"
    let (o, code) = run(["run", wait, "--pack", pack, "--backend", "refapp-slow-read", "--json", "--record", "off"])
    checkpoint o
    check code == 1
    check "overran its 100 ms timeout" in o
    check "ms, and the condition never held: " in o
    check "and it the condition" notin o

suite "a check reads only the children that decide it":
  # on a backend that locates and reads children one at a time (the reference
  # backend with its one-call children read withheld)
  test "some decided by the first of thirty children locates one child, not thirty":
    # thirty notes, only the first pinned: `has-pinned` ("some note: note.pinned
    # == true") holds at the first child. The transcript of the JSON-lines
    # backend counts the runner's child locates.
    let t = getTempDir() / ("dvs-lazy-" & $getCurrentProcessId())
    defer: removeFile(t)
    let (o, code) = run(["run", root / "tests/runner/lazy-some.yaml", "--pack", pack,
                         "--backend", "cmd:" & refapp & " --without=observe.children", "--record", "off"],
                        [("DVS_PROTOCOL_TRANSCRIPT", t)])
    checkpoint o
    check code == 0
    var childLocates = 0
    for line in lines(t):
      if line.startsWith("> ") and "\"call\":\"locate\"" in line and "\"text\":\"child\"" in line:
        inc childLocates
    checkpoint $childLocates & " child locates"
    check childLocates == 1

  test "a count compared with zero locates one child, not thirty":
    # `settled-selection` is "count(note) >= 0", over thirty notes
    let t = getTempDir() / ("dvs-lazy-count-" & $getCurrentProcessId())
    defer: removeFile(t)
    let (o, code) = run(["run", root / "tests/runner/lazy-count.yaml", "--pack", pack,
                         "--backend", "cmd:" & refapp & " --without=observe.children", "--record", "off"],
                        [("DVS_PROTOCOL_TRANSCRIPT", t)])
    checkpoint o
    check code == 0
    var childLocates = 0
    for line in lines(t):
      if line.startsWith("> ") and "\"call\":\"locate\"" in line and "\"text\":\"child\"" in line:
        inc childLocates
    checkpoint $childLocates & " child locates"
    check childLocates == 1

suite "the stage timeout":
  # The one stand-in: tests/support/broken_backend.nim `slow-stage`, a real
  # process on the real protocol whose stage takes 1.5 s and then works, so
  # the run's stage limit decides whether the stage fails.
  let broken = bin / "broken-backend"
  let scenario = root / "tests/runner/broken-backend.yaml"

  test "--stage-timeout is how long a stage call may take":
    let build = scratch("stage1")
    defer: removeDir(build)
    let (o, code) = run(["run", scenario, "--pack", pack, "--backend", "cmd:" & broken & " slow-stage",
                         "--build", build, "--stage-timeout", "600"])
    checkpoint o
    check code == 2
    check "stage: backend 'broken-backend' did not answer within 600 ms" in o
    check "stage-timeout" in o
    # a limit the stage fits in: it runs, and the limit reached it as $timeoutMs
    let (o2, code2) = run(["run", scenario, "--pack", pack, "--backend", "cmd:" & broken & " slow-stage",
                           "--build", build, "--stage-timeout", "10000"])
    checkpoint o2
    check code2 == 0

  test "a lane's stage-timeout reaches its runs":
    let build = scratch("stage2")
    defer: removeDir(build)
    let lane = build / "stage.lane.yaml"
    writeFile(lane, "lane: 1\nname: stage\npack: " & pack & "\nbackend: \"cmd:" & broken &
              " slow-stage\"\nstage-timeout: 700\napplicable:\n  - " & scenario & "\n")
    let (o, code) = run(["lane", lane, "--build", build])
    checkpoint o
    check code == 1
    check "did not answer within 700 ms" in o

  test "without a limit, a stage call may take 120 s":
    let build = scratch("stage3")
    defer: removeDir(build)
    let transcript = build / "transcript.txt"
    let (o, code) = run(["run", scenario, "--pack", pack, "--backend", "cmd:" & broken & " slow-stage",
                         "--build", build], [("DVS_PROTOCOL_TRANSCRIPT", transcript)])
    checkpoint o
    check code == 0
    check "\"$timeoutMs\":120000" in readFile(transcript)

suite "documentation captures":
  test "a capture run with a live clock on screen fails unless the clock is declared":
    let build = scratch("volatile")
    defer: removeDir(build)
    let (o, code) = run(["run", here / "clock-capture.yaml", "--pack", pack, "--backend", "refapp",
                         "--record", "always", "--deterministic"], [("BUILD_DIR", build)])
    checkpoint o
    check code == 1
    check "an undeclared volatile region" in o
    check "lines 1" in o
    let (o2, code2) = run(["run", here / "clock-capture.yaml", "--pack", pack, "--backend", "refapp",
                           "--record", "always", "--deterministic", "--pin", "clock"],
                          [("BUILD_DIR", build)])
    checkpoint o2
    check code2 == 0

  test "two deterministic runs produce byte-identical captures":
    let build = scratch("identical")
    defer: removeDir(build)
    var files: seq[seq[string]]
    for i in 0 .. 1:
      let (o, code) = run(["run", here / "clock-capture.yaml", "--pack", pack, "--backend", "refapp",
                           "--record", "always", "--deterministic", "--pin", "clock",
                           "--env", "TZ=UTC", "--env", "LANG=C.UTF-8"], [("BUILD_DIR", build)])
      checkpoint o
      check code == 0
      sleep(1100)   # the clock moves on between the runs
      var fs: seq[string]
      for name in ["first-selected", "last-selected"]:
        let (p, c) = run(["capture-path", "scenario=recordings/clock-capture", "capture=" & name,
                          "--build", build])
        check c == 0
        fs.add p.strip
      files.add fs
    check files[0] != files[1]
    # the casts, on the virtual timeline, with the clock masked
    check readFile(files[0][0].parentDir.parentDir / "session.cast") ==
          readFile(files[1][0].parentDir.parentDir / "session.cast")
    for k in 0 .. 1:
      check readFile(files[0][k]) == readFile(files[1][k])
      check "#" in readFile(files[0][k]).splitLines[0]    # the clock, masked
    let m = parseJson(readFile(files[1][0].parentDir.parentDir / "manifest.json"))
    check m["deterministic"].getBool
    check m["mode"].getStr == "virtual"
    check m["environment"]["TZ"].getStr == "UTC"
    check m["pinned"] == %["clock"]

  test "declared volatile regions need a backend that masks them":
    let build = scratch("nomask")
    defer: removeDir(build)
    let (o, code) = run(["run", here / "clock-capture.yaml", "--pack", pack, "--backend",
                         "refapp-no-mask", "--record", "always", "--deterministic", "--pin", "clock"],
                        [("BUILD_DIR", build)])
    checkpoint o
    check code == 3
    check "--pin needs record.mask" in o

  test "a stopped clock is not volatile":
    let build = scratch("stopped")
    defer: removeDir(build)
    let (o, code) = run(["run", here / "stopped-clock-capture.yaml", "--pack", pack, "--backend",
                         "refapp", "--record", "always", "--deterministic"], [("BUILD_DIR", build)])
    checkpoint o
    check code == 0

  test "a passing run keeps its captures without --record always, and only them":
    let build = scratch("keepcap")
    defer: removeDir(build)
    let (o, code) = run(["run", here / "clock-capture.yaml", "--pack", pack, "--backend", "refapp",
                         "--build", build])
    checkpoint o
    check code == 0
    let (p, c) = run(["capture-path", "scenario=recordings/clock-capture", "capture=last-selected",
                      "--build", build])
    checkpoint p
    check c == 0
    let path = p.strip.splitLines[0]
    check path.extractFilename.startsWith("6-last-selected.")
    check fileExists(path)
    let dir = path.parentDir.parentDir
    var kept: seq[string]
    for f in walkDirRec(dir, relative = true): kept.add f
    kept.sort()
    checkpoint $kept
    # the two captures and the manifest; no per-step stills, states or media
    check kept.len >= 3
    check kept.allIt(it == "manifest.json" or it.startsWith("steps/3-first-selected.") or
                     it.startsWith("steps/6-last-selected."))
    let m = parseJson(readFile(dir / "manifest.json"))
    check m["outcome"].getStr == "passed"
    check m["media"].getElems.len == 0
    check m["steps"][0].getOrDefault("artifacts").getElems.len == 0

  test "a citation resolves to the capture the named step produced":
    let build = scratch("cite")
    defer: removeDir(build)
    check run(["run", here / "clock-capture.yaml", "--pack", pack, "--backend", "refapp",
               "--record", "always", "--deterministic", "--pin", "clock"],
              [("BUILD_DIR", build)]).code == 0
    let (p, c) = run(["capture-path", "scenario=recordings/clock-capture", "capture=last-selected",
                      "--build", build])
    check c == 0
    let path = p.strip
    # the sixth step produced it
    check path.extractFilename == "6-last-selected.txt"
    check fileExists(path)
    let m = parseJson(readFile(path.parentDir.parentDir / "manifest.json"))
    check m["steps"][5]["name"].getStr == "last-selected"
    check m["steps"][5]["artifacts"][0].getStr == path
    # a capture no step produced is not resolved
    let (o2, c2) = run(["capture-path", "scenario=recordings/clock-capture", "capture=nothing",
                        "--build", build])
    check c2 == 1
    check "no step" in o2
    # a span of steps, on the virtual timeline of a deterministic run
    let (s, c3) = run(["capture-path", "scenario=recordings/clock-capture", "steps=2..4",
                       "--build", build])
    check c3 == 0
    let span = parseJson(s.strip.splitLines[^1])
    check span["virtual"].getBool
    check span["fromMs"].getFloat == m["steps"][1]["virtualStartMs"].getFloat
    check span["toMs"].getFloat == m["steps"][3]["virtualEndMs"].getFloat

# Where a recording may go inside a shared system directory: only inside a
# directory there that is the user's own. A CI runner's private work
# directory (/var/lib/github-runner-work, owned by the runner's user, 0755)
# takes recordings; /var itself, /var/tmp (everyone's, sticky), a directory of
# another user's and one the user shares with its group do not. The owners
# and modes are given, so every case runs as any user.

const ciUid = Uid(1001)
const rootUid = Uid(0)

proc fakeDirs(entries: openArray[(string, Uid, int)]): DirStat =
  var t = initTable[string, DirOwner]()
  for (p, u, m) in entries: t[p] = DirOwner(uid: u, mode: Mode(m))
  result = proc (p: string): Option[DirOwner] =
    if p in t: some(t[p]) else: none(DirOwner)

let ciDirs = fakeDirs([("/var", rootUid, 0o755), ("/var/lib", rootUid, 0o755),
                         ("/var/lib/github-runner-work", ciUid, 0o755),
                         ("/var/lib/github-runner-work/app", ciUid, 0o755),
                         ("/var/tmp", rootUid, 0o1777), ("/var/tmp/mine", ciUid, 0o700),
                         ("/var/lib/other", Uid(1002), 0o755),
                         ("/var/lib/shared", ciUid, 0o775),
                         ("/var/lib/shared/inner", ciUid, 0o755),
                         ("/etc", rootUid, 0o755)])

proc refusalFor(dir: string): string =
  try:
    checkRunDir(dir, ciDirs, ciUid)
    ""
  except RunDirError as e: e.msg

suite "recordings inside a shared system directory":
  test "a ciDirs's private work directory takes recordings, at any depth":
    check refusalFor("/var/lib/github-runner-work/app/build/scenario-runs/s/b/r") == ""
    check ownPrivateDir("/var/lib/github-runner-work/app/build", "/var", ciUid, ciDirs) ==
      "/var/lib/github-runner-work"

  test "the shared system directory itself and its rootUid-owned directories do not":
    for d in ["/var/runs", "/var/lib/runs", "/etc/runs"]:
      check "a shared system directory" in refusalFor(d)

  test "a directory of the user's under one everyone writes to does not":
    check "a shared system directory (/var)" in refusalFor("/var/tmp/mine/runs")

  test "another user's directory does not":
    check "a shared system directory" in refusalFor("/var/lib/other/runs")

  test "a directory the user shares with its group does not, but one of its own inside it does":
    check "a shared system directory" in refusalFor("/var/lib/shared/runs")
    check refusalFor("/var/lib/shared/inner/runs") == ""

  test "a directory that is not there proves nothing":
    check "a shared system directory" in refusalFor("/var/lib/absent/runs")

  test "the refusal says what would be allowed":
    check "a directory there that is your own" in refusalFor("/var/lib/runs")

suite "UXS scenario filename stems":
  test "scenarioStem and safeName strip .uxs.yaml cleanly":
    check scenarioStem("demos/intro.uxs.yaml") == "intro"
    check scenarioStem("demos/intro.uxs.yml") == "intro"
    check scenarioStem("demos/intro.yaml") == "intro"
    check scenarioStem("demos/intro.json") == "intro"
    check safeName("intro.uxs.yaml") == "intro"
    check safeName("notes/archive-from-keyboard") == "notes-archive-from-keyboard"
