# The UXS scenario format — reference (version 1)

A **UX Scenario** (`.uxs.yaml` or `.yaml`) is a script of what a user does to an
application and what the user then sees. It has two parts: the **stage**, which sets up
the initial conditions by calling procedures your project provides, and the **steps**,
which are only user input, observations and waits. The same file runs on a terminal, a
native window, a web or Electron page, or a WebDriver target, and serves as a UI test, a
test-run recording, a documentation capture, or the extensible input to downstream
presentation tools.

The format knows no application's vocabulary. Your project describes its UI in a
**pack** — the roles of its page objects, their properties and what input they accept —
and the scenario names those roles.

The published JSON Schemas are [`schemas/v1/scenario.schema.json`](../../schemas/v1/scenario.schema.json)
and [`schemas/v1/pack.schema.json`](../../schemas/v1/pack.schema.json); `uxs schema scenario`
(or `dvs schema scenario`) prints the first. The parser and the schemas accept exactly the
same files.

## A scenario file

```yaml
scenario: 1 # the format version; another version is refused
name: notes/archive-from-keyboard
pack: notes-app
summary: Archiving the selected note with its shortcut removes it from the list.
requires: [termassert] # only when an extension step needs a backend

stage:
  - use: seed-notes
    with: { fixture: fixtures/three-notes.json }
  - use: launch-app

steps:
  - expect: { at: note-list, count: 3 }
  - click: { at: 'note-list/note[title="Groceries"]', pace: thoughtful }
  - chord: { bound: notes.archive-selected }
  - wait: { until: note-list.loaded }
  - expect: { at: 'note-list/note[title="Groceries"]', absent: true }
```

Files are standard YAML (JSON is accepted too). The reader refuses, by name, YAML
features scenarios do not need: anchors, aliases, tags, explicit keys, several documents
in one file, tabs for indentation and duplicate keys.

**Quote a locator inside `{ … }`.** YAML does not allow `[`, `]` or `,` in an unquoted
value inside a flow mapping, so `{ at: note[title="x"] }` is not YAML; write
`{ at: 'note[title="x"]' }`. On its own line (`at: note[title="x"]`) no quotes are needed.

## Locators

A locator names one page object by its path of roles, with **semantic keys**:

| Locator                                           | Means                                           |
| ------------------------------------------------- | ----------------------------------------------- |
| `note-list`                                       | the note list (a child of the root role)        |
| `note-list/note[title="Groceries"]`               | the note whose title is Groceries               |
| `dialog[title="Rename"]/text-field[label="Name"]` | a field inside a dialog                         |
| `note[title="a", tag="b"]`                        | several keys                                    |
| `note-list/note[#3]`                              | the third note — allowed, and warned about (L4) |
| `focused`                                         | whatever has input focus                        |
| `focused/ancestor(note-list)`                     | the note list containing the focus              |

The first segment is the root role or one of its children; each further segment is a
child of the previous one. There are no coordinates and no backend selectors (CSS,
XPath, accessibility ids): a backend's binding uses those internally. Resolution has
three outcomes — one instance, none, or ambiguous — and only _one_ lets an action run.

## Steps

### Input actions

| Step                | Example                                                          | Notes                                                         |
| ------------------- | ---------------------------------------------------------------- | ------------------------------------------------------------- |
| `key`               | `key: Enter`                                                     | one key, pressed and released                                 |
| `chord`             | `chord: Ctrl+K Ctrl+C`                                           | a sequence of chords, separated by one space                  |
| `chord` by binding  | `chord: { bound: notes.archive-selected }`                       | the chord currently bound to the operation, sent as real keys |
| `type`              | `type: "milk"` or `type: { text: milk, pace: quick }`            | typed key by key                                              |
| `press` / `release` | `press: Shift`, `press: { at: …, button: left }`                 | held keys and buttons                                         |
| `move`              | `move: { at: search-field, pace: quick }`                        | pointer movement                                              |
| `hover`             | `hover: { at: …, for: 800ms }`                                   | move, then hold still                                         |
| `click`             | `click: { at: …, button: right, count: 2, modifiers: [Mod] }`    | `count` 1–3                                                   |
| `drag`              | `drag: { from: { at: …, anchor: handle }, to: …, via: [ … ] }`   | press, moves, release                                         |
| `wheel`             | `wheel: { at: note-list, direction: down, amount: 3 }`           | `amount` notches (default 1)                                  |
| `wheel` until       | `wheel: { at: note-list, direction: down, until: { at: …, … } }` | a notch at a time until the observation holds (below)         |

