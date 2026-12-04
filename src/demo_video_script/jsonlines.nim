## The backend protocol over JSON lines on stdio (§6.2).
##
## `spawnJsonLinesBackend` starts a backend process and implements `Backend` by
## writing one request per line to its stdin and reading one response per line
## from its stdout. A crash, a line that is not a JSON response, a response to
## another request, or no answer before the deadline is a `BackendError` of kind
## `crashed` or `protocol` naming the backend — never a hang and never a guess.
## The backend's stderr is kept as its log.
##
## `serveJsonLines` is the other end: it hosts an in-process `Backend` on stdin
## and stdout, so an adapter written in Nim can also be reached out of process.
##
## Messages (schemas/v1/backend-protocol.schema.json):
##   request   {"id": n, "call": "<name>", …arguments}
##   response  {"id": n, "ok": true, …result} | {"id": n, "ok": false,
##             "error": {"kind": "<kind>", "message": "…"}}
## `DVS_PROTOCOL_TRANSCRIPT=<file>` makes the client append every line it sends
## (`> `) and receives (`< `) to that file.

import std/[json, os, osproc, options, posix, strutils, streams, times, monotimes]
import ./backend

type
  Conn = ref object
    p: Process
    name: string
    nextId: int
    buf: string
    errBuf: string
    transcript: File
    hasTranscript: bool
    dead: bool

proc defaultCallTimeoutMs(): int =
  ## How long a call may take before the backend is declared unresponsive;
  ## `DVS_BACKEND_TIMEOUT_MS` overrides the 30 s default.
  try: parseInt(getEnv("DVS_BACKEND_TIMEOUT_MS", "30000")) except ValueError: 30_000

proc callLimitMs*(floorMs, configuredMs: int): int =
  ## How long a call that does a step's work may take (`send`, `record`,
  ## `act`, `client`): at least `floorMs`, and as long as the run allows
  ## (`DVS_BACKEND_TIMEOUT_MS`) when that is longer. A recording's stop that
  ## finishes a long run's video can take minutes.
  max(floorMs, configuredMs)

const StepCallFloorMs = 120_000

proc crashed(c: Conn; msg: string): ref BackendError =
  var log = c.errBuf.strip
  if log.len > 2000: log = "…" & log[^2000 .. ^1]
  backendError(beCrashed, "backend '" & c.name & "' " & msg &
    (if log.len > 0: "; its log ends with: " & log else: ""))

proc drainErr(c: Conn) =
  let fd = c.p.errorHandle
  var pfd = TPollfd(fd: fd.cint, events: POLLIN)
  while poll(addr pfd, 1, 0) > 0 and (pfd.revents and POLLIN) != 0:
    var chunk = newString(4096)
    let n = read(fd.cint, addr chunk[0], 4096)
    if n <= 0: break
    chunk.setLen(n)
    c.errBuf.add chunk
    if c.errBuf.len > 1_000_000: c.errBuf = c.errBuf[^500_000 .. ^1]

proc readLine(c: Conn; timeoutMs: int; limitHint = ""): string =
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  let outFd = c.p.outputHandle.cint
  let errFd = c.p.errorHandle.cint
  while true:
    let nl = c.buf.find('\n')
    if nl >= 0:
      result = c.buf[0 ..< nl]
      c.buf = c.buf[nl + 1 .. ^1]
      return
    let left = int((deadline - getMonoTime()).inMilliseconds)
    if left <= 0:
      raise c.crashed("did not answer within " & $timeoutMs & " ms" & limitHint)
    var fds = [TPollfd(fd: outFd, events: POLLIN), TPollfd(fd: errFd, events: POLLIN)]
    let r = poll(addr fds[0], 2, min(left, 200).cint)
    if r < 0:
      if errno == EINTR: continue
      raise c.crashed("poll failed")
    if (fds[1].revents and (POLLIN or POLLHUP)) != 0:
      var chunk = newString(4096)
      let n = read(errFd, addr chunk[0], 4096)
      if n > 0:
        chunk.setLen(n)
        c.errBuf.add chunk
    if (fds[0].revents and (POLLIN or POLLHUP or POLLERR)) != 0:
      var chunk = newString(65536)
      let n = read(outFd, addr chunk[0], 65536)
      if n <= 0:
        c.dead = true
        c.drainErr()
        let code = c.p.waitForExit(1000)
        raise c.crashed("exited" & (if code != -1: " with status " & $code else: "") &
          " without answering")
      chunk.setLen(n)
      c.buf.add chunk

