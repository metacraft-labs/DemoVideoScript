## Human-cadence pacing (deterministic, seeded).
##
## Moved here from GuiAssert (`src/gui_assert/pacing.nim`, MIT, the same
## authors), because a realistic run enacts it and the runner owns timing. The
## presets and their parameters are unchanged; `paceParams` adds the explicit
## parameters a scenario's `pace:` may give.
##
## A screencast that replays a scripted "beat" must not look like a macro: a
## robot types every key at a fixed 50 ms, teleports the pointer, and fires the
## send key the instant the last character lands.  Humans don't.  Their
## inter-key gaps are *log-normally* distributed (mostly quick, with an
## occasional long think), their pointer follows a *curved* path that slightly
## *overshoots* the target and settles back, and they *pause* before committing
## an action (the "send window").
##
## This module models those three behaviours in pure Nim: log-normal
## keystroke delays, Bézier mouse motion with overshoot, and idle/send-window
## pauses.
##
## ### Determinism
##
## Everything here is a *pure* function of its inputs plus an explicit
## `seed: int64`.  A given (input, seed) pair always yields the exact same
## delays and the exact same path, so a replay is byte-for-byte reproducible
## and fully unit-testable *without* any GUI, subprocess, or macOS TCC
## permission.  The RNG is `std/random`'s `Rand`, seeded via `initRand`; no
## global RNG state is touched.
##
## ### What it does *not* do
##
## This module computes *timings and coordinates* only.  It never posts a
## keystroke or moves the pointer: the runner passes its output to a backend
## with each input action of a realistic run.

import std/[random, math, strutils]

type
  PacingPreset* = enum
    ## Named human-cadence styles.  Each maps to a mean inter-key delay and a
    ## log-space spread (see `keystrokePacingFor`).  Ordered fastest → slowest
    ## so tests can assert `ppQuick` produces shorter delays than `ppCareful`.
    ppTexting     ## fast thumb-typing bursts
    ppQuick       ## a confident touch-typist at speed
    ppThoughtful  ## typing while thinking; frequent short pauses
    ppCareful     ## deliberate, checking each character

  KeystrokePacing* = object
    ## Parameters of the log-normal inter-key delay distribution, in
    ## milliseconds.  `meanMs` is the *arithmetic* mean the generated delays
    ## converge to; `sigma` is the standard deviation of the underlying normal
    ## (log space) and controls burstiness.  `minMs`/`maxMs` clamp outliers so
    ## a single sample can never stall a replay or fire faster than a real key.
    meanMs*: float
    sigma*: float
    minMs*: float
    maxMs*: float

  Point* = object
    ## A 2-D screen coordinate as floats (pixels).  Kept float so a Bézier can
    ## be sampled smoothly; callers round to `int` when they post a CGEvent.
    x*: float
    y*: float

  PacingError* = object of CatchableError

func point*(x, y: float): Point = Point(x: x, y: y)

# ---------------------------------------------------------------------------
# Presets
# ---------------------------------------------------------------------------

func keystrokePacingFor*(preset: PacingPreset): KeystrokePacing =
  ## The log-normal parameters for a preset.  These are the single source of
  ## truth for both delay generation and the "mean near the preset" tests.
  case preset
  of ppTexting:
    KeystrokePacing(meanMs: 110.0, sigma: 0.42, minMs: 30.0, maxMs: 700.0)
  of ppQuick:
    KeystrokePacing(meanMs: 150.0, sigma: 0.34, minMs: 40.0, maxMs: 800.0)
  of ppThoughtful:
    KeystrokePacing(meanMs: 220.0, sigma: 0.48, minMs: 55.0, maxMs: 1100.0)
  of ppCareful:
    KeystrokePacing(meanMs: 300.0, sigma: 0.38, minMs: 80.0, maxMs: 1200.0)

func parsePreset*(name: string): PacingPreset =
  ## Map a friendly name ("thoughtful", "quick", "texting", "careful") to a
  ## `PacingPreset`.  Case-insensitive.  Raises `PacingError` for an unknown
  ## name so a mistyped beat script fails loudly rather than pacing wrong.
  case name.strip().toLowerAscii()
  of "texting":            ppTexting
  of "quick", "fast":      ppQuick
  of "thoughtful", "think": ppThoughtful
  of "careful", "slow":    ppCareful
  else:
    raise newException(PacingError, "unknown pacing preset: " & name)

func `$`*(preset: PacingPreset): string =
  case preset
  of ppTexting:    "texting"
  of ppQuick:      "quick"
  of ppThoughtful: "thoughtful"
  of ppCareful:    "careful"

# ---------------------------------------------------------------------------
# Log-normal delay generation
# ---------------------------------------------------------------------------

