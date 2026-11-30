## Human-cadence pacing tests (R6).
##
## The whole module is pure and deterministic — no subprocess, no GUI, no
## macOS Accessibility/TCC permission is involved.  These tests pin:
##
##   * log-normal keystroke delays: reproducible for a fixed seed, positive
##     and clamped within the preset bounds, with a batch mean that converges
##     to the preset's target mean, and distinct pacing across presets;
##   * the cubic Bézier mouse path: exact `src`/`dst` endpoints, correct point
##     count, monotone-ish forward progress with a single overshoot hump past
##     the target, seed-dependent (but endpoint-stable) arcs;
##   * idle / send-window pauses: reproducible and longer than a keystroke.
##
## No mocks are used: the code under test has no external dependencies.

import std/[unittest, math, sequtils, strutils]
import demo_video_script/pacing

# ---------------------------------------------------------------------------
# Keystroke delays
# ---------------------------------------------------------------------------

suite "pacing: keystroke delay determinism + bounds":

  test "same (text, preset, seed) is byte-for-byte reproducible":
    let a = keystrokeDelaysMs("a pacing sample text", ppThoughtful, 1234)
    let b = keystrokeDelaysMs("a pacing sample text", ppThoughtful, 1234)
    check a == b
    check a.len == "a pacing sample text".len

  test "a different seed yields a different delay sequence":
    let a = keystrokeDelaysMs("hello world", ppThoughtful, 1)
    let b = keystrokeDelaysMs("hello world", ppThoughtful, 2)
    check a.len == b.len
    check a != b

  test "every delay is positive and inside the preset clamp":
    for preset in PacingPreset:
      let p = keystrokePacingFor(preset)
      let delays = keystrokeDelaysMs("the quick brown fox jumps", preset, 99)
      for d in delays:
        check d > 0.0
        check d >= p.minMs
        check d <= p.maxMs

  test "batch mean converges to the preset's target mean":
    # 4000 samples: the arithmetic mean of a clamped log-normal parameterised
    # for target mean `meanMs` must land within 12% of it.
    let text = repeat('x', 4000)
    for preset in PacingPreset:
      let p = keystrokePacingFor(preset)
      let delays = keystrokeDelaysMs(text, preset, 4242)
      let mean = sum(delays) / delays.len.float
      check abs(mean - p.meanMs) / p.meanMs < 0.12

  test "presets differ: faster preset totals less than a slower one":
    let text = repeat('y', 2000)
    let texting    = sum(keystrokeDelaysMs(text, ppTexting, 7))
    let quick      = sum(keystrokeDelaysMs(text, ppQuick, 7))
    let thoughtful = sum(keystrokeDelaysMs(text, ppThoughtful, 7))
    let careful    = sum(keystrokeDelaysMs(text, ppCareful, 7))
    check texting < quick
    check quick < thoughtful
    check thoughtful < careful

  test "empty text yields no delays":
    check keystrokeDelaysMs("", ppQuick, 5).len == 0

suite "pacing: preset parsing":

  test "friendly names map to presets, case-insensitively":
    check parsePreset("thoughtful") == ppThoughtful
    check parsePreset("QUICK") == ppQuick
    check parsePreset("Texting") == ppTexting
    check parsePreset("careful") == ppCareful
    check parsePreset("fast") == ppQuick
    check parsePreset("slow") == ppCareful

  test "round-trips through the string form":
    for preset in PacingPreset:
      check parsePreset($preset) == preset

  test "unknown preset raises":
    expect PacingError:
      discard parsePreset("blazing")

# ---------------------------------------------------------------------------
# Bézier mouse path
# ---------------------------------------------------------------------------