proc call(c: Conn; name: string; args: JsonNode; timeoutMs = -1; limitHint = ""): JsonNode =
  if c.dead: raise c.crashed("is no longer running")
  let timeoutMs = (if timeoutMs < 0: defaultCallTimeoutMs() else: timeoutMs)
  inc c.nextId
  var req = (if args == nil: newJObject() else: args.copy)
  req["id"] = %c.nextId
  req["call"] = %name
  let line = $req
  if c.hasTranscript:
    c.transcript.writeLine("> " & line)
    c.transcript.flushFile()
  try:
    c.p.inputStream.write(line & "\n")
    c.p.inputStream.flush()
  except IOError, OSError:
    c.dead = true
    raise c.crashed("closed its input")
  let resp = c.readLine(timeoutMs, limitHint)
  if c.hasTranscript:
    c.transcript.writeLine("< " & resp)
    c.transcript.flushFile()
  var j: JsonNode
  try: j = parseJson(resp)
  except JsonParsingError, ValueError:
    raise backendError(beProtocol, "backend '" & c.name & "' wrote a line that is not JSON: " &
      resp[0 ..< min(resp.len, 200)])
  if j.kind != JObject or j{"id"}.getInt(-1) != c.nextId or not j.hasKey("ok"):
    raise backendError(beProtocol, "backend '" & c.name & "' answered request " & $c.nextId &
      " with " & resp[0 ..< min(resp.len, 200)])
  if not j["ok"].getBool:
    let e = j{"error"}
    var kind = beInternal
    try: kind = parseEnum[BackendErrorKind](e{"kind"}.getStr("internal"))
    except ValueError: kind = beProtocol
    raise backendError(kind, e{"message"}.getStr("(no message)"))
  j