proc newPacingRng*(seed: int64): Rand =
  ## A fresh, independent RNG seeded deterministically.  Every pacing helper
  ## takes a seed and constructs its own `Rand`, so results never depend on
  ## global RNG state or call ordering elsewhere.
  initRand(seed)

proc logNormalDelayMs*(rng: var Rand, p: KeystrokePacing): float =
  ## One clamped log-normal delay sample (ms).
  ##
  ## For a log-normal whose logarithm is `N(mu, sigma)`, the arithmetic mean is
  ## `exp(mu + sigma^2/2)`.  To hit a target arithmetic mean `p.meanMs` we set
  ## `mu = ln(meanMs) - sigma^2/2`, so a large batch of samples averages to
  ## `meanMs` regardless of `sigma`.  The sample is then clamped to
  ## `[minMs, maxMs]`.
  let mu = ln(p.meanMs) - (p.sigma * p.sigma) / 2.0
  let sample = exp(gauss(rng, mu, p.sigma))
  clamp(sample, p.minMs, p.maxMs)

proc keystrokeDelaysMs*(text: string, preset: PacingPreset,
                        seed: int64): seq[float] =
  ## The inter-key delays (ms) for typing `text` under `preset`.  Returns one
  ## delay per character — the pause *before* pressing that character — so a
  ## caller can `sleep(delay); type(ch)` in a loop.  Deterministic in
  ## `(text, preset, seed)`.
  let p = keystrokePacingFor(preset)
  var rng = newPacingRng(seed)
  result = newSeqOfCap[float](text.len)
  for _ in text:
    result.add logNormalDelayMs(rng, p)

proc idlePauseMs*(preset: PacingPreset, seed: int64,
                  scale: float = 4.0): float =
  ## A single "idle / think" pause (ms) — the beat before switching focus,
  ## before starting to type, or the send-window pause after finishing.  It is
  ## a log-normal draw whose mean is `scale ×` the preset's inter-key mean
  ## (a human pauses far longer between *decisions* than between keys).
  ## Deterministic in `(preset, seed, scale)`.
  var p = keystrokePacingFor(preset)
  p.meanMs = p.meanMs * scale
  p.maxMs = p.maxMs * scale
  var rng = newPacingRng(seed)
  logNormalDelayMs(rng, p)

# ---------------------------------------------------------------------------
# Bézier mouse motion (cubic, with slight overshoot)
# ---------------------------------------------------------------------------

func cubicBezier(p0, p1, p2, p3, t: float): float =
  ## Scalar cubic Bézier evaluation at parameter `t`.
  let mt = 1.0 - t
  mt*mt*mt*p0 + 3.0*mt*mt*t*p1 + 3.0*mt*t*t*p2 + t*t*t*p3

proc bezierMousePath*(src, dst: Point, points: int, seed: int64,
                      overshoot: float = 0.14): seq[Point] =
  ## Sample `points` positions along a cubic Bézier from `src` to `dst`.
  ##
  ## The curve is constructed so it:
  ##   * **starts exactly at `src`** (`result[0] == src`) and **ends exactly at
  ##     `dst`** (`result[^1] == dst`) — the endpoints are Bézier anchors, so
  ##     this is exact, not approximate;
  ##   * **overshoots** the target: the second control point is placed a
  ##     fraction `overshoot` *beyond* `dst` along the travel axis, so the path
  ##     sails slightly past `dst` near the end and settles back — the way a
  ##     hand does;
  ##   * **curves** off the straight line via a seeded perpendicular bow, so
  ##     two different seeds trace visibly different arcs while keeping the same
  ##     start, end, and along-axis progress.
  ##
  ## Deterministic in `(src, dst, points, seed, overshoot)`.
  if points < 2:
    raise newException(PacingError,
      "bezierMousePath needs at least 2 points, got " & $points)

  let dx = dst.x - src.x
  let dy = dst.y - src.y
  let dist = sqrt(dx*dx + dy*dy)

  # Unit direction and its perpendicular.  For a zero-length move the path is
  # just the (repeated) point, so guard the division.
  var ux, uy, px, py = 0.0
  if dist > 1e-9:
    ux = dx / dist; uy = dy / dist
    px = -uy;       py = ux            # 90° rotation → perpendicular unit

  var rng = newPacingRng(seed)
  # Perpendicular bow amplitudes for the two interior control points, as a
  # fraction of travel distance.  Seeded → reproducible; signed → arcs can bow
  # either way.  Along-axis positions are fixed (0.33·d and (1+overshoot)·d) so
  # forward progress is deterministic regardless of seed.
  let bow1 = (rng.rand(2.0) - 1.0) * 0.18 * dist
  let bow2 = (rng.rand(2.0) - 1.0) * 0.10 * dist

  # Control points.  P1 a third of the way along; P2 *beyond* dst by
  # `overshoot` (this is what produces the overshoot-and-settle).
  let c1x = src.x + ux * (0.33 * dist) + px * bow1
  let c1y = src.y + uy * (0.33 * dist) + py * bow1
  let c2x = src.x + ux * ((1.0 + overshoot) * dist) + px * bow2
  let c2y = src.y + uy * ((1.0 + overshoot) * dist) + py * bow2

  result = newSeqOfCap[Point](points)
  for i in 0 ..< points:
    let t = i.float / (points - 1).float
    if i == 0:
      result.add src                    # exact anchor
    elif i == points - 1:
      result.add dst                    # exact anchor
    else:
      result.add Point(
        x: cubicBezier(src.x, c1x, c2x, dst.x, t),
        y: cubicBezier(src.y, c1y, c2y, dst.y, t))

