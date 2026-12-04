## The backend protocol (§6.2), as a Nim interface.
##
## A backend answers a few narrow calls; everything else — flow expansion, the
## capability check, the stage boundary, sequencing, synchronisation, matching,
## named assertions, pacing, timeouts, results and the recording manifest — is
## the runner's. The same calls travel over JSON lines for out-of-process
## backends (`jsonlines.nim`), with the messages of
## `schemas/v1/backend-protocol.schema.json`.
##
## Values cross the interface as JSON, so a binding in any language produces
## exactly what the runner evaluates.

import std/[json, options]

const
  ProtocolVersion* = 1
  DefaultStageTimeoutMs* = 120_000
    ## How long one stage call may take unless the run says otherwise (a
    ## lane's `stage-timeout:`, `dvs run --stage-timeout`). The runner passes
    ## the limit to the stage as `$timeoutMs`.
  DefaultSettleCapMs* = 60_000
    ## How long the implicit `settled` after an input may take in all while
    ## the backend reports the application still changing (`awaitProgress`),
    ## unless the run says otherwise (a lane's `settle-cap:`,
    ## `dvs run --settle-cap`).
  ClientCallTimeoutMs* = 660_000
    ## How long the runner waits for a `client` call: the Playwright arm's
    ## 600 s limit on a page's load, plus the time around it

type
  BackendErrorKind* = enum
    beUnsupported = "unsupported"    ## the backend cannot perform this at all
    beRefused = "refused"            ## it cannot deliver this input (e.g. a key)
    beNotFound = "not-found"         ## an instance id is no longer valid
    beStageClosed = "stage-closed"   ## a stage call after end-stage
    beStage = "stage"                ## a stage procedure failed
    beProtocol = "protocol"          ## a malformed request or response
    beCrashed = "crashed"            ## the backend process died or did not answer
    beInternal = "internal"

  BackendError* = object of CatchableError
    kind*: BackendErrorKind

  LocateOutcome* = enum
    loOne = "one", loNone = "none", loAmbiguous = "ambiguous"

  LocateResult* = object
    outcome*: LocateOutcome
    instance*: string           ## loOne: an opaque id, valid until the next `send`
    role*: string               ## loOne: the role of the instance
    candidates*: seq[string]    ## loNone / loAmbiguous: what the backend did see

  RecordOp* = enum
    recStart = "start", recMark = "mark", recStill = "still", recStop = "stop"

  BindingDecl* = object
    ## What a binding can deliver for one role on this backend (§4.9).
    affordances*: seq[string]
    properties*: seq[string]

  Hello* = object
    backend*: string
    version*: string
    platform*: string           ## linux, macos, windows
    capabilities*: seq[string]
    bindings*: JsonNode         ## role -> { affordances, properties }; null when undeclared
    units*: string              ## "cell" or "px": the unit of geometry and paths

  ChildRead* = object
    ## One child of a `children` answer: its instance id and the properties
    ## asked for, as `read` would give them.
    instance*: string
    values*: JsonNode

  ChildrenRead* = object
    ## What `children` answers.
    children*: seq[ChildRead]
      ## in the order `locate` with ordinal 1, 2, … gives them
    truncated*: bool
      ## there were more than the limit

  ChildrenAtRead* = object
    ## What `children` with a locator answers: the target resolved as `locate`
    ## would, and, when that is one instance, its children of the role asked
    ## for, from the same reading.
    parent*: LocateResult
    read*: ChildrenRead

  AwaitOutcome* = object
    ## What `awaitProgress` answers.
    met*: bool
    progress*: bool
      ## Not met, but still progressing at the deadline. Always false when
      ## `met`.
    reason*: string
      ## With `progress`: what the backend last observed, in a few words
      ## ("it was still changing …", "it was unchanged for the last 200 ms, short
      ## of …"), for the message of a settle that reaches the cap; "" when it
      ## does not say.

  Backend* = ref object
    ## One backend session. Every proc may raise `BackendError`.
    hello*: proc (): Hello {.closure.}
    stage*: proc (use: string; args: JsonNode) {.closure.}
    endStage*: proc () {.closure.}
    resolveChord*: proc (operation: string): Option[string] {.closure.}
    locate*: proc (locator: JsonNode): LocateResult {.closure.}
      ## `locator` is the parsed form: a list of segments
      ## ({role, keys, ordinal} | {focused: true} | {ancestor: role}).
    read*: proc (instance: string; properties: seq[string]): JsonNode {.closure.}
      ## { property: value }. "geometry" is { x, y, w, h, visible }.
    children*: proc (instance, role: string; properties: seq[string]; limit: int): ChildrenRead {.closure.}
      ## The children of `instance` with role `role`, each with `properties`
      ## read, from one reading of the surface: what locating ordinal 1, 2, …
      ## and reading each would give, in one call. At most `limit` (0: all),
      ## `truncated` when there were more. Used only when the backend
      ## declares `observe.children`; nil for one that does not.
    childrenAt*: proc (locator: JsonNode; role: string; properties: seq[string];
                       limit: int): ChildrenAtRead {.closure.}
      ## `children` with the parent named by a locator: the parent resolved as
      ## `locate` would and its children read, from ONE reading of the surface,
      ## so a predicate over a node's children costs one reading per check.
      ## Used only when the backend declares `observe.children.by-locator`;
      ## nil for one that does not.
    send*: proc (action: JsonNode) {.closure.}
      ## A normalised input step with its targets resolved to instance ids
      ## ("target", "from", "to", "via") and, in realistic runs, "timing".
    delivered*: proc (): JsonNode {.closure.}
      ## What the last `send` delivered, in the backend's units, when the
      ## backend says: `{"pointer": [{action, x, y, ...}]}`, each pointer
      ## action where it landed (an anchor the backend resolved inside the
      ## target). nil, or a nil answer, when it does not say; the runner's
      ## input timeline then places a pointer action at its target's centre.
    await*: proc (condition: string; instance: string; timeoutMs: int): bool {.closure.}
      ## A named sync condition (`settled`, a pack condition, or a role's
      ## condition on `instance`). False when the deadline passed.
    awaitProgress*: proc (condition: string; instance: string; timeoutMs: int): AwaitOutcome {.closure.}
      ## `await` that also says, when the condition is not met, whether it
      ## was still progressing at the deadline (for `settled`: the window was
      ## still changing, or a capture was still being taken), so that a longer
      ## wait may meet it. nil for a backend that does not report progress;
      ## the runner then uses `await`.
    record*: proc (op: RecordOp; args: JsonNode): JsonNode {.closure.}
    act*: proc (use: string; args: JsonNode) {.closure.}
      ## An `act` step (Proposal-Outside-Actions.md): a change outside the
      ## application, by its declared name and arguments. nil for a backend
      ## that cannot make one (no `act` capability).
    client*: proc (op: string; args: JsonNode) {.closure.}
      ## A client of the application as a whole (Proposal-Multiple-Clients.md):
      ## `adopt` names the client the stage opened, `open` opens one more
      ## ({name, open, isolation}), `select` addresses the calls that follow to
      ## one ({name}), `reload`, `duplicate` ({name, from}) and `close`. Instance
      ## ids are a client's own; after a `select` the runner locates again.
      ## nil for a backend with one client (no `client.*` capability).
    hit*: proc (x, y: float): Option[string] {.closure.}
      ## The deepest role instance at a point, as a locator (tooling only).
    close*: proc () {.closure.}
    log*: proc (): string {.closure.}
      ## What the backend wrote about itself (an out-of-process backend's
      ## stderr), for a failed run's `failure/backend.log`; nil when it keeps
      ## no log.

