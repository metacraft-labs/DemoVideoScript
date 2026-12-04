## The one runner (§6.2): everything that is not medium-specific.
##
## Parsing and linting happen before; then, in order: flow expansion, the
## capability check (before the stage runs), the stage, the closing of the
## stage channel, and the steps — each input action followed by the pack's
## `settled` condition, observations evaluated here, waits polled here or
## delegated by name to the backend, pacing and dwell enacted in realistic runs,
## per-step results and the recording manifest written as the run goes.

import std/[json, os, osproc, times, monotimes, tables, strutils, options, sets, math, sequtils]
import ./model, ./yaml, ./scenario, ./lint, ./backend, ./eval, ./pacing, ./emit, ./predicates,
  ./grammar, ./inputs

const RunnerVersion* = "0.1.0"

type
  TimingMode* = enum
    tmFast = "fast", tmRealistic = "realistic", tmVirtual = "virtual"

  RecordPolicy* = enum
    rpOff = "off", rpOnFailure = "on-failure", rpAlways = "always"

  RunOutcome* = enum
    roPassed = "passed", roFailed = "failed", roUnsupported = "unsupported", roError = "error"

  StepStatus* = enum
    ssPassed = "passed", ssFailed = "failed", ssNotRun = "not-run"

  RunOptions* = object
    mode*: TimingMode
    seed*: int64
    record*: RecordPolicy
    runDir*: string             ## where the manifest and stills go; "" = nowhere
    timeoutMs*: int             ## default wait timeout
    settleTimeoutMs*: int
      ## How long the implicit `settled` after an input may go without the
      ## application making progress towards it (default 5 s).
    settleCapMs*: int
      ## How long it may take in all while the backend reports the
      ## application still changing (default 60 s, and never less than
      ## `settleTimeoutMs`).
    stageTimeoutMs*: int
      ## How long one stage call may take (default 120 s), passed to the stage
      ## as `$timeoutMs`; an out-of-process backend that has not answered by
      ## then fails the stage.
    probeReads*: bool           ## read every property twice and compare (§4.4.1, §12)
    scenarioDir*: string        ## base for the stage's relative paths
    runId*: string              ## the run directory's name, recorded in the manifest
    deterministic*: bool
      ## A documentation capture (§9.2): virtual timing, the environment
      ## substitution table, the pinned regions masked, and every capture
      ## taken twice — a region that changed between the takes and is not
      ## pinned fails the run.
    environment*: seq[(string, string)]
      ## Substitutions for the application's environment, passed to the
      ## stage as `$env` (the binding applies them when it starts the
      ## application).
    pinned*: seq[string]        ## locators of the volatile regions a capture masks
    pixelThreshold*: float      ## the SSIM two takes of a pixel capture must reach
    volatileProbeMs*: int       ## the interval between the two takes
    staged*: bool
      ## The backend is a live session whose stage has already run and closed
      ## (a tool driving one session step by step): the scenario's own stage
      ## is not run and the stage channel is not closed again.

  StepResult* = object
    index*: int                 ## 1-based, in execution order
    path*: string               ## where it is in the file: "3", "2.1", "4>2" (inside a flow)
    kind*: string
    beat*: string
    description*: string
    status*: StepStatus
    message*: string
    startMs*, endMs*: float
    virtualStartMs*, virtualEndMs*: float
    resolved*: JsonNode
    observed*: JsonNode
    variant*: string
    artifacts*: seq[string]
    name*: string               ## a capture step's capture name
    client*: string             ## the client the step was addressed to; "" with one client
    inputs*: JsonNode
      ## An input step: what it sent, for an input overlay (`inputs.nim`);
      ## nil for other steps
    inputsSentMs*: float        ## when on the run's clock the input was sent
    extras*: JsonNode           ## step-level extension properties preserved verbatim

  Unsupported* = object
    path*: string
    capability*: string

  RunResult* = object
    outcome*: RunOutcome
    message*: string
    scenario*: string
    backend*: string
    mode*: TimingMode
    seed*: int64
    steps*: seq[StepResult]
    unsupported*: seq[Unsupported]
    diagnostics*: Diagnostics
    runDir*: string
    media*: seq[string]
    durationMs*: float
    timingDependent*: bool      ## a dwell or lead-in preceded an observation (L6)
    extras*: JsonNode           ## scenario-level extension properties preserved verbatim
    beats*: JsonNode            ## beat-level extension properties keyed by beat name

  ExecStep = object
    step: Step
    path: string
    beat: string
    variant: string
    callouts: seq[Callout]   ## the callouts that start with this step (its own, or its
                             ## beat's or flow call's when it is the first inside)
    client: string           ## `as:` — its own, or its beat's or flow call's

  StepFailure = object of CatchableError

  Run = object
    sc: Scenario
    pack: Pack
    b: Backend
    hello: Hello
    opts: RunOptions
    t0: MonoTime
    platform: Platform
    pointer: tuple[x, y: float, known: bool]
    seedCounter: int64
    res: RunResult
    capSet: HashSet[string]
    startedAt: string
    recordingStartMs: float
    captureFiles: seq[string]   ## what the capture steps wrote: kept whatever the policy

proc ms(r: Run): float = float((getMonoTime() - r.t0).inNanoseconds) / 1e6

proc fail(msg: string) {.noreturn.} = raise newException(StepFailure, msg)

proc sleepMs(x: float) =
  if x > 0: sleep(int(x + 0.5))

# --- static resolution and capabilities ------------------------------------------------

proc locatorJson*(loc: Locator): JsonNode =
  var segs = newJArray()
  for s in loc.segments:
    case s.kind
    of segFocused: segs.add %*{"focused": true}
    of segAncestor: segs.add %*{"ancestor": s.role}
    of segRole:
      var keys = newJObject()
      for kv in s.keys: keys[kv.key] = %kv.value
      var o = %*{"role": s.role, "keys": keys}
      if s.ordinal > 0: o["ordinal"] = %s.ordinal
      segs.add o
  %*{"text": $loc, "segments": segs}

proc inputCapability(s: Step): string =
  case s.kind
  of stKey: "input.key"
  of stChord: "input.chord"
  of stType: "input.text"
  of stPress, stRelease: (if s.isButton: "input.pointer.click" else: "input.key")
  of stMove: "input.pointer.move"
  of stHover: "input.hover"
  of stClick: "input.pointer.click"
  of stDrag: "input.pointer.drag"
  of stWheel: "input.wheel"
  else: ""

proc observationNeeds(o: Observation): seq[string] =
  if o.properties.len > 0 or o.asserts.len > 0: result.add "observe.text"
  if o.hasGeometry: result.add "observe.geometry"
  if o.target.at.segments.len > 0 and o.target.at.segments[0].kind == segFocused:
    result.add "observe.focus"
  if o.role != "": result.add "observe.focus"

proc stepNeeds(s: Step): seq[string] =
  let c = s.inputCapability
  if c != "": result.add c
  case s.kind
  of stExpect: result.add observationNeeds(s.observation)
  of stWait:
    if s.untilIsObservation: result.add observationNeeds(s.observation)
  of stWheel:
    if s.wheelUntil: result.add observationNeeds(s.observation)
  of stCapture: result.add "record.still"
  of stExt: result.add "ext." & s.name.split('.')[0]
  of stReload: result.add "client.reload"
  of stDuplicate: result.add ["client.multi", "client.duplicate", "client.isolation.shared"]
  of stOpenClient: result.add ["client.multi", "client.isolation." & $s.isolation]
  of stCloseClient: result.add "client.multi"
  of stAct: result.add "act"
  else: discard

proc affordanceFor(s: Step; which: string): string =
  case s.kind
  of stClick:
    if s.button == btnRight: "context-click" elif s.count >= 2: "double-click" else: "click"
  of stPress, stRelease: (if s.button == btnRight: "context-click" else: "click")
  of stDrag: (if which == "to": "drop-target" else: "drag-source")
  of stWheel: "wheel"
  else: ""