func projectOntoAxis*(src, dst, p: Point): float =
  ## Signed distance of `p` from `src` projected onto the `src→dst` axis.
  ## Exposed for tests: the along-axis progression is deterministic (seed
  ## affects only the perpendicular bow), so tests assert monotone-ish forward
  ## progress and the overshoot peak with it.
  let dx = dst.x - src.x
  let dy = dst.y - src.y
  let dist = sqrt(dx*dx + dy*dy)
  if dist <= 1e-9: return 0.0
  ((p.x - src.x) * dx + (p.y - src.y) * dy) / dist

# ---------------------------------------------------------------------------
# Human pointer motion: Fitts'-law timing, minimum-jerk submovements
# ---------------------------------------------------------------------------
#
# `bezierMousePath` gives a path's *shape* and leaves its timing to the caller,
# which spaced the points evenly in time: every move took the same time and
# ran at one speed from start to stop. A hand does neither. The model below
# follows the motor-control literature in four places:
#
#   * **Duration** grows with the index of difficulty, Fitts' law
#     `MT = a + b·log2(D/W + 1)` (Shannon form; D the distance, W the target's
#     width along the approach): a long move to a small button takes longer
#     than a short one to a wide row.
#   * **Speed profile.** Each submovement follows the minimum-jerk profile
#     `s(τ) = 10τ³ − 15τ⁴ + 6τ⁵` (Flash & Hogan, 1985): it starts and ends at
#     rest, with its peak speed in the middle, which is the ease-in-out a viewer
#     reads as a hand.
#   * **Overshoot and correction.** A fast aimed move lands a little past its
#     target and a second, short submovement brings it back (Meyer et al.,
#     1988). A move longer than a couple of target widths therefore aims at a
#     point a few percent beyond the target, and then corrects.
#   * **Tremor.** A small, smooth perpendicular wobble, zero at both ends,
#     keeps the path from being a perfect curve.
#
# Before a click or a press the hand rests on the target for a moment (the
# dwell), which is the last point of the path repeated at a later time.
#
# Everything is seeded: `(src, dst, width, seed, motion)` always yields the same
# timed points, so a render made from a run reproduces.

type
  TimedPoint* = object
    ## A pointer position (`x`, `y`, the backend's units) reached `ms`
    ## milliseconds after the move began.
    x*, y*, ms*: float

  PointerMotion* = object
    ## The parameters of `humanPointerPath`.
    fittsA*, fittsB*: float  ## Fitts' law intercept (ms) and slope (ms per bit)
    minMs*, maxMs*: float    ## the clamp on a whole move's duration (without the dwell)
    overshoot*: float        ## the primary submovement's overshoot, a fraction of
                             ## the distance (0: none)
    maxOvershoot*: float     ## its cap, in the backend's units
    curvature*: float        ## the path's bow off the straight line, a fraction
                             ## of the distance
    jitter*: float           ## the tremor's amplitude, in the backend's units
    sampleMs*: float         ## the time between path points (16.7 ms: 60 Hz)
    dwellMs*: float          ## the rest on the target at the end (0: none)
    maxAimWidth*: float      ## the widest target Fitts' law credits: a hand aims at a
                             ## point of a large target (a large region, a full-width row),
                             ## not at the whole of it, so a long move to one is not
                             ## made in a flash

func minimumJerk*(t: float): float =
  ## The minimum-jerk position profile on [0, 1]: 0 at 0, 1 at 1, with zero
  ## speed and acceleration at both ends.
  let u = clamp(t, 0.0, 1.0)
  u*u*u*(10.0 - 15.0*u + 6.0*u*u)

func presetScale(preset: PacingPreset): float =
  case preset
  of ppTexting: 0.85
  of ppQuick: 1.0
  of ppThoughtful: 1.15
  of ppCareful: 1.3