proc backendError*(kind: BackendErrorKind; msg: string): ref BackendError =
  result = newException(BackendError, msg)
  result.kind = kind

proc toJson*(h: Hello): JsonNode =
  %*{"backend": h.backend, "version": h.version, "platform": h.platform,
     "capabilities": h.capabilities,
     "bindings": (if h.bindings == nil: newJNull() else: h.bindings), "units": h.units}

proc helloFromJson*(j: JsonNode): Hello =
  result.backend = j{"backend"}.getStr
  result.version = j{"version"}.getStr
  result.platform = j{"platform"}.getStr("linux")
  for c in j{"capabilities"}.getElems: result.capabilities.add c.getStr
  result.bindings = (if j.hasKey("bindings"): j["bindings"] else: newJNull())
  result.units = j{"units"}.getStr("px")

proc toJson*(r: LocateResult): JsonNode =
  result = %*{"outcome": $r.outcome}
  if r.outcome == loOne:
    result["instance"] = %r.instance
    result["role"] = %r.role
  if r.candidates.len > 0: result["candidates"] = %r.candidates

proc locateFromJson*(j: JsonNode): LocateResult =
  case j{"outcome"}.getStr
  of "one": result.outcome = loOne
  of "none": result.outcome = loNone
  of "ambiguous": result.outcome = loAmbiguous
  else: raise backendError(beProtocol, "locate: unknown outcome " & $j{"outcome"})
  result.instance = j{"instance"}.getStr
  result.role = j{"role"}.getStr
  for c in j{"candidates"}.getElems: result.candidates.add c.getStr