suite "pacing: bezier mouse path":

  let src = point(100.0, 200.0)
  let dst = point(900.0, 500.0)

  test "path has the requested point count":
    check bezierMousePath(src, dst, 24, 77).len == 24

  test "path starts exactly at src and ends exactly at dst":
    let path = bezierMousePath(src, dst, 32, 77)
    check path[0] == src
    check path[^1] == dst

  test "too few points is rejected":
    expect PacingError:
      discard bezierMousePath(src, dst, 1, 77)

  test "forward progress is monotone up to a single overshoot hump past dst":
    let path = bezierMousePath(src, dst, 40, 77)
    let dist = sqrt((dst.x - src.x)^2 + (dst.y - src.y)^2)
    var projs: seq[float]
    for p in path:
      projs.add projectOntoAxis(src, dst, p)
    # The projection onto the travel axis rises to a peak, then settles back to
    # exactly `dist` at the end.  Find the peak.
    let peakIdx = projs.maxIndex()
    # Overshoot: the peak lies strictly beyond dst and is NOT the final point.
    check projs[peakIdx] > dist
    check peakIdx < path.high
    # Monotone increasing up to the peak ...
    for i in 1 .. peakIdx:
      check projs[i] >= projs[i-1] - 1e-9
    # ... then monotone decreasing back down to dst.
    for i in peakIdx+1 .. path.high:
      check projs[i] <= projs[i-1] + 1e-9
    # And it truly returns to the target (endpoint anchor).
    check abs(projs[^1] - dist) < 1e-6

  test "the curve bows off the straight line (not colinear)":
    let path = bezierMousePath(src, dst, 20, 77)
    var maxPerp = 0.0
    let dx = dst.x - src.x
    let dy = dst.y - src.y
    let dist = sqrt(dx*dx + dy*dy)
    for p in path:
      # perpendicular distance from the src→dst line
      let perp = abs((p.x - src.x) * (-dy) + (p.y - src.y) * dx) / dist
      maxPerp = max(maxPerp, perp)
    check maxPerp > 1.0   # visibly curved, in pixels

  test "different seeds trace different arcs but share exact endpoints":
    let a = bezierMousePath(src, dst, 24, 1)
    let b = bezierMousePath(src, dst, 24, 2)
    check a[0] == b[0]        # same start
    check a[^1] == b[^1]      # same end
    check a != b              # different interior

  test "same seed reproduces the path exactly":
    check bezierMousePath(src, dst, 24, 555) ==
          bezierMousePath(src, dst, 24, 555)

  test "a zero-length move degenerates to the point, endpoints intact":
    let p0 = point(400.0, 400.0)
    let path = bezierMousePath(p0, p0, 8, 3)
    check path.len == 8
    check path[0] == p0
    check path[^1] == p0
    for p in path:
      check abs(p.x - 400.0) < 1e-9
      check abs(p.y - 400.0) < 1e-9

# ---------------------------------------------------------------------------
# Idle / send-window pacing
# ---------------------------------------------------------------------------

suite "pacing: idle / send-window pauses":

  test "idle pause is reproducible for a fixed seed":
    check idlePauseMs(ppThoughtful, 88) == idlePauseMs(ppThoughtful, 88)

  test "an idle pause is longer than a single keystroke's mean":
    for preset in PacingPreset:
      let keyMean = keystrokePacingFor(preset).meanMs
      # scale defaults to 4×, so even a below-median idle draw comfortably
      # exceeds a typical keystroke; assert it beats the keystroke mean.
      check idlePauseMs(preset, 17) > keyMean

  test "a bigger scale produces a bigger pause (same seed)":
    check idlePauseMs(ppQuick, 21, 6.0) > idlePauseMs(ppQuick, 21, 2.0)

# ---------------------------------------------------------------------------
# Human pointer motion (Fitts' law, minimum jerk, overshoot and correction)
# ---------------------------------------------------------------------------

proc perpOffset(src, dst: Point; p: TimedPoint): float =
  let dx = dst.x - src.x
  let dy = dst.y - src.y
  let d = sqrt(dx*dx + dy*dy)
  abs(((p.x - src.x) * dy - (p.y - src.y) * dx) / d)