func pointerMotionFor*(preset: PacingPreset; commit: bool): PointerMotion =
  ## The motion of a preset, in pixels. `commit` (a click, a press, a release)
  ## adds the dwell before the button acts; a plain move or hover has none.
  let s = presetScale(preset)
  PointerMotion(fittsA: 180.0 * s, fittsB: 130.0 * s, minMs: 220.0 * s, maxMs: 1300.0 * s,
                overshoot: 0.06, maxOvershoot: 36.0, curvature: 0.10, jitter: 0.8,
                sampleMs: 1000.0 / 60.0, dwellMs: (if commit: 150.0 * s else: 0.0),
                maxAimWidth: 48.0)

func fittsDurationMs*(distance, width: float; m: PointerMotion): float =
  ## A move's duration by Fitts' law, clamped to `[m.minMs, m.maxMs]`. A zero
  ## distance takes no time.
  if distance <= 1e-9: return 0.0
  let w = clamp(width, 4.0, (if m.maxAimWidth > 0: m.maxAimWidth else: Inf))
  clamp(m.fittsA + m.fittsB * log2(distance / w + 1.0), m.minMs, m.maxMs)

proc humanPointerPath*(src, dst: Point; targetWidth: float; seed: int64;
                       m: PointerMotion): seq[TimedPoint] =
  ## The timed path of a pointer moving from `src` to a target of width
  ## `targetWidth` centred on `dst` (module notes above). The first point is
  ## `src` at 0 ms; the last is exactly `dst`, at the move's duration plus the
  ## dwell. Times never decrease. Deterministic in its arguments.
  var rng = newPacingRng(seed)
  let dx = dst.x - src.x
  let dy = dst.y - src.y
  let dist = sqrt(dx*dx + dy*dy)
  result.add TimedPoint(x: src.x, y: src.y, ms: 0.0)
  if dist <= 0.5:
    if dist > 0.0: result.add TimedPoint(x: dst.x, y: dst.y, ms: m.sampleMs)
    if m.dwellMs > 0: result.add TimedPoint(x: dst.x, y: dst.y, ms: result[^1].ms + m.dwellMs)
    return
  let ux = dx / dist
  let uy = dy / dist
  let px = -uy
  let py = ux
  # the whole move, with a ±6 % human variation
  let total = fittsDurationMs(dist, targetWidth, m) * (0.94 + rng.rand(0.12))
  # where the primary submovement aims: past the target when it is far
  var aimX = dst.x
  var aimY = dst.y
  let w = max(targetWidth, 4.0)
  if m.overshoot > 0 and dist > 2.0 * w:
    let over = min(dist * m.overshoot * (0.6 + rng.rand(0.8)), m.maxOvershoot)
    let side = (rng.rand(2.0) - 1.0) * 0.35 * over
    aimX = dst.x + ux * over + px * side
    aimY = dst.y + uy * over + py * side
  let corrects = aimX != dst.x or aimY != dst.y
  let t1 = (if corrects: total * 0.8 else: total)
  let t2 = total - t1
  # the primary submovement's bow (a quadratic Bézier's control point) and
  # its tremor (two incommensurate sines under a sin(πτ) envelope)
  let bow = (rng.rand(2.0) - 1.0) * m.curvature * dist
  let cx = (src.x + aimX) / 2 + px * bow
  let cy = (src.y + aimY) / 2 + py * bow
  let f1 = 2.0 + rng.rand(1.5)
  let f2 = 4.5 + rng.rand(2.5)
  let ph1 = rng.rand(2.0 * PI)
  let ph2 = rng.rand(2.0 * PI)
  let n1 = max(2, int(ceil(t1 / m.sampleMs)))
  for i in 1 .. n1:
    let tau = i.float / n1.float
    let s = minimumJerk(tau)
    let mt = 1.0 - s
    var x = mt*mt*src.x + 2.0*mt*s*cx + s*s*aimX
    var y = mt*mt*src.y + 2.0*mt*s*cy + s*s*aimY
    let wob = m.jitter * sin(PI * tau) *
              (0.6 * sin(2.0 * PI * f1 * tau + ph1) + 0.4 * sin(2.0 * PI * f2 * tau + ph2))
    x += px * wob
    y += py * wob
    result.add TimedPoint(x: x, y: y, ms: t1 * tau)
  if corrects:
    let n2 = max(2, int(ceil(t2 / m.sampleMs)))
    for i in 1 .. n2:
      let s = minimumJerk(i.float / n2.float)
      result.add TimedPoint(x: aimX + (dst.x - aimX) * s, y: aimY + (dst.y - aimY) * s,
                            ms: t1 + t2 * i.float / n2.float)
  result[^1].x = dst.x
  result[^1].y = dst.y
  result[^1].ms = total
  if m.dwellMs > 0:
    # the rest before the button acts: a log-normal draw around the dwell
    let d = clamp(exp(gauss(rng, ln(m.dwellMs) - 0.045, 0.3)), m.dwellMs * 0.4, m.dwellMs * 2.5)
    result.add TimedPoint(x: dst.x, y: dst.y, ms: total + d)