proc bindingNeeds(r: Run; s: Step): seq[string] =
  ## What the backend's binding declares per role (§4.9): an affordance for an
  ## input aimed at a role, a property for an observation of it.
  let b = r.hello.bindings
  if b == nil or b.kind != JObject: return
  proc declares(role, list, item: string): bool =
    if not b.hasKey(role): return true          # undeclared role: no claim either way
    for x in b[role]{list}.getElems:
      if x.getStr == item: return true
    false
  var acc: seq[string]
  proc check(t: Target; aff: string; acc: var seq[string]) =
    let role = staticRole(r.pack, t.at)
    if role != "" and aff != "" and not declares(role, "affordances", aff):
      acc.add "binding." & role & ".affordance." & aff
  if s.kind == stWheel and s.wheelUntil:
    # the observation it stops on reads its target's properties too
    let role = staticRole(r.pack, s.observation.target.at)
    if role != "":
      for p in s.observation.properties.keys:
        if not declares(role, "properties", p):
          acc.add "binding." & role & ".property." & p
  case s.kind
  of stClick, stWheel: check(s.target, affordanceFor(s, ""), acc)
  of stPress, stRelease:
    if s.isButton: check(s.target, affordanceFor(s, ""), acc)
  of stDrag:
    check(s.dragFrom, "drag-source", acc)
    check(s.dragTo, "drop-target", acc)
  of stExpect, stWait:
    if s.kind == stWait and not s.untilIsObservation: return
    let role = staticRole(r.pack, s.observation.target.at)
    if role != "":
      for p in s.observation.properties.keys:
        if not declares(role, "properties", p):
          acc.add "binding." & role & ".property." & p
  else: discard
  acc

proc expand(r: Run; steps: seq[Step]; prefix, beat: string; depth: int;
            into: var seq[ExecStep]; missing: var seq[Unsupported]; client = "") =
  for k, s in steps:
    let path = (if prefix == "": $(k + 1) else: prefix & $(k + 1))
    let first = into.len
    let client = (if s.client != "": s.client else: client)
    case s.kind
    of stBeat:
      r.expand(s.steps, path & ".", s.name, depth, into, missing, client)
      if into.len > first: into[first].callouts = s.callouts & into[first].callouts
    of stFlow:
      if depth > 16: raise newException(ValueError, "flows nested too deeply at step " & path)
      var pd: Diagnostics
      let body = expandFlow(r.pack, s.name, s.args, pd, r.sc.file)
      r.expand(body, path & ">", beat, depth + 1, into, missing, client)
      if into.len > first: into[first].callouts = s.callouts & into[first].callouts
    else:
      var needs = stepNeeds(s)
      var lacking: seq[string]
      for c in needs:
        if c notin r.capSet: lacking.add c
      for c in r.bindingNeeds(s): lacking.add c
      if lacking.len == 0:
        into.add ExecStep(step: s, path: path, beat: beat, callouts: s.callouts, client: client)
        continue
      # an alternative may stand in, but only when it is itself admissible
      var used = false
      for gap in lacking:
        if s.alternatives.hasKey(gap):
          var alt: seq[ExecStep]
          var altMissing: seq[Unsupported]
          r.expand(s.alternatives[gap], path & "~", beat, depth, alt, altMissing, client)
          if altMissing.len == 0 and lacking.len == 1:
            for a in alt.mitems: a.variant = gap
            if alt.len > 0: alt[0].callouts = s.callouts & alt[0].callouts
            into.add alt
            used = true
          break
      if not used:
        for c in lacking: missing.add Unsupported(path: path, capability: c)

# --- talking to the backend -----------------------------------------------------------

proc locateOne(r: var Run; loc: Locator): LocateResult =
  result = r.b.locate(locatorJson(loc))
  case result.outcome
  of loOne: discard
  of loNone:
    fail("'" & $loc & "' resolves to nothing" &
      (if result.candidates.len > 0: "; present: " & result.candidates.join(", ") else: ""))
  of loAmbiguous:
    fail("'" & $loc & "' is ambiguous: " & result.candidates.join(", "))

proc readProps(r: var Run; instance: string; props: seq[string]): JsonNode =
  result = r.b.read(instance, props)
  if r.opts.probeReads:
    let again = r.b.read(instance, props)
    if again != result:
      fail("reading " & props.join(", ") & " changed what was read (" & $result & " then " &
        $again & "): a read has a side effect")
  for p in props:
    if not result.hasKey(p): fail("the backend did not read '" & p & "'")

const MaxChildren = 10_000
  ## How many children of one role a predicate may range over.

type BatchedChildren = TableRef[string, seq[JsonNode]]
  ## The roles whose children came in one `children` call: all of them, for
  ## the observation to record (it records what came back).

proc batchedRole(r: var Run; instance, role: string; props: seq[string]): seq[JsonNode] =
  ## A role's children from the backend's one `children` call.
  let cr = r.b.children(instance, role, props, MaxChildren + 1)
  if cr.truncated or cr.children.len > MaxChildren:
    fail("more than " & $MaxChildren & " children of role " & role)
  for k in cr.children:
    for p in props:
      if not k.values.hasKey(p): fail("the backend did not read '" & p & "' of a " & role)
    result.add (if props.len == 0: newJObject() else: k.values)
  if r.opts.probeReads:
    var again: seq[JsonNode]
    for k in r.b.children(instance, role, props, MaxChildren + 1).children:
      again.add (if props.len == 0: newJObject() else: k.values)
    if result != again:
      fail("reading the " & role & " children changed what was read: a read has a side effect")

proc childSource(r: var Run; instance: string; need: Table[string, seq[string]];
                 batched: BatchedChildren = nil): ChildSource =
  ## The instance's children, as the predicate asks for them (eval.nim's
  ## ChildSource). A backend that declares `observe.children` answers a role's
  ## children in one call, the first time the predicate asks for one of them;
  ## the predicate then decides over that list. On any other backend each
  ## child is located and read one at a time, and a predicate that a child
  ## decides locates and reads that child, not all of them.
  let rp = addr r
  if r.b.children != nil and "observe.children" in r.capSet:
    let got = (if batched == nil: newTable[string, seq[JsonNode]]() else: batched)
    return ChildSource(fetch: proc (role: string; k: int): Option[JsonNode] =
      if not got.hasKey(role):
        got[role] = rp[].batchedRole(instance, role, need.getOrDefault(role))
      if k < got[role].len: some(got[role][k]) else: none(JsonNode))
  ChildSource(fetch: proc (role: string; k: int): Option[JsonNode] =
    if k >= MaxChildren: fail("more than " & $MaxChildren & " children of role " & role)
    let seg = %*{"role": role, "keys": {}, "ordinal": k + 1}
    let lr = rp[].b.locate(%*{"text": "child", "parent": instance, "segments": [seg]})
    if lr.outcome != loOne: return none(JsonNode)
    let props = need.getOrDefault(role)
    some(if props.len == 0: newJObject() else: rp[].readProps(lr.instance, props)))

# --- observations ----------------------------------------------------------------------

proc tolerance(r: Run): float = (if r.hello.units == "cell": 0.0 else: 2.0)