A target is a locator, or `{ at: <locator>, anchor: <anchor> }`; anchors are declared by
the role (`title-end`, `caret-at(3)`), and `center` is implicit.

**Keys** are spelled `Enter`, `Esc`, `Tab`, `Backspace`, `Delete`, `Insert`, `Home`,
`End`, `PageUp`, `PageDown`, `Up`, `Down`, `Left`, `Right`, `Space`, `Plus` (the `+` key),
`F1`–`F24`, `Menu` (the context-menu key), the modifiers `Ctrl`, `Shift`, `Alt`, `Meta` and `Mod`, or one character.
`Mod` is the platform's primary modifier: `Meta` on macOS, `Ctrl` elsewhere. A backend
that cannot deliver a key refuses the step; it never sends a different key.

**Wheel until** brings something on screen before a scenario asserts on it, however far
the list must move: `until` is an observation, as an `expect`'s. It is checked first, and
then after every notch (each followed by `settled`), and the step ends at the first check
that holds, having turned no more notches than that took, none when it already held. The
step fails when `max-notches` notches (default 50) were turned and it never held, naming
the observation and what its last check saw: a list that lets the wheel scroll past its
end (as some text views do) never stops on its own, so the limit is what ends the step. A `timeout`
bounds it by the clock as well, with a wait's deadline semantics, including the overrun
rule. `until` with `amount` is ambiguous and a lint error (L15). Each check reads only the
children that decide it, as any check does.

There is no step that calls application code, sets a value or moves focus directly.
Focus moves the way a user moves it.

