## The inputs a step sent, as a timeline for presentation: an input overlay
## draws them over a recording (the keys pressed, the pointer's moves and
## clicks).
##
## The runner knows which keys and pointer actions it sends and when, so the
## timeline is written from the scenario's own terms, not reconstructed from
## the bytes a backend delivered: a key is named as the scenario names it
## ("Ctrl+K", "Shift+PageDown", "F10"), a typed text is its characters. The
## one thing the runner does not know is where a pointer action landed when
## the backend resolves an anchor inside its target; a backend says so in its
## answer to `send` (`delivered`), and its positions win over the runner's
## target centre.
##
## Each event is a JSON object:
##
##   {"kind": "key",     "label": "Ctrl+K", "atMs": 0}
##   {"kind": "key",     "label": "Shift", "action": "press"}      a held modifier
##   {"kind": "text",    "text": "a", "atMs": 84.2}
##   {"kind": "pointer", "action": "move" | "press" | "release" | "click" | "wheel",
##    "x": 12, "y": 4, "atMs": 120, "button": "left", "count": 1,
##    "modifiers": ["Ctrl"], "direction": "down", "amount": 3, "drag": true}
##
## `atMs` is the event's offset from the moment the input was sent, on the
## input's own pacing (key delays, the pointer path); `x` and `y` are in the
## backend's units (`hello.units`: cells or pixels), a cell's column and row.
## A pointer event without `x` and `y` happened where neither the runner nor
## the backend could say.

import std/[json, strutils, unicode]
import ./model, ./grammar

proc keyLabel*(c: Chord): string =
  ## A chord as a person reads it: its modifiers in a fixed order, then its
  ## key, a letter in upper case when a modifier is held ("Ctrl+K").
  for m in Modifier:
    if m in c.modifiers: result.add $m & "+"
  if c.modifiers != {} and c.key.len == 1 and c.key[0] in {'a'..'z'}:
    result.add c.key.toUpperAscii
  else:
    result.add c.key

proc keyEvent*(label: string; atMs = 0.0): JsonNode =
  %*{"kind": "key", "label": label, "atMs": atMs}

proc pointerEvent*(action: string; atMs: float): JsonNode =
  %*{"kind": "pointer", "action": action, "atMs": atMs}

proc at(e: JsonNode; x, y: float): JsonNode =
  e["x"] = %x
  e["y"] = %y
  e

proc arrivalMs*(path: JsonNode): float =
  ## When a paced path ([x, y, ms] points) arrives at its end: the time of the
  ## first of the points at its final position. The points after it are the
  ## rest before the action (the same position, later), so a bend completes
  ## by the arrival, not during the rest.
  if path == nil or path.kind != JArray or path.len == 0 or path[^1].len < 3: return 0.0
  var k = path.len - 1
  while k > 0 and path[k - 1].len >= 3 and path[k - 1][0].getFloat == path[^1][0].getFloat and
      path[k - 1][1].getFloat == path[^1][1].getFloat:
    dec k
  path[k][2].getFloat

proc pathMoves(path: JsonNode; offset: float; drag: bool; into: JsonNode;
               bend: tuple[x, y: float] = (0.0, 0.0);
               bendStart: tuple[x, y: float] = (0.0, 0.0)) =
  ## A paced pointer path ([x, y, ms] points) as moves. `bend` is how far
  ## the action the path leads to landed from the path's end (an anchor the
  ## backend resolved inside the target), and `bendStart` how far the
  ## pointer really was from the path's start (a drag's path starts where
  ## its press landed): each point moves by the two in proportion to the
  ## time it is reached, as the backend bends the path it delivers, so the
  ## moves start where the pointer was and end where the action landed.
  if path == nil or path.kind != JArray: return
  let total = arrivalMs(path)
  for p in path:
    if p.kind != JArray or p.len < 3: continue
    let f = (if total > 0: min(1.0, p[2].getFloat / total) else: 1.0)
    let e = pointerEvent("move", offset + p[2].getFloat).at(
      p[0].getFloat + bendStart.x * (1 - f) + bend.x * f,
      p[1].getFloat + bendStart.y * (1 - f) + bend.y * f)
    if drag: e["drag"] = %true
    into.add e

proc pathEnd(path: JsonNode): tuple[x, y: float, ok: bool] =
  if path == nil or path.kind != JArray or path.len == 0 or path[^1].len < 3:
    return (0.0, 0.0, false)
  (path[^1][0].getFloat, path[^1][1].getFloat, true)

proc pathMs(path: JsonNode): float =
  if path == nil or path.kind != JArray or path.len == 0 or path[^1].len < 3: 0.0
  else: path[^1][2].getFloat

proc deliveredPointer(delivered: JsonNode; action: string; nth: int): JsonNode =
  ## The `nth` pointer action of kind `action` the backend says it delivered
  ## (nil when it says nothing about it).
  if delivered == nil or delivered.kind != JObject: return nil
  var k = 0
  for d in delivered{"pointer"}.getElems:
    if d{"action"}.getStr == action and d{"x"} != nil and d{"y"} != nil:
      if k == nth: return d
      inc k