proc oneReadingPlan(r: var Run; o: Observation; loc: JsonNode):
    tuple[ok: bool; role: string; props: seq[string]] =
  ## Whether the observation can be decided from ONE reading of the surface:
  ## a backend that declares `observe.children.by-locator`, an observation
  ## that is one named assertion over the children of a single role and needs
  ## nothing of the target itself. Then `children` with the target's locator
  ## resolves the target and reads those children together, instead of a
  ## `locate` and a `children` call (two readings), or a locate and a read
  ## per child.
  if r.b.childrenAt == nil or "observe.children.by-locator" notin r.capSet: return
  if o.absent == 1 or o.present == 0 or o.properties.len > 0 or o.hasGeometry or
     o.asserts.len != 1: return
  let segs = loc{"segments"}
  if segs == nil or segs.kind != JArray or segs.len == 0: return
  let role = segs[^1]{"role"}.getStr
  let inv = o.asserts[0]
  if role == "" or not r.pack.roles.hasKey(role) or
     not r.pack.roles[role].assertions.hasKey(inv.name): return
  let decl = r.pack.roles[role].assertions[inv.name]
  var selfNeed: seq[string]
  var childNeed: Table[string, seq[string]]
  var params: Table[string, string]
  for k, prm in decl.sig.params: params[prm] = inv.args[k].text
  propertiesUsed(decl.pred, selfNeed, childNeed, params)
  if selfNeed.len > 0 or childNeed.len != 1: return
  for childRole, props in childNeed: result = (true, childRole, props)

proc checkObservationOnce(r: var Run; o: Observation; observed: var JsonNode): string =
  ## "" when the observation holds, otherwise why not.
  observed = newJObject()
  let loc = locatorJson(o.target.at)
  let plan = r.oneReadingPlan(o, loc)
  var pre: ChildrenAtRead
  if plan.ok:
    pre = r.b.childrenAt(loc, plan.role, plan.props, MaxChildren + 1)
    if pre.parent.outcome == loOne:
      if pre.read.truncated or pre.read.children.len > MaxChildren:
        fail("more than " & $MaxChildren & " children of role " & plan.role)
      for k in pre.read.children:
        for p in plan.props:
          if not k.values.hasKey(p): fail("the backend did not read '" & p & "' of a " & plan.role)
      if r.opts.probeReads:
        let again = r.b.childrenAt(loc, plan.role, plan.props, MaxChildren + 1)
        var a, b: seq[JsonNode]
        for k in pre.read.children: a.add k.values
        for k in again.read.children: b.add k.values
        if a != b:
          fail("reading the " & plan.role & " children changed what was read: a read has a side effect")
  let lr = (if plan.ok: pre.parent else: r.b.locate(loc))
  observed["outcome"] = %($lr.outcome)
  if o.absent == 1:
    return (if lr.outcome == loNone: "" else: "'" & $o.target.at & "' is present (expected absent)")
  if o.present == 0:
    return (if lr.outcome == loNone: "" else: "'" & $o.target.at & "' is present (expected absent)")
  if lr.outcome == loNone:
    return "'" & $o.target.at & "' resolves to nothing" &
      (if lr.candidates.len > 0: "; present: " & lr.candidates.join(", ") else: "")
  if lr.outcome == loAmbiguous:
    return "'" & $o.target.at & "' is ambiguous: " & lr.candidates.join(", ")
  observed["role"] = %lr.role
  if o.role != "" and lr.role != o.role:
    return "'" & $o.target.at & "' is a " & lr.role & ", expected a " & o.role
  var props: seq[string]
  for p in o.properties.keys: props.add p
  if o.hasGeometry and "geometry" notin props: props.add "geometry"
  if props.len > 0:
    let vals = r.readProps(lr.instance, props)
    observed["values"] = vals
    for p, m in o.properties:
      if not evalMatcher(m, vals[p]):
        return "'" & $o.target.at & "' " & p & " is " & $vals[p] & ", expected " & describe(m)
    if o.hasGeometry:
      let g = geometryOf(vals["geometry"])
      if o.geometry.visible >= 0 and g.visible != (o.geometry.visible == 1):
        return "'" & $o.target.at & "' is " & (if g.visible: "visible" else: "not visible") &
          ", expected " & (if o.geometry.visible == 1: "visible" else: "not visible")
      for rel in o.geometry.relations:
        let other = r.locateOne(rel.other)
        let og = geometryOf(r.readProps(other.instance, @["geometry"])["geometry"])
        if not evalRelation(rel.rel, g, og, r.tolerance):
          observed["other"] = %*{"locator": $rel.other, "geometry": {"x": og.x, "y": og.y,
                                 "w": og.w, "h": og.h}}
          return "'" & $o.target.at & "' is not " & $rel.rel & " '" & $rel.other & "' (" &
            $g.x & "," & $g.y & " " & $g.w & "x" & $g.h & " vs " & $og.x & "," & $og.y & " " &
            $og.w & "x" & $og.h & ")"
  for inv in o.asserts:
    let role = lr.role
    if not r.pack.roles.hasKey(role) or not r.pack.roles[role].assertions.hasKey(inv.name):
      return "'" & inv.name & "' is not an assertion of " & role
    let decl = r.pack.roles[role].assertions[inv.name]
    var selfNeed: seq[string]
    var childNeed: Table[string, seq[string]]
    var params: Table[string, string]
    for k, prm in decl.sig.params: params[prm] = inv.args[k].text
    propertiesUsed(decl.pred, selfNeed, childNeed, params)
    let selfVals = (if selfNeed.len > 0: r.readProps(lr.instance, selfNeed) else: newJObject())
    let batched = newTable[string, seq[JsonNode]]()
    let kids =
      if plan.ok:
        # the children came with the target, from the same reading
        var vals: seq[JsonNode]
        for k in pre.read.children: vals.add (if plan.props.len == 0: newJObject() else: k.values)
        batched[plan.role] = vals
        var cv: ChildValues
        cv[plan.role] = vals
        sourceOf(cv)
      else: r.childSource(lr.instance, childNeed, batched)
    let holds = evalAssertion(decl, inv.args, selfVals, kids)
    # the children the assertion read to decide, not every child; or, when
    # they came in one call, every child that came back
    var kidsJson = newJObject()
    for role2, vals in kids.fetched: kidsJson[role2] = %vals
    for role2, vals in batched: kidsJson[role2] = %vals
    observed["assert:" & $inv] = %*{"self": selfVals, "children": kidsJson}
    if not holds:
      return "'" & $o.target.at & "' does not satisfy " & $inv & " (" & decl.text & ")"
  ""

const RelocateAttempts = 5
  ## How often an observation locates its target again when the instance it
  ## located is gone before it was read.

proc checkObservation(r: var Run; o: Observation; observed: var JsonNode): string =
  ## The observation, located afresh when the window redrew between the
  ## locate and the read: a backend reads a fresh surface for every read, and
  ## an element that re-laid itself out in between leaves the instance it handed
  ## out gone (`not-found`). That is the window changing, not the scenario
  ## failing; the target is located again, a few times, before it counts.
  for attempt in 1 .. RelocateAttempts:
    try:
      return r.checkObservationOnce(o, observed)
    except BackendError as e:
      if e.kind != beNotFound or attempt == RelocateAttempts: raise
      sleep(25)

# --- input ------------------------------------------------------------------------------

proc nextSeed(r: var Run): int64 =
  inc r.seedCounter
  r.opts.seed * 1_000_003 + r.seedCounter

proc presetOf(p: Pace): PacingPreset =
  if p.preset != "": parsePreset(p.preset) else: ppQuick

proc keyDelays(r: var Run; s: Step; n: int): seq[float] =
  if r.opts.mode != tmRealistic and r.opts.mode != tmVirtual: return
  var kp = keystrokePacingFor(presetOf(s.pace))
  if s.pace.kind == paceParams:
    if s.pace.params.hasKey("key-mean"): kp.meanMs = s.pace.params["key-mean"].getFloat
    if s.pace.params.hasKey("key-sigma"): kp.sigma = s.pace.params["key-sigma"].getFloat
    if s.pace.params.hasKey("key-min"): kp.minMs = s.pace.params["key-min"].getFloat
    if s.pace.params.hasKey("key-max"): kp.maxMs = s.pace.params["key-max"].getFloat
  let seed = (if s.pace.params.hasKey("seed"): s.pace.params["seed"].getBiggestInt
              else: r.nextSeed)
  var rng = newPacingRng(seed)
  for _ in 0 ..< n: result.add logNormalDelayMs(rng, kp)