suite "pacing: human pointer motion":
  let move = pointerMotionFor(ppQuick, commit = false)
  let click = pointerMotionFor(ppQuick, commit = true)
  let a = point(100, 600)
  let b = point(900, 140)

  test "the minimum-jerk profile rests at both ends and is symmetric":
    check minimumJerk(0.0) == 0.0
    check minimumJerk(1.0) == 1.0
    check abs(minimumJerk(0.5) - 0.5) < 1e-12
    check minimumJerk(0.01) < 0.0001          # starts at rest
    check 1.0 - minimumJerk(0.99) < 0.0001    # arrives at rest

  test "Fitts' law: longer moves and smaller targets take longer, inside the clamp":
    check fittsDurationMs(800, 20, move) > fittsDurationMs(200, 20, move)
    check fittsDurationMs(400, 10, move) > fittsDurationMs(400, 120, move)
    check fittsDurationMs(0, 20, move) == 0.0
    check fittsDurationMs(3, 400, move) == move.minMs
    check fittsDurationMs(1e7, 1, move) == move.maxMs
    check fittsDurationMs(800, 40, pointerMotionFor(ppCareful, false)) >
          fittsDurationMs(800, 40, pointerMotionFor(ppTexting, false))

  test "a path starts at src at 0 ms and ends exactly on dst":
    for seed in 1'i64 .. 40:
      let p = humanPointerPath(a, b, 30, seed, move)
      check p[0].x == a.x and p[0].y == a.y and p[0].ms == 0.0
      check p[^1].x == b.x and p[^1].y == b.y

  test "the duration follows Fitts' law within its ±6 % variation":
    for seed in 1'i64 .. 40:
      let p = humanPointerPath(a, b, 30, seed, move)
      let d = sqrt((b.x - a.x)^2 + (b.y - a.y)^2)
      let mt = fittsDurationMs(d, 30, move)
      check p[^1].ms >= mt * 0.94 - 1e-9
      check p[^1].ms <= mt * 1.06 + 1e-9

  test "times never decrease, and points are about one frame apart":
    let p = humanPointerPath(a, b, 30, 5, move)
    for k in 1 ..< p.len:
      check p[k].ms > p[k-1].ms
      check p[k].ms - p[k-1].ms <= move.sampleMs + 1e-6

  test "same seed reproduces the timed path exactly; another seed differs":
    check humanPointerPath(a, b, 30, 9, click) == humanPointerPath(a, b, 30, 9, click)
    check humanPointerPath(a, b, 30, 9, click) != humanPointerPath(a, b, 30, 10, click)

  test "a long move overshoots the target, then corrects back onto it":
    var overshot = 0
    for seed in 1'i64 .. 40:
      let p = humanPointerPath(a, b, 30, seed, move)
      var peak = 0.0
      for q in p: peak = max(peak, projectOntoAxis(a, b, point(q.x, q.y)))
      let d = sqrt((b.x - a.x)^2 + (b.y - a.y)^2)
      check peak <= d + move.maxOvershoot + 1e-6
      if peak > d + 2.0: inc overshot
    check overshot == 40

  test "a short move to a wide target does not overshoot":
    let s = point(400, 400)
    let t = point(430, 410)
    for seed in 1'i64 .. 20:
      for q in humanPointerPath(s, t, 120, seed, move):
        check projectOntoAxis(s, t, point(q.x, q.y)) <= sqrt(30.0*30.0 + 10.0*10.0) + 1e-6

  test "the pointer eases in and out: slow at the start and the end, fast in the middle":
    let p = humanPointerPath(a, b, 30, 3, pointerMotionFor(ppQuick, false))
    proc speed(k: int): float =
      sqrt((p[k].x - p[k-1].x)^2 + (p[k].y - p[k-1].y)^2) / (p[k].ms - p[k-1].ms)
    var peak = 0.0
    for k in 1 ..< p.len: peak = max(peak, speed(k))
    check speed(1) < peak * 0.25
    check speed(p.len - 1) < peak * 0.25

  test "the path bows and wobbles, but stays near the straight line":
    let d = sqrt((b.x - a.x)^2 + (b.y - a.y)^2)
    var bowed = 0
    for seed in 1'i64 .. 40:
      var dev = 0.0
      for q in humanPointerPath(a, b, 30, seed, move): dev = max(dev, perpOffset(a, b, q))
      check dev <= move.curvature * d / 2 + move.jitter + move.maxOvershoot * 0.35 + 1e-6
      if dev > 1.0: inc bowed
    check bowed >= 30

  test "a click rests on the target before the button acts; a move does not":
    let p = humanPointerPath(a, b, 30, 4, click)
    let m = humanPointerPath(a, b, 30, 4, move)
    check p[^1].x == p[^2].x and p[^1].y == p[^2].y
    check p[^1].ms - p[^2].ms >= click.dwellMs * 0.4
    check p[^1].ms - p[^2].ms <= click.dwellMs * 2.5
    check not (m[^1].x == m[^2].x and m[^1].y == m[^2].y)

  test "a move onto where the pointer already is takes no time beyond the dwell":
    check humanPointerPath(b, b, 30, 1, move).len == 1
    let p = humanPointerPath(b, b, 30, 1, click)
    check p.len == 2 and p[^1].x == b.x and p[^1].ms > 0

  test "a long move to a large target is not made in a flash: Fitts credits at most an aim point":
    # A large region or a full-width row is a large target, but a hand still aims at a
    # point of it (its header, the start of its text): 700 px to a 600 px-wide
    # region takes as long as to a 48 px button, and the fastest 60 Hz step of
    # such a move stays under 40 px.
    let m = pointerMotionFor(ppQuick, commit = false)
    check fittsDurationMs(700, 600, m) == fittsDurationMs(700, 48, m)
    check fittsDurationMs(700, 600, m) > 600
    let p = humanPointerPath(point(0, 0), point(700, 0), 600, 1, m)
    var fastest = 0.0
    for k in 1 ..< p.len: fastest = max(fastest, abs(p[k].x - p[k-1].x))
    check fastest < 40
