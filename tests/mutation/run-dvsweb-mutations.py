#!/usr/bin/env python3
"""DVS-web verification gate: the conformance application's web page.

Each arm is a defect in how the page times a double-click or says whether it
has handled its input; the kill command builds the page (release and with its
test-only input hold) and runs tests/web_page_test.mjs on both, in node over a
minimal DOM. See mutation_engine.py for the protocol.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mutation_engine import Arm, main  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
W = "conformance/app/notes_web.nim"

ARMS = [
    Arm("W1", W, "    var ev = InputEvent(kind: kind, row: row, col: col, mods: mods(e),\n"
                 "                        time: max(1'i64, int64(e.evTimeStamp - t0)))\n",
        "    var ev = InputEvent(kind: kind, row: row, col: col, mods: mods(e))\n",
        "a double-click timed by when the page handled its clicks, not when they happened"),
    Arm("W2", W, "  publishPending()\n  draw()\n  setIntervalMs", "  draw()\n  setIntervalMs",
        "the page publishes no pending-input count (a binding's idle would read nothing)"),
    Arm("W3", W, "      inc pendingInput\n      publishPending()\n      held.add ev",
        "      publishPending()\n      held.add ev",
        "input held but not counted as pending (idle would hold before it is handled)"),
    Arm("W4", W, "    dec pendingInput\n    publishPending()\n    if held.len > 0",
        "    publishPending()\n    if held.len > 0",
        "handled input still counted as pending (idle would never hold)"),
]

if __name__ == "__main__":
    main("dvsweb", ROOT, ARMS, ["just", "test-web-page"])