proc centerOf(r: var Run; instance: string): tuple[x, y, w, h: float, ok: bool] =
  if "observe.geometry" notin r.capSet: return (0.0, 0.0, 0.0, 0.0, false)
  try:
    let g = geometryOf(r.b.read(instance, @["geometry"])["geometry"])
    (g.x + g.w / 2, g.y + g.h / 2, g.w, g.h, true)
  except CatchableError:
    (0.0, 0.0, 0.0, 0.0, false)

const
  CellPx = 9.0   ## a terminal cell's width, in the pixels a hand's motion is planned in
  RowPx = 18.0   ## and its height (a cell is about twice as tall as it is wide)

proc pointerPath(r: var Run; s: Step; instance: string; commit = false;
                 via: seq[string] = @[]): JsonNode =
  ## In realistic and virtual runs: the paced pointer path to the target, in the
  ## backend's own units, with the time each point is reached: a hand's
  ## (`humanPointerPath`: Fitts'-law duration, minimum-jerk speed, overshoot
  ## and correction, tremor), passing over the `via` instances in order (a
  ## drag's waypoints) and ending with a rest on the target when `commit` (a
  ## click, a press, a release follows). On a cell backend the motion is
  ## planned in the pixels of a typical terminal cell (`CellPx` × `RowPx`),
  ## so a terminal's pointer moves at a hand's speed and with its easing, not
  ## cell by cell at one speed. A fast run plans no path: the backend puts the
  ## pointer on the target at once. Nor does a run plan one before it knows
  ## where the pointer is (its first pointer action): a path from nowhere
  ## would be a slide from the target's centre, so the backend puts the
  ## pointer there, and every later move is a path.
  if r.opts.mode == tmFast: return nil
  let c = r.centerOf(instance)
  if not c.ok: return nil
  let known = r.pointer.known
  let src = point(r.pointer.x, r.pointer.y)
  let dst = point(c.x, c.y)
  r.pointer = (c.x, c.y, true)
  if not known: return nil
  let preset = presetOf(s.pace)
  # the plane the motion is planned in, and back
  let (kx, ky) = (if r.hello.units == "cell": (CellPx, RowPx) else: (1.0, 1.0))
  proc toPlane(p: Point): Point = point(p.x * kx, p.y * ky)
  # the legs: over each waypoint in turn, then onto the target
  var stops: seq[tuple[p: Point, w, h: float]]
  for v in via:
    let cv = r.centerOf(v)
    if cv.ok: stops.add (toPlane(point(cv.x, cv.y)), cv.w * kx, cv.h * ky)
  stops.add (toPlane(dst), c.w * kx, c.h * ky)
  result = newJArray()
  result.add %*[src.x, src.y, 0.0]
  var a = toPlane(src)
  var t0 = 0.0
  for k, stop in stops:
    let last = k == stops.high
    var m = pointerMotionFor(preset, commit and last)
    if s.pace.params.hasKey("overshoot"): m.overshoot = s.pace.params["overshoot"].getFloat
    if s.pace.params.hasKey("curvature"): m.curvature = s.pace.params["curvature"].getFloat
    if commit and last and s.pace.params.hasKey("commit-pause"):
      m.dwellMs = s.pace.params["commit-pause"].getFloat
    if not last: m.overshoot = 0.0     # a waypoint is passed over, not aimed at
    # the target's width along the approach: its extent in the direction of travel
    let d = sqrt((stop.p.x - a.x) ^ 2 + (stop.p.y - a.y) ^ 2)
    let width = (if d <= 1e-9: min(stop.w, stop.h)
                 else: abs(stop.p.x - a.x) / d * stop.w + abs(stop.p.y - a.y) / d * stop.h)
    let leg = humanPointerPath(a, stop.p, width, r.nextSeed, m)
    for q in leg[1 .. ^1]: result.add %*[q.x / kx, q.y / ky, t0 + q.ms]
    t0 += leg[^1].ms
    a = stop.p
  # the end exactly on the target (and its rest), whatever the plane's rounding
  var k = result.len - 1
  while k > 0 and abs(result[k][0].getFloat - dst.x) < 1e-6 and
      abs(result[k][1].getFloat - dst.y) < 1e-6:
    result.elems[k] = %*[dst.x, dst.y, result[k][2].getFloat]
    dec k

proc pathDuration(path: JsonNode): float =
  if path == nil or path.len == 0: 0.0 else: path[^1][2].getFloat

proc resolveChordList(r: var Run; s: Step): seq[Chord] =
  var cs = s.chords
  if s.bound != "":
    let bound = r.b.resolveChord(s.bound)
    if bound.isNone: fail("nothing is bound to '" & s.bound & "' (the step never falls back to invoking it)")
    try: cs = parseChordSequence(bound.get)
    except GrammarError as e: fail("the binding resolver returned '" & bound.get & "': " & e.msg)
  for c in cs.mitems: c = resolveMod(c, r.platform)
  cs

proc sendInputOnce(r: var Run; s: Step; sr: var StepResult): float =
  ## Sends one input action; returns the pacing time it carries (virtual timing).
  var action = emitStep(s)
  for k in ["id", "lead-in", "dwell", "chapter", "narration", "caption", "callout",
            "alternatives", "settle", "as"]:
    if action.hasKey(k): action.delete(k)
  if s.extras != nil and s.extras.kind == JObject:
    for k, _ in s.extras:
      if action.hasKey(k): action.delete(k)
  var targets = newJObject()
  var resolved = newJObject()
  var timing = newJObject()
  var chords: seq[Chord]
  var keyDelays: seq[float]
  var approach, path: JsonNode
  var mods: set[Modifier]
  proc resolveTarget(r: var Run; t: Target; name: string): string =
    let lr = r.locateOne(t.at)
    targets[name] = %lr.instance
    resolved[name] = %*{"locator": $t.at, "role": lr.role}
    lr.instance
  case s.kind
  of stKey, stPress, stRelease:
    if s.kind in {stPress, stRelease} and s.isButton:
      discard r.resolveTarget(s.target, "target")
  of stChord:
    chords = r.resolveChordList(s)
    let text = $chords
    action["chord"] = %text
    resolved["chord"] = %text
  of stType:
    let d = r.keyDelays(s, s.text.len)
    keyDelays = d
    if d.len > 0: timing["keyDelaysMs"] = %d
  of stMove, stHover, stClick, stWheel:
    let id = r.resolveTarget(s.target, "target")
    let p = r.pointerPath(s, id, commit = s.kind == stClick)
    path = p
    if p != nil: timing["path"] = p
    if s.kind == stClick and s.modifiers != {}:
      let resolvedMods = resolveMod(Chord(modifiers: s.modifiers, key: "a"), r.platform).modifiers
      mods = resolvedMods
      var modNames = newJArray()
      for m in Modifier:
        if m in resolvedMods: modNames.add %($m)
      action["click"]["modifiers"] = modNames
  of stDrag:
    let fromId = r.resolveTarget(s.dragFrom, "from")
    var via = newJArray()
    for k, t in s.via:
      let lr = r.locateOne(t.at)
      via.add %lr.instance
    targets["via"] = via
    let toId = r.resolveTarget(s.dragTo, "to")
    let p1 = r.pointerPath(s, fromId, commit = true)
    var viaIds: seq[string]
    for v in via: viaIds.add v.getStr
    let p2 = r.pointerPath(s, toId, commit = true, via = viaIds)
    approach = p1
    path = p2
    if s.modifiers != {}:
      let resolvedMods = resolveMod(Chord(modifiers: s.modifiers, key: "a"), r.platform).modifiers
      mods = resolvedMods
      var modNames = newJArray()
      for m in Modifier:
        if m in resolvedMods: modNames.add %($m)
      action["drag"]["modifiers"] = modNames
    if p1 != nil: timing["approach"] = p1
    if p2 != nil: timing["path"] = p2
    discard toId
  else: discard
  action["targets"] = targets
  if timing.len > 0 and r.opts.mode == tmRealistic: action["timing"] = timing
  # added to, not replaced: the callouts noted when the step started stay
  for k, v in resolved: sr.resolved[k] = v
  sr.inputsSentMs = r.ms
  r.b.send(action)
  # what was sent, for an input overlay: in the scenario's terms, placed where
  # the backend says it landed
  let delivered = (if r.b.delivered == nil: nil else: r.b.delivered())
  sr.inputs = stepInputs(s, chords, keyDelays, approach, path, mods, delivered)
  # the next path starts where the pointer really is: where the backend says
  # this step's last pointer action landed (an anchor inside the target)
  if delivered != nil and delivered.kind == JObject:
    let ps = delivered{"pointer"}.getElems
    if ps.len > 0 and ps[^1]{"x"} != nil and ps[^1]{"y"} != nil:
      r.pointer = (ps[^1]["x"].getFloat, ps[^1]["y"].getFloat, true)
  var pacing = 0.0
  if timing.hasKey("keyDelaysMs"):
    for d in timing["keyDelaysMs"]: pacing += d.getFloat
  pacing += pathDuration(timing{"path"}) + pathDuration(timing{"approach"})
  if s.kind == stHover and s.hoverFor > 0: pacing += float(s.hoverFor)
  pacing