proc spawnJsonLinesBackend*(command: string; args: seq[string] = @[]; workDir = "";
                            name = ""): Backend =
  let p = startProcess(command, workingDir = workDir, args = args,
                       options = {poUsePath})
  let c = Conn(p: p, name: (if name != "": name else: command.extractFilename))
  let tpath = getEnv("DVS_PROTOCOL_TRANSCRIPT")
  if tpath != "":
    c.transcript = open(tpath, fmAppend)
    c.hasTranscript = true
  result = Backend()
  result.hello = proc (): Hello =
    helloFromJson(c.call("hello", %*{"protocol": ProtocolVersion}))
  result.stage = proc (use: string; args: JsonNode) =
    # the run's limit for a stage call, which the runner passes as `$timeoutMs`
    let limit = (if args != nil and args{"$timeoutMs"}.getInt(0) > 0: args["$timeoutMs"].getInt
                 else: DefaultStageTimeoutMs)
    discard c.call("stage", %*{"use": use, "with": args}, limit,
                   " (the stage's time limit; a lane raises it with `stage-timeout:`, " &
                   "`dvs run` with --stage-timeout)")
  result.endStage = proc () = discard c.call("end-stage", nil)
  result.resolveChord = proc (operation: string): Option[string] =
    let j = c.call("resolve-chord", %*{"operation": operation})
    if j{"chord"}.kind == JString: some(j["chord"].getStr) else: none(string)
  result.locate = proc (locator: JsonNode): LocateResult =
    locateFromJson(c.call("locate", %*{"locator": locator}))
  result.read = proc (instance: string; properties: seq[string]): JsonNode =
    c.call("read", %*{"instance": instance, "properties": properties}){"values"}
  # used only when the backend's hello declares observe.children
  result.children = proc (instance, role: string; properties: seq[string]; limit: int): ChildrenRead =
    var req = %*{"instance": instance, "role": role, "properties": properties}
    if limit > 0: req["limit"] = %limit
    let j = c.call("children", req)
    for k in j{"children"}.getElems:
      result.children.add ChildRead(instance: k{"instance"}.getStr,
                                    values: (if k{"values"} == nil: newJObject() else: k["values"]))
    result.truncated = j{"truncated"}.getBool
  var lastDelivered: JsonNode = nil
  # used only when the backend's hello declares observe.children.by-locator
  result.childrenAt = proc (locator: JsonNode; role: string; properties: seq[string];
                            limit: int): ChildrenAtRead =
    var req = %*{"locator": locator, "role": role, "properties": properties}
    if limit > 0: req["limit"] = %limit
    let j = c.call("children", req)
    result.parent = locateFromJson(j)
    for k in j{"children"}.getElems:
      result.read.children.add ChildRead(instance: k{"instance"}.getStr,
                                         values: (if k{"values"} == nil: newJObject() else: k["values"]))
    result.read.truncated = j{"truncated"}.getBool
  result.send = proc (action: JsonNode) =
    lastDelivered = nil
    let j = c.call("send", %*{"action": action}, callLimitMs(StepCallFloorMs, defaultCallTimeoutMs()))
    # a backend that says where its pointer actions landed answers with
    # `delivered`; one that does not answers `{ok}` alone
    if j != nil and j.kind == JObject and j{"delivered"} != nil and j["delivered"].kind == JObject:
      lastDelivered = j["delivered"]
  result.delivered = proc (): JsonNode = lastDelivered
  result.await = proc (condition, instance: string; timeoutMs: int): bool =
    c.call("await", %*{"condition": condition, "instance": instance, "timeoutMs": timeoutMs},
           timeoutMs + 10_000){"met"}.getBool
  # a backend that does not report progress answers without the field: not
  # progressing, which is what `await` alone meant
  result.awaitProgress = proc (condition, instance: string; timeoutMs: int): AwaitOutcome =
    let j = c.call("await", %*{"condition": condition, "instance": instance,
                               "timeoutMs": timeoutMs}, timeoutMs + 10_000)
    AwaitOutcome(met: j{"met"}.getBool, progress: j{"progress"}.getBool, reason: j{"reason"}.getStr)
  result.record = proc (op: RecordOp; args: JsonNode): JsonNode =
    var a = (if args == nil: newJObject() else: args.copy)
    a["op"] = %($op)
    c.call("record", a, callLimitMs(StepCallFloorMs, defaultCallTimeoutMs()))
  result.act = proc (use: string; args: JsonNode) =
    discard c.call("act", %*{"use": use, "with": (if args == nil: newJObject() else: args)}, callLimitMs(StepCallFloorMs, defaultCallTimeoutMs()))
  result.client = proc (op: string; args: JsonNode) =
    var a = (if args == nil: newJObject() else: args.copy)
    a["op"] = %op
    # Opening, duplicating or reloading a client waits for the page to load,
    # which a browser backend allows minutes on a loaded machine (the
    # Playwright arm's `OPEN_WAIT`, 600 s): at 120 s the runner gave up on a
    # duplicate the arm was still loading, at load ~140.
    discard c.call("client", a, callLimitMs(ClientCallTimeoutMs, defaultCallTimeoutMs()))
  result.hit = proc (x, y: float): Option[string] =
    let j = c.call("hit", %*{"x": x, "y": y})
    if j{"locator"}.kind == JString: some(j["locator"].getStr) else: none(string)
  result.log = proc (): string =
    if not c.dead: c.drainErr()
    c.errBuf
  result.close = proc () =
    if not c.dead:
      try: discard c.call("shutdown", nil, 5_000)
      except BackendError: discard
    c.dead = true
    if c.p.running:
      sleep(50)
      if c.p.running: c.p.terminate()
    discard c.p.waitForExit(5_000)
    c.p.close()
    if c.hasTranscript: c.transcript.close()

# --- serving ---------------------------------------------------------------------------

proc errorResponse(id: JsonNode; kind: BackendErrorKind; msg: string): JsonNode =
  %*{"id": id, "ok": false, "error": {"kind": $kind, "message": msg}}

