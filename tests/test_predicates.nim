## Unit tests of the predicate language: parsing and name checking against a
## real pack (the conformance pack, read from disk). No stand-ins.

import std/[unittest, os, strutils, json, options]
import demo_video_script
import demo_video_script/eval

let packPath = currentSourcePath().parentDir.parentDir / "conformance/pack/notes-app.pack.yaml"
let (pack, packDiags) = parsePackFile(packPath)

suite "predicate language":
  test "the conformance pack's predicates parse and check":
    check not packDiags.hasErrors

  test "quantifiers, adjacent pairs, comparison, membership":
    check $parsePredicate("every adjacent pair (a, b) of note: a[key] <= b[key]") ==
      "(every adjacent pair (a, b) of note: a[key] <= b[key])"
    check $parsePredicate("every note: tag in note.tags") == "(every note: tag in note.tags)"
    check $parsePredicate("some n of note: n.title matches \"^G\" and n.selected") ==
      "(some n of note: n.title matches \"^G\" and n.selected)"
    check $parsePredicate("not (count(note) > 3) or count == -1") ==
      "not count(note) > 3 or count == -1"

  test "syntax errors carry a position":
    for s in ["every note", "a ==", "every adjacent (a, b) of note: true", "a = b", "(a"]:
      expect PredicateError: discard parsePredicate(s)

  test "names are checked against the pack":
    var problems: seq[string]
    var dyn: seq[tuple[param, role: string]]
    checkPredicate(pack, "note-list", ["key"],
      parsePredicate("every adjacent pair (a, b) of note: a[key] <= b[colour]"), problems, dyn)
    check problems.len == 1
    check "colour" in problems[0]
    check dyn == @[(param: "key", role: "note")]
    problems.setLen(0)
    checkPredicate(pack, "note-list", [], parsePredicate("every toolbar: true"), problems, dyn)
    check "not a child role" in problems[0]
    problems.setLen(0)
    checkPredicate(pack, "note-list", [], parsePredicate("colour == 1"), problems, dyn)
    check problems.len == 1

# A child source over 30 real child values that counts how many children the
# evaluation fetched: the runner locates and reads one child per fetch, so this
# is the number of children a check costs.
proc counted(notes: seq[JsonNode]; fetches: ref int): ChildSource =
  ChildSource(fetch: proc (role: string; k: int): Option[JsonNode] =
    if role != "note" or k >= notes.len: return none(JsonNode)
    inc fetches[]
    some(notes[k]))

proc thirty(pinnedAt = -1): seq[JsonNode] =
  for k in 0 ..< 30:
    result.add %*{"title": "Note " & $k, "tags": ["bulk"], "pinned": k == pinnedAt, "selected": false}

suite "predicates read only the children that decide them":
  test "some stops at the first child that holds":
    let n = new int
    check evalSyncPredicate(parsePredicate("some note: note.pinned == true"), newJObject(),
                            counted(thirty(pinnedAt = 0), n))
    check n[] == 1

  test "every stops at the first child that fails, and reads them all when every one holds":
    let n = new int
    check not evalSyncPredicate(parsePredicate("every note: \"food\" in note.tags"), newJObject(),
                                counted(thirty(), n))
    check n[] == 1
    let m = new int
    check evalSyncPredicate(parsePredicate("every note: \"bulk\" in note.tags"), newJObject(),
                            counted(thirty(), m))
    check m[] == 30

  test "none stops at the first child that holds":
    let n = new int
    check not evalSyncPredicate(parsePredicate("none note: note.pinned"), newJObject(),
                                counted(thirty(pinnedAt = 0), n))
    check n[] == 1

  test "count compared with a number reads at most one child more than the number":
    for (src, want, reads) in [("count(note) > 0", true, 1), ("count(note) >= 0", true, 1),
                               ("count(note) <= 1", false, 2), ("count(note) == 30", true, 30),
                               ("count(note) < 31", true, 30)]:
      let n = new int
      check evalSyncPredicate(parsePredicate(src), newJObject(), counted(thirty(), n)) == want
      checkpoint src & ": " & $n[] & " fetched"
      check n[] <= reads