proc sendInput(r: var Run; s: Step; sr: var StepResult): float =
  ## One input action, its targets located afresh when the window redrew
  ## between the locate and the send: the backend finds the instance it handed
  ## out gone (`not-found`) before it delivers anything to it, as an
  ## observation's read does (`checkObservation`).
  for attempt in 1 .. RelocateAttempts:
    try:
      return r.sendInputOnce(s, sr)
    except BackendError as e:
      if e.kind != beNotFound or attempt == RelocateAttempts: raise
      sleep(25)

proc settle(r: var Run; s: Step) =
  ## `settled` after an input. A backend that reports progress is asked again
  ## while the application is still changing when a wait ends — a heavy redraw
  ## on a loaded machine is not a hang — up to the cap; one that ends a wait
  ## without progress, or a backend that does not report it, fails the step
  ## after `settleTimeoutMs`, as before.
  if not s.settle: return
  if r.b.awaitProgress == nil:
    if not r.b.await("settled", "", r.opts.settleTimeoutMs):
      fail("the application did not settle within " & $r.opts.settleTimeoutMs & " ms after the input")
    return
  let started = r.ms
  while true:
    let left = float(r.opts.settleCapMs) - (r.ms - started)
    let o = r.b.awaitProgress("settled", "", max(1, min(r.opts.settleTimeoutMs, int(left))))
    if o.met: return
    if not o.progress:
      fail("the application did not settle within " & $r.opts.settleTimeoutMs & " ms after the input")
    if r.ms - started >= float(r.opts.settleCapMs):
      # what the backend last saw, when it says (still changing, or unchanged
      # but not for long enough), else the generic reading of its progress
      fail("the application did not settle within " & $r.opts.settleCapMs &
           " ms after the input" & (if o.reason.len > 0: " (the settle cap): " & o.reason
                                    else: ": it was still changing (the settle cap)"))

proc overran(r: var Run; timeout: int; waitStart, checkStart: float; found: string) {.noreturn.} =
  ## A wait's timeout holds even while a check is in flight: a check that
  ## returns after the deadline fails the wait, whatever it found, and says so,
  ## with how long the wait and that one check really took. (Testing the
  ## deadline only between checks let a slow surface stretch a 60 s wait to
  ## over two minutes, unseen.) `found` is "" when the check found the
  ## condition holding, else what it saw.
  fail("the wait overran its " & $timeout & " ms timeout: it took " &
       $int(r.ms - waitStart) & " ms, the last check (started before the deadline) " &
       $int(r.ms - checkStart) & " ms, and " &
       (if found == "": "it found the condition holding only after the deadline"
        else: "the condition never held: " & found))

const DefaultMaxNotches* = 50
  ## How many notches a `wheel … until:` turns at most unless it says.

proc wheelUntil(r: var Run; s: Step; sr: var StepResult): float =
  ## `wheel` with `until`: the observation checked first and after every
  ## notch, each notch a one-notch wheel followed by `settled`, until it holds
  ## or the notch limit is reached. With a `timeout`, a wait's deadline holds
  ## too, the overrun rule included. The notches turned are recorded.
  let limit = (if s.maxNotches > 0: s.maxNotches else: DefaultMaxNotches)
  let start = r.ms
  let timed = s.timeout >= 0
  let deadline = start + float(s.timeout)
  var observed: JsonNode
  var notches = 0
  let one = Step()
  one[] = s[]
  one.amount = 1
  while true:
    let checkStart = r.ms
    let last = r.checkObservation(s.observation, observed)
    sr.observed = observed
    sr.observed["notches"] = %notches
    if timed and r.ms > deadline: r.overran(int(s.timeout), start, checkStart, last)
    if last == "": return
    if notches >= limit:
      fail("wheeled '" & $s.target.at & "' " & $s.direction & " " & $notches &
           " notches (the limit) and '" & $s.observation.target.at & "' never held: " & last)
    if timed and r.ms > deadline:
      fail("wheeled '" & $s.target.at & "' " & $s.direction & " " & $notches & " notches in " &
           $s.timeout & " ms and '" & $s.observation.target.at & "' never held: " & last)
    result += r.sendInput(one, sr)
    r.settle(s)
    inc notches

proc waitStep(r: var Run; s: Step; observed: var JsonNode) =
  let timeout = (if s.timeout >= 0: int(s.timeout) else: r.opts.timeoutMs)
  let waitStart = r.ms
  let deadline = waitStart + float(timeout)
  if not s.untilIsObservation:
    let name = s.untilName
    let dot = name.find('.')
    # a role condition with a predicate is evaluated here, by polling
    if dot > 0 and r.pack.roles.hasKey(name[0 ..< dot]):
      let role = name[0 ..< dot]
      let decl = r.pack.roles[role].sync.getOrDefault(name[dot + 1 .. ^1])
      if decl.pred != nil:
        while true:
          let checkStart = r.ms
          var held = false
          let lr = r.b.locate(locatorJson(parseLocator(role)))
          if lr.outcome == loOne:
            var selfNeed: seq[string]
            var childNeed: Table[string, seq[string]]
            propertiesUsed(decl.pred, selfNeed, childNeed)
            try:
              let selfVals = (if selfNeed.len > 0: r.readProps(lr.instance, selfNeed) else: newJObject())
              held = evalSyncPredicate(decl.pred, selfVals, r.childSource(lr.instance, childNeed))
            except BackendError as e:
              # the window redrew between the locate and the read: not yet
              if e.kind != beNotFound: raise
          if r.ms > deadline:
            r.overran(timeout, waitStart, checkStart,
                      (if held: "" else: "'" & name & "' did not hold"))
          if held: return
          sleep(25)
          if r.ms > deadline: fail("'" & name & "' did not hold within " & $timeout & " ms")
    if not r.b.await(name, "", timeout):
      fail("'" & name & "' did not happen within " & $timeout & " ms (a wait never passes by timing out)")
    return
  var last = ""
  while true:
    let checkStart = r.ms
    last = r.checkObservation(s.observation, observed)
    if r.ms > deadline: r.overran(timeout, waitStart, checkStart, last)
    if last == "": return
    sleep(25)
    if r.ms > deadline:
      fail("waited " & $timeout & " ms; the condition never held: " & last)