Every input action is followed by the pack's `settled` condition. `settle: false` opts
out; then the next observation needs an explicit wait (L5). The settle fails when the
application makes no progress towards it for the settle timeout (`--settle-timeout`,
default 5 s). A backend that reports progress (its `await` answers `progress: true`
while the window is still changing) is waited on for longer, up to the settle cap
(`--settle-cap`, default 60 s), so a slow redraw on a loaded machine is not taken for a
hang. A settle that reaches the cap fails with what the backend last saw, when it says
(its `await` answer's `reason`): still changing, or unchanged but not for long enough. The client actions that load a
page (`open-client`, `reload`, `duplicate`) are followed by `settled` too and take
`settle: false` the same way: an application can take longer to load than any settle limit
an input deserves, and the scenario then waits for what the loaded page shows.

### Observations

```yaml
- expect:
    at: 'note-list/note[title="Groceries"]'
    selected: true # equality
    body: { contains: milk } # a matcher
    geometry: { inside: note-list, visible: true }
- expect: { at: note-list, assert: "sorted-by(title)" }
- expect: { at: focused, role: search-field }
- expect: { at: dialog, absent: true }
```

| Matcher                     | Meaning                                                                     |
| --------------------------- | --------------------------------------------------------------------------- |
| a value, or `{ equals: v }` | equal (`{ equals: … }` for a record)                                        |
| `{ contains: v }`           | text contains `v`; lines: some line contains it; lists: some item equals it |
| `{ matches: re }`           | regular expression                                                          |
| `{ one-of: [a, b] }`        | any of the values                                                           |
| `{ lt / le / gt / ge: n }`  | numeric comparisons                                                         |
| `{ count: matcher }`        | the number of items                                                         |
| `{ subsequence: [ … ] }`    | these items, in this order, possibly with others between                    |
| `{ unordered: [ … ] }`      | exactly these items, in any order                                           |

`geometry` relations: `above`, `below`, `left-of`, `right-of`, `inside`, `overlaps`,
`aligned-left`, `aligned-top`, `spans-width-of`, `spans-height-of` (each takes a
locator), and `visible: true|false`. Positions are asserted as relations because
absolute numbers differ by backend, font and window size.

`assert` invokes a **named assertion** the role declares, with literal arguments; a bare
word is a string.

### Waits

```yaml
- wait: note-list.loaded # a role's sync condition
- wait: { until: idle, timeout: 5s } # a pack sync condition
- wait: { until: { at: dialog, present: true } } # an observation
```

A wait never passes by timing out. Its timeout holds while a check is in flight: a
check that returns after the deadline fails the wait as an overrun, even if it found the
condition holding, and the failure says how long the wait and that check took. `settled`
is always available.

### Changes outside the application

```yaml
- act: { use: write-file, with: { path: notes.json, content: "[]" } }
- wait: { until: { at: note-list, count: 0 } }
```

`act` names an **action** the pack declares (`actions:`, below): a change made outside
the application while it runs — another program writing a file, a second process of the
product started from a shell. It is never the application's own state, and a stage
procedure cannot be named here. An `act` step has no `settle`: wait for the application's
answer by name. A backend without the `act` capability makes such a scenario
`unsupported`.

### Flows, beats, captures and extension steps

```yaml
- flow: rename-note
  with: { title: Groceries, to: Shopping }
- beat: archive
  steps: […]
- capture: { name: after-archive, of: note-list }
- ext: termassert.golden # needs `requires: [termassert]`
  with: { file: goldens/list.txt }
```

A flow is a named sequence of ordinary steps declared by the pack; it can contain
nothing a scenario could not. A beat groups steps under a name that narration and video
tools refer to. An extension step is a backend-specific primitive.

### Timing and presentation annotations

Any step may carry:

| Annotation                                   | Meaning                                                        |
| -------------------------------------------- | -------------------------------------------------------------- |
| `id: name`                                   | a name to anchor narration, captions and callouts to           |
| `lead-in: 500ms`                             | pause before the step (realistic runs only)                    |
| `dwell: 1.5s`                                | hold the result on screen after the step (realistic runs only) |
| `chapter: Title`                             | a chapter marker in the recording                              |
| `narration: { text, from?, to?, voice? }`    | spoken text over a span of steps or beats                      |
| `caption: { text, from?, to?, style? }`      | on-screen text over a span                                     |
| `callout: { at, anchor?, text, from?, to? }` | an annotation drawn on a page object                           |
| `alternatives: { <capability>: [steps] }`    | an input-only alternative for backends lacking a capability    |

`type`, `move`, `hover`, `click` and `drag` take `pace`: a preset (`texting`, `quick`,
`thoughtful`, `careful`) or parameters (`preset`, `key-mean`, `key-sigma`, `key-min`,
`key-max`, `curvature`, `overshoot`, `commit-pause`, `seed`).

In realistic and virtual runs on a pixel backend, the pointer moves the way a hand does. A
move's duration follows Fitts' law, so it grows with the distance and shrinks with the
target's width along the approach. The speed eases in and out on a minimum-jerk profile. A
long move lands slightly past the target and corrects back onto it, and a small tremor keeps
the path from being a perfect curve. The pointer rests on the target briefly before a click,
or before the press and release of a drag. `overshoot` is the overshoot as a fraction of the
distance (default `0.06`, capped at 36 px). `curvature` is the bow off the straight line as a
fraction of the distance (default `0.1`). `commit-pause` is the rest before the button acts
(default `150ms`, scaled by the preset). Paths are seeded, so the same `--seed` reproduces
them. A fast run plans no path, and the pointer jumps to the target.

Durations are `250ms`, `1.5s`, `2m`, or a number of seconds. Spans are anchored to
steps, never to seconds, so narration starts at the right moment on every backend.

### Open extension properties

`scenario.schema.json` allows arbitrary additional properties (`"additionalProperties": true`)
on the scenario root, `beat` blocks, and individual steps while continuing to validate all
core keys and forbidding misplaced reserved keys (`use`, `stage`, multiple actions on one
step, `settle` on non-settling steps, `steps` outside a `beat`, or `with` outside `flow`/`ext`).

Any non-core properties are preserved verbatim across:

- the parsed model (`Scenario.extras` and `Step.extras`),
- `uxs parse` / `dvs parse` JSON output (which round-trips cleanly), and
- the runner's `manifest.json` (`scenario.extras`, `beats.<name>.extras`, `steps[].extras`),
  while being stripped from backend input-action messages.

Pass `--strict-core` to `uxs lint` / `dvs lint` when a test repository wants to reject
non-core extension keys.

## The pack file

```yaml
pack: 1
name: notes-app
root: window
roles:
  window:
    properties: { title: text }
    children: { toolbar: one, note-list: one, dialog: optional }
  note-list:
    properties: { count: int, order: lines }
    children: { note: many }
    affordances: [drop-target, wheel, focusable]
    assertions:
      sorted-by(key): "every adjacent pair (a, b) of note: a[key] <= b[key]"
    sync:
      loaded: ~ # detected by the backend binding
  note:
    keys: [title]
    properties: { title: text, selected: bool, body: lines, tags: lines }
    affordances: [click, double-click, context-click, drag-source]
    anchors: [title-end]
sync:
  settled: ~
flows:
  open-note(title):
    - click: { at: 'note-list/note[title="${title}"]' }
stages:
  seed-notes: { params: { fixture: text } }
actions:
  write-file:
    summary: Another program writes a file; the application is not told.
    params: { path: text, content: text }
```

Property types: `text`, `lines`, `bool`, `int`, `number`, `enum{a,b}`, `record`,
`list<record>`; `geometry` and `present` are implicit. Affordances: `click`,
`double-click`, `context-click`, `drag-source`, `drop-target`, `wheel`, `text-entry`,
`focusable`. Children are `one`, `optional` or `many`.

Stages are declared by signature only: their code is your project's, written in each
backend's language, and runs before the first step. After the stage ends, nothing can
call it. Actions are declared the same way and run as `act` steps; each needs a `summary`
saying what outside the application it changes.

A stage call may take 120 s; a lane raises the limit with `stage-timeout:` (ms) and
`dvs run` with `--stage-timeout MS`. The stage receives the limit as `$timeoutMs`, so a
binding can bound what it waits for by the same number.

### The predicate language

Named assertions and sync conditions are predicates over a role instance (its
properties), its children and the assertion's parameters:

```text
every adjacent pair (a, b) of note: a[key] <= b[key]
every note: tag in note.tags
some n of note: n.title matches "^G" and n.selected
none note: note.selected
count(note) <= n
```

Operators: `==`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `contains`, `matches`, `and`, `or`,
`not`. A bare name is a bound variable, a parameter, or a property of the role, in that
order. `x[p]` reads the property named by parameter `p`. Predicates are evaluated by the
runner, once, for every backend. A backend that declares `observe.children` hands the
runner a role's children with the properties a predicate reads in one `children` call, from
one reading of its surface; on any other, the runner locates and reads each child.

## Lint rules

`dvs lint` reports each finding with its rule, file, line and column.

| Rule | Finding                                                                                                                                                    | Severity |
| ---- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- | -------- |
| L1   | `steps` contains something that is not an input action, observation, wait, flow call, beat, capture, extension step or annotation — including a stage call | error    |
| L2   | a locator, key, anchor or observed property does not resolve against the pack                                                                              | error    |
| L3   | an input action's target role does not declare the affordance                                                                                              | error    |
| L4   | an ordinal locator (`[#n]`)                                                                                                                                | warning  |
| L5   | an observation directly after an input with `settle: false` and no wait                                                                                    | error    |
| L6   | a `dwell` or `lead-in` followed by an observation with no wait between                                                                                     | warning  |
| L7   | a named assertion, sync condition, flow, stage or action referenced but not declared, or given the wrong arguments                                         | error    |
| L8   | an extension step whose backend the scenario does not `require`                                                                                            | error    |
| L9   | narration, a caption or a callout anchored to a step id or beat that does not exist                                                                        | error    |
| L10  | a pack role, property, flow or assertion named like a format keyword                                                                                       | error    |
| L11  | a flow that, expanded, breaks L1                                                                                                                           | error    |
| L12  | two steps with the same id, two beats with the same name, or two captures with the same name                                                               | error    |

## The command line

Both `uxs` and `dvs` invoke the same command-line tool and accept `.uxs.yaml`, `.yaml`,
and `.json` scenario files.

```text
uxs lint <scenario>... [--pack <pack.yaml>] [--strict-core] [--json]
                                                        exit 0 clean, 1 warnings, 2 errors
uxs lint --pack <pack.yaml>                             lint a pack on its own
uxs parse <scenario>                                    print the normalised scenario (JSON)
uxs schema scenario|pack|backend-protocol               print a published schema
uxs run <scenario> --pack <pack> --backend <name | cmd:PROGRAM ARGS>
                                                        run it; exit 0 passed, 1 failed,
                                                        3 unsupported, 2 error
uxs conformance --pack <pack> --backend <...> <scenario>...
uxs lane <lane.yaml>                                    run a test lane
uxs capture-path scenario=<name> capture=<name>         resolve a citation to a file
uxs capture-path scenario=<name> steps=<from>..<to>     … or to a span of the cast
```

See [recordings.md](recordings.md) for run directories, lanes, documentation captures
and citations.

The normalised form expands every shorthand and is itself a valid scenario.