proc dispatch*(b: Backend; req: JsonNode): JsonNode =
  let id = req{"id"}
  if id == nil or id.kind != JInt:
    return errorResponse(newJNull(), beProtocol, "a request needs an integer id")
  try:
    var res = newJObject()
    case req{"call"}.getStr
    of "hello":
      res = b.hello().toJson
    of "stage":
      b.stage(req{"use"}.getStr, req{"with"})
    of "end-stage":
      b.endStage()
    of "resolve-chord":
      let r = b.resolveChord(req{"operation"}.getStr)
      res["chord"] = (if r.isSome: %r.get else: newJNull())
    of "locate":
      res = b.locate(req{"locator"}).toJson
    of "read":
      var props: seq[string]
      for p in req{"properties"}.getElems: props.add p.getStr
      res["values"] = b.read(req{"instance"}.getStr, props)
    of "children":
      if req.hasKey("locator"):
        if b.childrenAt == nil:
          raise backendError(beUnsupported, "this backend resolves no parent and reads its " &
            "children in one call (it does not declare observe.children.by-locator)")
        var lprops: seq[string]
        for p in req{"properties"}.getElems: lprops.add p.getStr
        let ca = b.childrenAt(req["locator"], req{"role"}.getStr, lprops, req{"limit"}.getInt(0))
        res = ca.parent.toJson
        var lkids = newJArray()
        for k in ca.read.children: lkids.add %*{"instance": k.instance, "values": k.values}
        res["children"] = lkids
        res["truncated"] = %ca.read.truncated
      else:
        if b.children == nil:
          raise backendError(beUnsupported, "this backend reads no children in one call " &
            "(it does not declare observe.children)")
        var props: seq[string]
        for p in req{"properties"}.getElems: props.add p.getStr
        let cr = b.children(req{"instance"}.getStr, req{"role"}.getStr, props,
                            req{"limit"}.getInt(0))
        var kids = newJArray()
        for k in cr.children: kids.add %*{"instance": k.instance, "values": k.values}
        res["children"] = kids
        res["truncated"] = %cr.truncated
    of "send":
      b.send(req{"action"})
      if b.delivered != nil:
        let d = b.delivered()
        if d != nil and d.kind == JObject and d.len > 0: res["delivered"] = d
    of "await":
      if b.awaitProgress != nil:
        let o = b.awaitProgress(req{"condition"}.getStr, req{"instance"}.getStr,
                                req{"timeoutMs"}.getInt(5000))
        res["met"] = %o.met
        if not o.met and o.progress:
          res["progress"] = %true
          if o.reason.len > 0: res["reason"] = %o.reason
      else:
        res["met"] = %b.await(req{"condition"}.getStr, req{"instance"}.getStr,
                              req{"timeoutMs"}.getInt(5000))
    of "record":
      let op = parseEnum[RecordOp](req{"op"}.getStr)
      res = b.record(op, req)
      if res == nil: res = newJObject()
    of "act":
      if b.act == nil:
        return errorResponse(id, beUnsupported, "this backend makes no changes outside the application")
      b.act(req{"use"}.getStr, (if req{"with"}.isNil: newJObject() else: req["with"]))
    of "client":
      if b.client == nil:
        return errorResponse(id, beUnsupported, "this backend has one client")
      var args = req.copy
      for k in ["id", "call", "op"]: args.delete(k)
      b.client(req{"op"}.getStr, args)
    of "hit":
      let r = b.hit(req{"x"}.getFloat, req{"y"}.getFloat)
      res["locator"] = (if r.isSome: %r.get else: newJNull())
    of "shutdown":
      discard
    else:
      return errorResponse(id, beProtocol, "unknown call '" & req{"call"}.getStr & "'")
    res["id"] = id
    res["ok"] = %true
    res
  except BackendError as e:
    errorResponse(id, e.kind, e.msg)
  except CatchableError as e:
    errorResponse(id, beInternal, e.msg)

proc serveJsonLines*(b: Backend; input = stdin; output = stdout) =
  ## Serves requests until `shutdown` or end of input.
  var line: string
  while input.readLine(line):
    if line.strip.len == 0: continue
    var req: JsonNode
    try: req = parseJson(line)
    except JsonParsingError, ValueError:
      output.writeLine($errorResponse(newJNull(), beProtocol, "not JSON: " & line[0 ..< min(80, line.len)]))
      output.flushFile()
      continue
    let resp = dispatch(b, req)
    output.writeLine($resp)
    output.flushFile()
    if req{"call"}.getStr == "shutdown": break
  if b.close != nil: b.close()