# --- the run ----------------------------------------------------------------------------

proc describeStep(s: Step): string =
  let j = emitStep(s)
  for k in ["id", "lead-in", "dwell", "chapter", "narration", "caption", "callout",
            "alternatives", "settle", "steps", "as"]:
    if j.hasKey(k): j.delete(k)
  if s.extras != nil and s.extras.kind == JObject:
    for k, _ in s.extras:
      if j.hasKey(k): j.delete(k)
  $j

proc collectBeatExtras(steps: seq[Step]; into: JsonNode) =
  for s in steps:
    if s.kind == stBeat:
      if s.extras != nil and s.extras.kind == JObject and s.extras.len > 0:
        into[s.name] = %*{"extras": s.extras.copy()}
      collectBeatExtras(s.steps, into)
    for _, alt in s.alternatives:
      collectBeatExtras(alt, into)

proc writeJson(path: string; j: JsonNode) =
  createDir(path.parentDir)
  writeFile(path, j.pretty & "\n")

proc stepJson*(sr: StepResult): JsonNode =
  result = %*{"index": sr.index, "path": sr.path, "kind": sr.kind, "status": $sr.status,
              "description": sr.description, "startMs": sr.startMs, "endMs": sr.endMs,
              "virtualStartMs": sr.virtualStartMs, "virtualEndMs": sr.virtualEndMs}
  if sr.beat != "": result["beat"] = %sr.beat
  if sr.message != "": result["message"] = %sr.message
  if sr.resolved != nil and sr.resolved.len > 0: result["resolved"] = sr.resolved
  if sr.observed != nil and sr.observed.len > 0: result["observed"] = sr.observed
  if sr.variant != "": result["variant"] = %sr.variant
  if sr.artifacts.len > 0: result["artifacts"] = %sr.artifacts
  if sr.name != "": result["name"] = %sr.name
  if sr.client != "": result["client"] = %sr.client
  if sr.inputs != nil and sr.inputs.len > 0:
    result["inputs"] = sr.inputs
    result["inputsSentMs"] = %sr.inputsSentMs
  if sr.extras != nil and sr.extras.kind == JObject and sr.extras.len > 0:
    result["extras"] = sr.extras

proc manifestJson*(res: RunResult; r: Run): JsonNode =
  var steps = newJArray()
  for s in res.steps: steps.add stepJson(s)
  var uns = newJArray()
  for u in res.unsupported: uns.add %*{"step": u.path, "capability": u.capability}
  var diags = newJArray()
  for d in res.diagnostics: diags.add %($d)
  var env = newJObject()
  for (k, v) in r.opts.environment: env[k] = %v
  var scen = %*{"name": res.scenario, "file": r.sc.file}
  if res.extras != nil and res.extras.kind == JObject and res.extras.len > 0:
    scen["extras"] = res.extras
  result = %*{"format": "demo-video-script.run.v1", "runner": RunnerVersion,
     "scenario": scen, "pack": r.pack.name,
     "backend": r.hello.toJson, "mode": $res.mode, "seed": res.seed,
     "runId": r.opts.runId, "startedAt": r.startedAt,
     "deterministic": r.opts.deterministic, "environment": env, "pinned": r.opts.pinned,
     "recordingStartMs": r.recordingStartMs,
     "outcome": $res.outcome, "message": res.message, "durationMs": res.durationMs,
     "timingDependent": res.timingDependent,
     "steps": steps, "unsupported": uns, "diagnostics": diags, "media": res.media}
  if res.beats != nil and res.beats.kind == JObject and res.beats.len > 0:
    result["beats"] = res.beats

proc keepOnlyCaptures(r: var Run) =
  ## A passing run under `on-failure` keeps no recording, but a capture is
  ## the scenario's own output (§9.2), not part of the recording: the run
  ## directory keeps the capture steps' files and nothing else, and the
  ## manifest names only those.
  var keep: HashSet[string]
  for f in r.captureFiles: keep.incl f.absolutePath.normalizedPath
  for f in walkDirRec(r.opts.runDir):
    if f.absolutePath.normalizedPath notin keep: removeFile(f)
  var dirs: seq[string]
  for d in walkDirRec(r.opts.runDir, yieldFilter = {pcDir}): dirs.add d
  for i in countdown(dirs.high, 0):
    var empty = true
    for _ in walkDir(dirs[i]):
      empty = false
      break
    if empty: removeDir(dirs[i])
  for s in r.res.steps.mitems:
    s.artifacts = s.artifacts.filterIt(it.absolutePath.normalizedPath in keep)
  r.res.media = @[]

# --- documentation captures (§9.2) --------------------------------------------------------

proc pinnedInstances(r: var Run): JsonNode =
  ## The instances of the declared volatile regions that are on screen now.
  result = newJArray()
  for text in r.opts.pinned:
    let res = r.b.locate(locatorJson(parseLocator(text)))
    case res.outcome
    of loOne: result.add %res.instance
    of loNone: discard
    of loAmbiguous: fail("the pinned region '" & text & "' is ambiguous: " &
                         res.candidates.join(", "))

proc ssim(a, b: string): float =
  ## The structural similarity of two images, by ffmpeg's `ssim` filter.
  let ff = getEnv("FFMPEG_BIN", "ffmpeg")
  let (o, code) = execCmdEx(quoteShellCommand([ff, "-hide_banner", "-nostats", "-i", a, "-i", b,
                                               "-lavfi", "ssim", "-f", "null", "-"]))
  if code != 0: fail("comparing two takes with ffmpeg failed: " & o.strip)
  let i = o.rfind("All:")
  if i < 0: fail("ffmpeg reported no SSIM: " & o.strip)
  parseFloat(o[i + 4 .. ^1].strip.split(' ')[0])

proc changedRows(a, b: string): seq[int] =
  let la = a.splitLines
  let lb = b.splitLines
  for k in 0 ..< max(la.len, lb.len):
    if (if k < la.len: la[k] else: "") != (if k < lb.len: lb[k] else: ""): result.add k + 1

proc checkStable(r: var Run; args: JsonNode; files: seq[string]) =
  ## A deterministic capture is taken a second time, `volatileProbeMs` later;
  ## anything that changed in between is a volatile region the run did not
  ## declare, and fails the run rather than publishing an unstable capture.
  sleepMs(float(r.opts.volatileProbeMs))
  var again = args.copy
  again["path"] = %(args["path"].getStr & ".take2")
  again["mask"] = r.pinnedInstances()
  let res = r.b.record(recStill, again)
  var second: seq[string]
  for f in res{"files"}.getElems: second.add f.getStr
  defer:
    for f in second: removeFile(f)
  if second.len != files.len: fail("the second take of the capture produced other files")
  for k, f in files:
    let g = second[k]
    if f.endsWith(".png"):
      let v = ssim(f, g)
      if v < r.opts.pixelThreshold:
        fail("an undeclared volatile region: " & f.lastPathPart & " changed between two takes " &
          $r.opts.volatileProbeMs & " ms apart (SSIM " & formatFloat(v, ffDecimal, 4) &
          " below " & $r.opts.pixelThreshold & "); declare it with --pin")
    elif readFile(f) != readFile(g):
      let rows = changedRows(readFile(f), readFile(g))
      fail("an undeclared volatile region: " & f.lastPathPart & " changed between two takes " &
        $r.opts.volatileProbeMs & " ms apart" &
        (if rows.len > 0 and rows.len < 20: " (lines " & rows.join(", ") & ")" else: "") &
        "; declare it with --pin")