proc place(e: JsonNode; delivered: JsonNode; action: string; nth: int;
           fallback: tuple[x, y: float, ok: bool]): JsonNode =
  ## The event at where the backend says it landed, else at `fallback`. A
  ## backend's `cursor` (the pointer's shape there) is kept.
  let d = deliveredPointer(delivered, action, nth)
  if d != nil:
    result = e.at(d["x"].getFloat, d["y"].getFloat)
    if d{"cursor"} != nil and d["cursor"].kind == JString: result["cursor"] = d["cursor"]
  elif fallback.ok: result = e.at(fallback.x, fallback.y)
  else: result = e

proc bendTo(path: JsonNode; delivered: JsonNode; action: string; nth: int): tuple[x, y: float] =
  ## How far the backend says the `nth` `action` landed from `path`'s end.
  let e = pathEnd(path)
  let d = deliveredPointer(delivered, action, nth)
  if e.ok and d != nil: (d["x"].getFloat - e.x, d["y"].getFloat - e.y) else: (0.0, 0.0)

proc modifierNames(mods: set[Modifier]): JsonNode =
  result = newJArray()
  for m in Modifier:
    if m in mods: result.add %($m)

proc stepInputs*(s: Step; chords: seq[Chord]; keyDelaysMs: seq[float];
                 approach, path: JsonNode; resolvedMods: set[Modifier];
                 delivered: JsonNode): JsonNode =
  ## The events one input step sent. `chords` are a chord step's chords as
  ## sent (bound operations resolved, `Mod` resolved for the platform);
  ## `keyDelaysMs` a `type` step's pacing; `approach` and `path` the paced
  ## pointer paths the runner planned (nil when it planned none);
  ## `resolvedMods` a pointer action's modifiers with `Mod` resolved;
  ## `delivered` the backend's answer to `send` (nil when it says nothing).
  result = newJArray()
  case s.kind
  of stKey:
    result.add keyEvent(s.key)
  of stChord:
    for c in chords: result.add keyEvent(keyLabel(c))
  of stType:
    var t = 0.0
    var k = 0
    for ch in s.text.runes:
      if k < keyDelaysMs.len: t += keyDelaysMs[k]
      result.add %*{"kind": "text", "text": $ch, "atMs": t}
      inc k
  of stPress, stRelease:
    let action = (if s.kind == stPress: "press" else: "release")
    if s.isButton:
      let e = pointerEvent(action, 0.0)
      e["button"] = %($s.button)
      result.add e.place(delivered, action, 0, (0.0, 0.0, false))
    else:
      let e = keyEvent(s.key)
      e["action"] = %action
      result.add e
  of stMove, stHover:
    pathMoves(path, 0.0, false, result, bendTo(path, delivered, "move", 0))
    let e = pointerEvent("move", pathMs(path))
    result.add e.place(delivered, "move", 0, pathEnd(path))
    if s.kind == stHover and s.hoverFor > 0: e["holdMs"] = %float(s.hoverFor)
  of stClick:
    pathMoves(path, 0.0, false, result, bendTo(path, delivered, "click", 0))
    let e = pointerEvent("click", pathMs(path))
    e["button"] = %($s.button)
    e["count"] = %max(1, s.count)
    if resolvedMods != {}: e["modifiers"] = modifierNames(resolvedMods)
    result.add e.place(delivered, "click", 0, pathEnd(path))
  of stWheel:
    pathMoves(path, 0.0, false, result, bendTo(path, delivered, "wheel", 0))
    let e = pointerEvent("wheel", pathMs(path))
    e["direction"] = %($s.direction)
    e["amount"] = %max(1, s.amount)
    result.add e.place(delivered, "wheel", 0, pathEnd(path))
  of stDrag:
    pathMoves(approach, 0.0, false, result, bendTo(approach, delivered, "press", 0))
    let t0 = pathMs(approach)
    let press = pointerEvent("press", t0)
    press["button"] = %($s.button)
    if resolvedMods != {}: press["modifiers"] = modifierNames(resolvedMods)
    result.add press.place(delivered, "press", 0, pathEnd(approach))
    var fromPress = (0.0, 0.0)
    if path != nil and path.kind == JArray and path.len > 0 and path[0].len >= 2:
      let d = deliveredPointer(delivered, "press", 0)
      if d != nil: fromPress = (d["x"].getFloat - path[0][0].getFloat,
                                d["y"].getFloat - path[0][1].getFloat)
    pathMoves(path, t0, true, result, bendTo(path, delivered, "release", 0), fromPress)
    let release = pointerEvent("release", t0 + pathMs(path))
    release["button"] = %($s.button)
    result.add release.place(delivered, "release", 0, pathEnd(path))
  else: discard