proc clientNeeds(sc: Scenario): seq[string] =
  if sc.clients.len > 1 or (sc.clients.len == 1 and sc.clients[0].open != StageClient):
    result.add "client.multi"
  for c in sc.clients:
    if c.open != StageClient:
      let cap = "client.isolation." & $c.isolation
      if cap notin result: result.add cap

proc applicability*(sc: Scenario; pack: Pack; hello: Hello): seq[Unsupported] =
  ## Whether `sc` can run on a backend that answered `hello`, without running
  ## it (§4.9): the steps, and the capabilities, that exclude it — empty when
  ## it applies. The same check `runScenario` makes before the stage.
  var r = Run(sc: sc, pack: pack, hello: hello)
  for c in hello.capabilities: r.capSet.incl c
  r.capSet.incl "ext." & hello.backend
  var plan: seq[ExecStep]
  r.expand(sc.steps, "", "", 0, plan, result)
  for c in clientNeeds(sc):
    if c notin r.capSet: result.add Unsupported(path: "clients", capability: c)

proc runScenario*(sc: Scenario; pack: Pack; b: Backend; options: RunOptions): RunResult =
  var r = Run(sc: sc, pack: pack, b: b, opts: options, t0: getMonoTime(),
              startedAt: now().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'"))
  if r.opts.deterministic: r.opts.mode = tmVirtual
  if r.opts.pixelThreshold <= 0: r.opts.pixelThreshold = 0.995
  if r.opts.volatileProbeMs <= 0: r.opts.volatileProbeMs = 1200
  if r.opts.timeoutMs <= 0: r.opts.timeoutMs = 5000
  if r.opts.settleTimeoutMs <= 0: r.opts.settleTimeoutMs = 5000
  if r.opts.settleCapMs <= 0: r.opts.settleCapMs = DefaultSettleCapMs
  r.opts.settleCapMs = max(r.opts.settleCapMs, r.opts.settleTimeoutMs)
  if r.opts.stageTimeoutMs <= 0: r.opts.stageTimeoutMs = DefaultStageTimeoutMs
  let opts = r.opts
  var beatExtras = newJObject()
  collectBeatExtras(sc.steps, beatExtras)
  r.res = RunResult(
    scenario: sc.name, mode: r.opts.mode, seed: opts.seed, runDir: opts.runDir,
    extras: (if sc.extras != nil and sc.extras.kind == JObject and sc.extras.len > 0: sc.extras.copy() else: nil),
    beats: (if beatExtras.len > 0: beatExtras else: nil))
  template finish(oc: RunOutcome; msg: string) =
    r.res.outcome = oc
    r.res.message = msg
    r.res.durationMs = r.ms
    if opts.runDir != "" and (opts.record == rpAlways or
        (opts.record == rpOnFailure and oc in {roFailed, roError})):
      writeJson(opts.runDir / "manifest.json", manifestJson(r.res, r))
    elif opts.runDir != "" and dirExists(opts.runDir) and r.captureFiles.len > 0:
      r.keepOnlyCaptures()
      writeJson(opts.runDir / "manifest.json", manifestJson(r.res, r))
    elif opts.runDir != "" and dirExists(opts.runDir) and opts.record == rpOnFailure:
      removeDir(opts.runDir)
    return r.res
  # lint first: a scenario with lint errors does not run
  let diags = lintScenario(sc, pack)
  r.res.diagnostics = diags
  if diags.hasErrors:
    try: r.hello = b.hello() except CatchableError: discard
    finish(roError, "the scenario has lint errors")
  try:
    r.hello = b.hello()
  except BackendError as e:
    finish(roError, "backend: " & e.msg)
  r.res.backend = r.hello.backend
  r.platform = (case r.hello.platform
    of "macos": platMacos
    of "windows": platWindows
    else: platLinux)
  for c in r.hello.capabilities: r.capSet.incl c
  r.capSet.incl "ext." & r.hello.backend
  # flows expanded; capabilities checked before anything runs (§4.9)
  var plan: seq[ExecStep]
  var missing: seq[Unsupported]
  try:
    r.expand(sc.steps, "", "", 0, plan, missing)
  except ValueError as e:
    finish(roError, e.msg)
  # a documentation capture with declared volatile regions needs a backend
  # that masks them (§9.2); without it the captures would not be stable
  if opts.deterministic and opts.pinned.len > 0 and "record.mask" notin r.capSet:
    missing.add Unsupported(path: "--pin", capability: "record.mask")
  # the declared clients (Proposal-Multiple-Clients.md §2.4): more than one,
  # or one the backend has to open, needs a backend that keeps clients
  for c in clientNeeds(sc):
    if c notin r.capSet: missing.add Unsupported(path: "clients", capability: c)
  if missing.len > 0:
    r.res.unsupported = missing
    var parts: seq[string]
    for u in missing: parts.add "step " & u.path & " needs " & u.capability
    finish(roUnsupported, "not applicable on backend '" & r.hello.backend & "': " & parts.join("; "))
  # the stage, then the stage channel closes (unless a live session's already did)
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
  # the declared clients, opened by the backend after the stage (§2.1); the
  # stage's own client is named, not opened
  var openClients: seq[string]
  var kinds: Table[string, string]   # client -> its kind, for the pack's `opened`
  var current = ""
  proc opened(name: string) =
    # the pack's condition for "this client finished opening", if it has one
    let cond = pack.clientKinds.getOrDefault(kinds.getOrDefault(name))
    if cond != "" and not b.await(cond, "", opts.timeoutMs):
      fail("client '" & name & "' did not finish opening ('" & cond & "' within " &
           $opts.timeoutMs & " ms)")
  try:
    # a scenario without `clients:` has one client, `main` (§2.1); a client
    # action on it (reload, duplicate) needs the backend to know it by name
    if sc.clients.len == 0 and b.client != nil and plan.anyIt(it.step.kind in ClientKinds):
      b.client("adopt", %*{"name": MainClient})
      openClients.add MainClient
      current = MainClient
    for c in sc.clients:
      if b.client != nil:
        if c.open == StageClient:
          b.client("adopt", %*{"name": c.name})
          current = c.name    # the stage's client is the one the backend serves
        else:
          b.client("open", %*{"name": c.name, "open": c.open, "isolation": $c.isolation})
          kinds[c.name] = c.open
      openClients.add c.name
    for c in sc.clients:
      if c.open != StageClient:
        if b.client != nil and current != c.name:
          b.client("select", %*{"name": c.name})
          current = c.name
        opened(c.name)
  except BackendError as e:
    finish(roError, "clients: " & e.msg)
  except StepFailure as e:
    finish(roError, "clients: " & e.msg)
  let multi = openClients.len > 1 or plan.anyIt(it.step.kind in {stOpenClient, stDuplicate})
  proc select(name: string) =
    if name != "" and name != current and b.client != nil:
      b.client("select", %*{"name": name})
      current = name
  let recording = opts.record != rpOff and opts.runDir != ""
  if recording:
    createDir(opts.runDir / "steps")
    try:
      r.recordingStartMs = r.ms
      var start = %*{"dir": opts.runDir, "deterministic": opts.deterministic}
      if opts.deterministic:
        try: start["mask"] = r.pinnedInstances()
        except StepFailure: discard
      discard b.record(recStart, start)
    except BackendError as e:
      finish(roError, "record: " & e.msg)
  var vcursor = 0.0
  var failedAt = -1
  for k, es in plan:
    let s = es.step
    var sr = StepResult(index: k + 1, path: es.path, kind: $s.kind, beat: es.beat,
                        description: describeStep(s), variant: es.variant,
                        resolved: newJObject(), observed: newJObject(),
                        client: (if s.kind in ClientKinds: s.clientName else: es.client),
                        extras: (if s.extras != nil and s.extras.kind == JObject and s.extras.len > 0: s.extras.copy() else: nil))
    if failedAt >= 0:
      sr.status = ssNotRun
      r.res.steps.add sr
      continue
    if s.leadIn > 0:
      if opts.mode == tmRealistic: sleepMs(float(s.leadIn))
      vcursor += float(s.leadIn)
    sr.startMs = r.ms
    sr.virtualStartMs = vcursor
    if recording:
      var mark = %*{"step": k + 1, "path": es.path, "kind": $s.kind, "virtualMs": vcursor}
      if opts.deterministic:
        try: mark["mask"] = r.pinnedInstances()
        except StepFailure: discard
      try: discard b.record(recMark, mark)
      except BackendError: discard
      # where each callout starting here points, for composition: a callout is
      # presentation, so one that does not resolve is recorded, not failed
      if es.callouts.len > 0:
        var cs = newJArray()
        for c in es.callouts:
          var o = %*{"locator": $c.target.at, "text": c.text}
          try:
            let lr = b.locate(locatorJson(c.target.at))
            o["outcome"] = %($lr.outcome)
            if lr.outcome == loOne:
              o["geometry"] = b.read(lr.instance, @["geometry"]){"geometry"}
          except BackendError as e:
            o["outcome"] = %"error"
            o["message"] = %e.msg
          cs.add o
        sr.resolved["callouts"] = cs
    var pacing = 0.0
    try:
      if s.kind notin ClientKinds: select(es.client)
      case s.kind
      of ClientKinds:
        case s.kind
        of stOpenClient:
          b.client("open", %*{"name": s.clientName, "open": s.clientOpen,
                              "isolation": $s.isolation})
          openClients.add s.clientName
          kinds[s.clientName] = s.clientOpen
        of stDuplicate:
          b.client("duplicate", %*{"name": s.clientName, "from": s.clientFrom})
          openClients.add s.clientName
          if kinds.hasKey(s.clientFrom): kinds[s.clientName] = kinds[s.clientFrom]
        of stReload: b.client("reload", %*{"name": s.clientName})
        else:
          b.client("close", %*{"name": s.clientName})
          openClients.keepItIf(it != s.clientName)
        # the backend may have changed which client it serves: address the
        # next call explicitly
        current = ""
        if s.kind != stCloseClient:
          select(s.clientName)
          opened(s.clientName)
          r.settle(s)
      of InputKinds:
        if s.kind == stWheel and s.wheelUntil:
          pacing = r.wheelUntil(s, sr)
        else:
          pacing = r.sendInput(s, sr)
          r.settle(s)
      of stExpect:
        var observed: JsonNode
        let why = r.checkObservation(s.observation, observed)
        sr.observed = observed
        if why != "": fail(why)
        if s.observation.holdMs >= 0:
          # a span assertion (§2.5): read again and again until the span has
          # passed; the first read that fails fails the step
          let until = r.ms + float(s.observation.holdMs)
          var reads = 1
          while r.ms < until:
            sleep(100)
            let again = r.checkObservation(s.observation, observed)
            inc reads
            if again != "":
              sr.observed = observed
              fail("held for " & $int(r.ms - sr.startMs) & " ms of " & $s.observation.holdMs &
                   " (read " & $reads & "), then: " & again)
          sr.observed["reads"] = %reads
      of stWait:
        var observed = newJObject()
        r.waitStep(s, observed)
        sr.observed = observed
      of stCapture:
        sr.name = s.name
        var args = %*{"name": s.name, "path": "steps" / ($(k + 1) & "-" & s.name)}
        if s.hasCaptureOf:
          let lr = r.locateOne(s.captureOf.at)
          args["instance"] = %lr.instance
        if opts.deterministic:
          args["mask"] = r.pinnedInstances()
        if recording or opts.runDir != "":
          createDir(opts.runDir / "steps")
          args["dir"] = %opts.runDir
          let res = b.record(recStill, args)
          for f in res{"files"}.getElems: sr.artifacts.add f.getStr
          r.captureFiles.add sr.artifacts
          if opts.deterministic: r.checkStable(args, sr.artifacts)
      of stExt:
        b.send(%*{"ext": s.name, "with": (if s.args == nil: newJObject() else: s.args.toJson)})
      of stAct:
        # a change outside the application; what the application does in
        # answer is waited for by the steps that follow (no settle)
        if b.act == nil:
          raise newException(StepFailure, "this backend makes no changes outside the application")
        b.act(s.name, (if s.args == nil: newJObject() else: s.args.toJson))
      else: discard
      sr.status = ssPassed
    except StepFailure as e:
      sr.status = ssFailed
      sr.message = e.msg
    except EvalError as e:
      sr.status = ssFailed
      sr.message = e.msg
    except BackendError as e:
      sr.status = ssFailed
      sr.message = "backend (" & $e.kind & "): " & e.msg
      if e.kind in {beCrashed, beProtocol, beInternal}:
        sr.endMs = r.ms
        r.res.steps.add sr
        failedAt = k
        r.res.outcome = roError
        continue
    sr.endMs = r.ms
    if s.dwell > 0 and opts.mode == tmRealistic: sleepMs(float(s.dwell))
    # a deterministic run's timeline is the scenario's alone: what the
    # machine took to run a step is not part of it
    let took = (if opts.deterministic: 0.0 else: sr.endMs - sr.startMs)
    vcursor += took + pacing + max(0.0, float(s.dwell))
    sr.virtualEndMs = vcursor
    if recording:
      let base = "steps" / $(k + 1)
      writeJson(opts.runDir / (base & "-state.json"), %*{"step": stepJson(sr)})
      # a capture step's still is its capture
      if "record.still" in r.capSet and s.kind != stCapture and s.kind != stCloseClient:
        try:
          let suffix = (if multi and sr.client != "": "-" & sr.client else: "")
          let res = b.record(recStill, %*{"dir": opts.runDir, "path": base & "-" & $s.kind & suffix,
                                            "name": $s.kind})
          for f in res{"files"}.getElems: sr.artifacts.add f.getStr
        except BackendError: discard
    if sr.status == ssFailed and failedAt < 0:
      failedAt = k
      if recording or opts.record == rpOnFailure and opts.runDir != "":
        createDir(opts.runDir / "failure")
        writeJson(opts.runDir / "failure" / "observation.json",
          %*{"step": stepJson(sr)})
        writeFile(opts.runDir / "failure" / "backend.log",
          (if b.log == nil: "(an in-process backend: its messages are in the run's output)\n"
           else: b.log()))
        if "record.still" in r.capSet:
          if multi:
            # a leak between clients shows on the one that was not acted on
            # (§2.6): every open client's surface
            for name in openClients:
              try:
                select(name)
                discard b.record(recStill, %*{"dir": opts.runDir,
                                              "path": "failure/surface-" & name, "name": "surface"})
              except BackendError: discard
          else:
            try: discard b.record(recStill, %*{"dir": opts.runDir, "path": "failure/surface",
                                               "name": "surface"})
            except BackendError: discard
    r.res.steps.add sr
  # an observation that only holds because of a dwell or lead-in (§6.3, L6)
  for d in diags:
    if d.rule == "L6": r.res.timingDependent = true
  if recording:
    try:
      let res = b.record(recStop, %*{"dir": opts.runDir})
      for f in res{"files"}.getElems: r.res.media.add f.getStr
    except BackendError: discard
  # A run that ends failed or error is explained by the step that ended it,
  # never by the last step: the steps after `failedAt` were not run and have
  # no message (§6.1).
  if failedAt >= 0:
    let f = r.res.steps[failedAt]
    if r.res.outcome == roError:
      finish(roError, "step " & f.path & " (" & f.kind & ") errored: " & f.message)
    finish(roFailed, "step " & f.path & " (" & f.kind & ") failed: " & f.message)
  finish(roPassed, "")
