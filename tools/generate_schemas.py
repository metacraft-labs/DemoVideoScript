#!/usr/bin/env python3
"""Generates the published JSON Schemas of the scenario format.

The schemas in schemas/v1/ are the published contract; this script is how they
are written, so that the regular expressions shared between them (key names,
chords, locators, durations) have one definition. `just lint` checks that the
committed schemas equal this script's output (`--check`).

The Nim parser implements the same grammar by hand; `tests/schema_agreement.py`
checks that the two agree on every corpus and fixture file.
"""
import json
import sys
from pathlib import Path

NAME = r"[a-z][a-z0-9-]*"
NAMED_KEYS = ["Enter","Esc","Tab","Backspace","Delete","Insert","Home","End","PageUp","PageDown",
              "Up","Down","Left","Right","Space","Plus","Menu","Ctrl","Shift","Alt","Meta","Mod"] + [f"F{i}" for i in range(24,0,-1)]
KEY = "(?:" + "|".join(NAMED_KEYS) + r"|[^\x00-\x20\x7f+])"
MOD = r"(?:Ctrl|Shift|Alt|Meta|Mod)"
CHORD1 = f"(?:{MOD}\\+)*{KEY}"
CHORDSEQ = f"^{CHORD1}(?: {CHORD1})*$"
KEYONLY = f"^{KEY}$"
STR = r'"(?:[^"\\]|\\.)*"'
SEL = rf"\[(?:#[1-9][0-9]*|{NAME}={STR}(?:, *{NAME}={STR})*)\]"
SEG = rf"{NAME}(?:{SEL})?"
LOC = rf"^(?:focused|{SEG})(?:/(?:ancestor\({NAME}\)|{SEG}))*$"
DUR = r"^[0-9]+(?:\.[0-9]+)?(?:ms|s|m)$"
ARG = rf"(?:{STR}|-?[0-9]+(?:\.[0-9]+)?|[A-Za-z0-9_.-]+)"
INVOKE = rf"^{NAME}(?:\((?:{ARG}(?:, *{ARG})*)?\))?$"
SYNC = rf"^{NAME}(?:\.{NAME})*$"
ANCHOR = rf"^{NAME}(?:\((?:{ARG}(?:, *{ARG})*)?\))?$"
SIG = rf"^{NAME}(?:\((?:{NAME}(?:, *{NAME})*)?\))?$"
TYPE = rf"^(?:text|lines|bool|int|number|record|list<record>|enum\{{[a-z0-9-]+(?:,[a-z0-9-]+)*\}})$"
SCEN = r"^[a-z0-9][a-z0-9-]*(?:/[a-z0-9][a-z0-9-]*)*$"

BASE = "https://github.com/metacraft-labs/DemoVideoScript/schemas/v1/"

CAPABILITIES = [
    "input.key", "input.chord", "input.text", "input.pointer.move", "input.pointer.click",
    "input.pointer.drag", "input.wheel", "input.hover",
    "observe.text", "observe.geometry", "observe.style", "observe.image", "observe.focus",
    "sync.event", "sync.visual-settle",
    "record.cast", "record.video", "record.still", "record.mask",
    "client.multi", "client.reload", "client.duplicate",
    "client.isolation.separate", "client.isolation.shared", "act",
]
# capabilities a backend declares that no scenario requires: they change how the
# runner reaches the backend, not what a scenario can do
BACKEND_ONLY_CAPABILITIES = ["observe.children", "observe.children.by-locator"]
AFFORDANCES = ["click", "double-click", "context-click", "drag-source", "drop-target",
               "wheel", "text-entry", "focusable"]
PACE_PRESETS = ["texting", "quick", "thoughtful", "careful"]
RESERVED_OBS = ["at", "assert", "geometry", "role", "absent", "present", "holds"]
RELATIONS = ["above", "below", "left-of", "right-of", "inside", "overlaps", "aligned-left",
             "aligned-top", "spans-width-of", "spans-height-of"]


def scenario_schema():
    d = {}
    d["name"] = {"type": "string", "pattern": f"^{NAME}$"}
    d["duration"] = {"oneOf": [{"type": "string", "pattern": DUR},
                               {"type": "number", "minimum": 0}]}
    d["locator"] = {"type": "string", "pattern": LOC}
    d["anchor"] = {"type": "string", "pattern": ANCHOR}
    d["target"] = {"oneOf": [
        {"$ref": "#/$defs/locator"},
        {"type": "object", "required": ["at"], "additionalProperties": False,
         "properties": {"at": {"$ref": "#/$defs/locator"}, "anchor": {"$ref": "#/$defs/anchor"}}},
    ]}
    d["pace"] = {"oneOf": [
        {"enum": PACE_PRESETS},
        {"type": "object", "additionalProperties": False, "minProperties": 1,
         "properties": {
             "preset": {"enum": PACE_PRESETS},
             "key-mean": {"$ref": "#/$defs/duration"},
             "key-sigma": {"type": "number", "minimum": 0},
             "key-min": {"$ref": "#/$defs/duration"},
             "key-max": {"$ref": "#/$defs/duration"},
             "curvature": {"type": "number", "minimum": 0},
             "overshoot": {"type": "number", "minimum": 0},
             "commit-pause": {"$ref": "#/$defs/duration"},
             "seed": {"type": "integer"},
         }},
    ]}
    d["button"] = {"enum": ["left", "right", "middle"]}
    d["modifiers"] = {"type": "array", "uniqueItems": True,
                      "items": {"enum": ["Ctrl", "Shift", "Alt", "Meta", "Mod"]}}
    d["key"] = {"type": "string", "pattern": KEYONLY}
    d["chord"] = {"type": "string", "pattern": CHORDSEQ}
    d["span"] = {"type": "object", "required": ["text"], "additionalProperties": False,
                 "properties": {"text": {"type": "string"}, "from": {"$ref": "#/$defs/name"},
                                "to": {"$ref": "#/$defs/name"},
                                "voice": {"type": "string"}, "style": {"type": "string"}}}
    d["callout"] = {"type": "object", "required": ["at", "text"], "additionalProperties": False,
                    "properties": {"at": {"$ref": "#/$defs/locator"},
                                   "anchor": {"$ref": "#/$defs/anchor"},
                                   "text": {"type": "string"},
                                   "from": {"$ref": "#/$defs/name"}, "to": {"$ref": "#/$defs/name"}}}
    scalar = [{"type": "string"}, {"type": "number"}, {"type": "boolean"}, {"type": "null"}]
    d["matcher"] = {"oneOf": scalar + [
        {"type": "array"},
        {"type": "object", "minProperties": 1, "maxProperties": 1, "additionalProperties": False,
         "properties": {
             "equals": {},
             "contains": {},
             "matches": {"type": "string"},
             "one-of": {"type": "array", "minItems": 1},
             "lt": {"type": "number"}, "le": {"type": "number"},
             "gt": {"type": "number"}, "ge": {"type": "number"},
             "count": {"$ref": "#/$defs/matcher"},
             "subsequence": {"type": "array"},
             "unordered": {"type": "array"},
         }},
    ]}
    geo = {r: {"$ref": "#/$defs/locator"} for r in RELATIONS}
    geo["visible"] = {"type": "boolean"}
    d["geometry"] = {"type": "object", "minProperties": 1, "additionalProperties": False,
                     "properties": geo}
    d["invocation"] = {"type": "string", "pattern": INVOKE}
    d["observation"] = {
        "type": "object", "required": ["at"],
        "properties": {
            "at": {"$ref": "#/$defs/locator"},
            "assert": {"oneOf": [{"$ref": "#/$defs/invocation"},
                                 {"type": "array", "minItems": 1,
                                  "items": {"$ref": "#/$defs/invocation"}}]},
            "geometry": {"$ref": "#/$defs/geometry"},
            "role": {"$ref": "#/$defs/name"},
            "absent": {"type": "boolean"},
            "present": {"type": "boolean"},
            "holds": {"$ref": "#/$defs/duration"},
        },
        "patternProperties": {f"^(?!(?:{'|'.join(RESERVED_OBS)})$){NAME}$": {"$ref": "#/$defs/matcher"}},
        "additionalProperties": False,
    }
    d["until"] = {"oneOf": [{"type": "string", "pattern": SYNC}, {"$ref": "#/$defs/observation"}]}

    annotations = {
        "id": {"$ref": "#/$defs/name"},
        "as": {"$ref": "#/$defs/name"},
        "lead-in": {"$ref": "#/$defs/duration"},
        "dwell": {"$ref": "#/$defs/duration"},
        "chapter": {"type": "string"},
        "narration": {"$ref": "#/$defs/span"},
        "caption": {"$ref": "#/$defs/span"},
        "callout": {"oneOf": [{"$ref": "#/$defs/callout"},
                              {"type": "array", "items": {"$ref": "#/$defs/callout"}}]},
        "alternatives": {"type": "object", "minProperties": 1, "additionalProperties": False,
                         "properties": {c: {"$ref": "#/$defs/steps"} for c in CAPABILITIES}},
    }
    pointer_common = {"pace": {"$ref": "#/$defs/pace"}}

    def obj(required, props):
        return {"type": "object", "required": required, "additionalProperties": False,
                "properties": props}

    def target_obj(extra, required=("at",)):
        p = {"at": {"$ref": "#/$defs/locator"}, "anchor": {"$ref": "#/$defs/anchor"}}
        p.update(extra)
        return obj(list(required), p)

    actions = {
        "key": {"$ref": "#/$defs/key"},
        "chord": {"oneOf": [{"$ref": "#/$defs/chord"},
                            obj(["bound"], {"bound": {"type": "string", "pattern": SYNC}})]},
        "type": {"oneOf": [{"type": "string"},
                           obj(["text"], {"text": {"type": "string"}, **pointer_common})]},
        "press": {"oneOf": [{"$ref": "#/$defs/key"},
                            obj(["key"], {"key": {"$ref": "#/$defs/key"}}),
                            target_obj({"button": {"$ref": "#/$defs/button"}})]},
        "release": {"oneOf": [{"$ref": "#/$defs/key"},
                              obj(["key"], {"key": {"$ref": "#/$defs/key"}}),
                              target_obj({"button": {"$ref": "#/$defs/button"}})]},
        "move": {"oneOf": [{"$ref": "#/$defs/locator"}, target_obj(pointer_common)]},
        "hover": {"oneOf": [{"$ref": "#/$defs/locator"},
                            target_obj({"for": {"$ref": "#/$defs/duration"}, **pointer_common})]},
        "click": {"oneOf": [{"$ref": "#/$defs/locator"}, target_obj({
            "button": {"$ref": "#/$defs/button"},
            "count": {"type": "integer", "minimum": 1, "maximum": 3},
            "modifiers": {"$ref": "#/$defs/modifiers"}, **pointer_common})]},
        "drag": obj(["from", "to"], {
            "from": {"$ref": "#/$defs/target"}, "to": {"$ref": "#/$defs/target"},
            "via": {"type": "array", "items": {"$ref": "#/$defs/target"}},
            "button": {"$ref": "#/$defs/button"}, "modifiers": {"$ref": "#/$defs/modifiers"},
            **pointer_common}),
        "wheel": {**target_obj({"direction": {"enum": ["up", "down", "left", "right"]},
                                "amount": {"type": "integer", "minimum": 1},
                                "until": {"$ref": "#/$defs/observation",
                                          "$comment": "a notch at a time until this holds"},
                                "max-notches": {"type": "integer", "minimum": 1},
                                "timeout": {"$ref": "#/$defs/duration"}},
                               required=("at", "direction")),
                  "dependentRequired": {"max-notches": ["until"], "timeout": ["until"]}},
    }
    all_action_keys = list(actions.keys()) + [
        "expect", "wait", "flow", "beat", "capture", "ext",
        "open-client", "reload", "duplicate", "close-client", "act",
    ]
    step_reserved_keys = all_action_keys + ["settle", "steps", "with", "use", "stage"]

    def step_obj(required, props):
        full_props = dict(props)
        for reserved in step_reserved_keys:
            if reserved not in full_props:
                full_props[reserved] = False
        return {"type": "object", "required": required, "additionalProperties": True,
                "properties": full_props}

    variants = []
    for name, schema in actions.items():
        props = {name: schema, "settle": {"type": "boolean"}, **annotations}
        variants.append(step_obj([name], props))
    variants.append(step_obj(["expect"], {"expect": {"$ref": "#/$defs/observation"}, **annotations}))
    variants.append(step_obj(["wait"], {"wait": {"oneOf": [
        {"type": "string", "pattern": SYNC},
        obj(["until"], {"until": {"$ref": "#/$defs/until"},
                        "timeout": {"$ref": "#/$defs/duration"}})]}, **annotations}))
    variants.append(step_obj(["flow"], {"flow": {"$ref": "#/$defs/name"},
                                        "with": {"type": "object"}, **annotations}))
    variants.append(step_obj(["beat", "steps"], {"beat": {"$ref": "#/$defs/name"},
                                                 "steps": {"$ref": "#/$defs/steps"}, **annotations}))
    variants.append(step_obj(["capture"], {"capture": obj(["name"], {
        "name": {"$ref": "#/$defs/name"}, "of": {"$ref": "#/$defs/locator"}}), **annotations}))
    variants.append(step_obj(["ext"], {"ext": {"type": "string", "pattern": rf"^{NAME}\.{NAME}(?:\.{NAME})*$"},
                                       "with": {"type": "object"}, **annotations}))
    isolation = {"enum": ["separate", "shared"]}
    variants.append(step_obj(["open-client"], {"open-client": obj(["name", "open"], {
        "name": {"$ref": "#/$defs/name"}, "open": {"$ref": "#/$defs/name"},
        "isolation": isolation}), "settle": {"type": "boolean"}, **annotations}))
    variants.append(step_obj(["reload"], {"reload": {"$ref": "#/$defs/name"}, "settle": {"type": "boolean"}, **annotations}))
    variants.append(step_obj(["duplicate"], {"duplicate": obj(["client", "name"], {
        "client": {"$ref": "#/$defs/name"}, "name": {"$ref": "#/$defs/name"}}), "settle": {"type": "boolean"}, **annotations}))
    variants.append(step_obj(["close-client"], {"close-client": {"$ref": "#/$defs/name"}, **annotations}))
    variants.append(step_obj(["act"], {"act": obj(["use"], {
        "use": {"$ref": "#/$defs/name"}, "with": {"type": "object"}}), **annotations}))
    d["client"] = obj(["open"], {"open": {"$ref": "#/$defs/name"}, "isolation": isolation})
    d["step"] = {"oneOf": variants}
    d["steps"] = {"type": "array", "items": {"$ref": "#/$defs/step"}}
    d["stageCall"] = obj(["use"], {"use": {"$ref": "#/$defs/name"}, "with": {"type": "object"}})
    return {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "$id": BASE + "scenario.schema.json",
        "title": "UXS (DemoVideoScript) scenario, format version 1",
        "type": "object",
        "required": ["scenario", "name", "steps"],
        "additionalProperties": True,
        "properties": {
            "scenario": {"const": 1},
            "name": {"type": "string", "pattern": SCEN},
            "pack": {"type": "string", "pattern": f"^{NAME}$"},
            "summary": {"type": "string"},
            "requires": {"type": "array", "uniqueItems": True, "items": {"$ref": "#/$defs/name"}},
            "stage": {"type": "array", "items": {"$ref": "#/$defs/stageCall"}},
            "clients": {"type": "object", "minProperties": 1, "additionalProperties": False,
                        "patternProperties": {f"^{NAME}$": {"$ref": "#/$defs/client"}}},
            "steps": {"$ref": "#/$defs/steps"},
        },
        "$defs": d,
    }


def pack_schema():
    d = {}
    d["name"] = {"type": "string", "pattern": f"^{NAME}$"}
    d["type"] = {"type": "string", "pattern": TYPE}
    d["predicate"] = {"type": "string", "minLength": 1}
    d["role"] = {
        "type": "object", "additionalProperties": False,
        "properties": {
            "keys": {"type": "array", "uniqueItems": True, "items": {"$ref": "#/$defs/name"}},
            "properties": {"type": "object", "additionalProperties": False,
                           "patternProperties": {f"^{NAME}$": {"$ref": "#/$defs/type"}}},
            "children": {"type": "object", "additionalProperties": False,
                         "patternProperties": {f"^{NAME}$": {"enum": ["one", "optional", "many"]}}},
            "affordances": {"type": "array", "uniqueItems": True, "items": {"enum": AFFORDANCES}},
            "anchors": {"type": "array", "uniqueItems": True,
                        "items": {"type": "string", "pattern": SIG}},
            "assertions": {"type": "object", "additionalProperties": False,
                           "patternProperties": {SIG: {"$ref": "#/$defs/predicate"}}},
            "sync": {"$ref": "#/$defs/syncMap"},
        },
    }
    d["syncMap"] = {"type": "object", "additionalProperties": False,
                    "patternProperties": {SYNC: {"oneOf": [{"$ref": "#/$defs/predicate"},
                                                           {"type": "null"}]}}}
    d["stage"] = {"type": "object", "additionalProperties": False,
                  "properties": {"params": {"type": "object", "additionalProperties": False,
                                            "patternProperties": {f"^{NAME}$": {"$ref": "#/$defs/type"}}},
                                 "summary": {"type": "string"}}}
    d["action"] = {"type": "object", "additionalProperties": False, "required": ["summary"],
                   "properties": {"params": {"type": "object", "additionalProperties": False,
                                             "patternProperties": {f"^{NAME}$": {"$ref": "#/$defs/type"}}},
                                  "summary": {"type": "string", "minLength": 1}}}
    return {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "$id": BASE + "pack.schema.json",
        "title": "DemoVideoScript pack (backend-neutral part), format version 1",
        "type": "object",
        "required": ["pack", "name", "root", "roles"],
        "additionalProperties": False,
        "properties": {
            "pack": {"const": 1},
            "name": {"$ref": "#/$defs/name"},
            "summary": {"type": "string"},
            "root": {"$ref": "#/$defs/name"},
            "roles": {"type": "object", "minProperties": 1, "additionalProperties": False,
                      "patternProperties": {f"^{NAME}$": {"$ref": "#/$defs/role"}}},
            "sync": {"$ref": "#/$defs/syncMap"},
            "flows": {"type": "object", "additionalProperties": False,
                      "$comment": "flow bodies are checked after parameter substitution (lint L11)",
                      "patternProperties": {SIG: {"type": "array",
                                                  "items": {"type": "object"}}}},
            "clients": {"type": "object", "additionalProperties": False,
                        "$comment": "client kinds a scenario can open; opened: the condition "
                                    "that means one finished opening",
                        "patternProperties": {f"^{NAME}$": {"oneOf": [
                            {"type": "object", "additionalProperties": False,
                             "properties": {"opened": {"type": "string", "pattern": SYNC}}},
                            {"type": "null"}]}}},
            "stages": {"type": "object", "additionalProperties": False,
                       "patternProperties": {f"^{NAME}$": {"oneOf": [{"$ref": "#/$defs/stage"},
                                                                     {"type": "null"}]}}},
            "actions": {"type": "object", "additionalProperties": False,
                        "$comment": "changes outside the application a step may make "
                                    "(Proposal-Outside-Actions.md); the summary says what",
                        "patternProperties": {f"^{NAME}$": {"$ref": "#/$defs/action"}}},
        },
        "$defs": d,
    }


def protocol_schema():
    """Requests (runner -> backend) and responses (backend -> runner), one JSON
    object per line. Arms generate their types from this file."""
    d = {}
    d["segment"] = {"oneOf": [
        {"type": "object", "required": ["role"], "additionalProperties": False,
         "properties": {"role": {"type": "string", "pattern": f"^{NAME}$"},
                        "keys": {"type": "object", "additionalProperties": {"type": "string"}},
                        "ordinal": {"type": "integer", "minimum": 1}}},
        {"type": "object", "required": ["focused"], "additionalProperties": False,
         "properties": {"focused": {"const": True}}},
        {"type": "object", "required": ["ancestor"], "additionalProperties": False,
         "properties": {"ancestor": {"type": "string", "pattern": f"^{NAME}$"}}},
    ]}
    d["locator"] = {"type": "object", "required": ["segments"], "additionalProperties": False,
                    "properties": {"text": {"type": "string"},
                                   "parent": {"type": "string",
                                              "$comment": "resolve the segments among this instance's children"},
                                   "segments": {"type": "array", "items": {"$ref": "#/$defs/segment"}}}}
    d["geometry"] = {"type": "object", "required": ["x", "y", "w", "h"],
                     "properties": {"x": {"type": "number"}, "y": {"type": "number"},
                                    "w": {"type": "number"}, "h": {"type": "number"},
                                    "visible": {"type": "boolean"}}}
    req = lambda call, props, required=(): {
        "type": "object", "required": ["id", "call", *required], "additionalProperties": False,
        "properties": {"id": {"type": "integer"}, "call": {"const": call}, **props}}
    requests = [
        req("hello", {"protocol": {"const": 1}}, ["protocol"]),
        req("stage", {"use": {"type": "string", "pattern": f"^{NAME}$"},
                      "with": {"type": "object", "properties": {
                          "$base": {"type": "string"},
                          "$timeoutMs": {"type": "integer", "minimum": 1,
                                         "$comment": "how long this stage call may take (the run's "
                                                     "stage-timeout, default 120000); a binding may "
                                                     "use it as the limit of what the stage waits for"},
                          "$env": {"type": "object", "additionalProperties": {"type": "string"},
                                   "$comment": "a deterministic run's environment substitutions, "
                                               "for the application the stage starts"}}}},
            ["use", "with"]),
        req("end-stage", {}),
        req("resolve-chord", {"operation": {"type": "string", "pattern": SYNC}}, ["operation"]),
        req("locate", {"locator": {"$ref": "#/$defs/locator"}}, ["locator"]),
        req("read", {"instance": {"type": "string"},
                     "properties": {"type": "array", "items": {"type": "string"}}},
            ["instance", "properties"]),
        # the parent as an instance (observe.children) or as a locator the
        # backend resolves from the same reading (observe.children.by-locator);
        # exactly one of the two
        {**req("children", {"instance": {"type": "string"},
                            "locator": {"$ref": "#/$defs/locator"},
                            "role": {"type": "string"},
                            "properties": {"type": "array", "items": {"type": "string"}},
                            "limit": {"type": "integer", "minimum": 1,
                                      "$comment": "at most this many; absent: all"}},
               ["role", "properties"]),
         "oneOf": [{"required": ["instance"]}, {"required": ["locator"]}]},
        req("send", {"action": {"type": "object",
                                "$comment": "a normalised input step (scenario.schema.json) with 'targets' "
                                            "(instance ids for target/from/to/via) and, in realistic runs, "
                                            "'timing' (keyDelaysMs; path and approach as [x, y, ms] points "
                                            "in the backend's units); or {ext, with}"}},
            ["action"]),
        req("await", {"condition": {"type": "string", "pattern": SYNC},
                      "instance": {"type": "string"},
                      "timeoutMs": {"type": "integer", "minimum": 0}},
            ["condition", "timeoutMs"]),
        req("record", {"op": {"enum": ["start", "mark", "still", "stop"]},
                       "dir": {"type": "string"}, "path": {"type": "string"},
                       "name": {"type": "string"}, "instance": {"type": "string"},
                       "step": {"type": "integer"}, "kind": {"type": "string"},
                       "virtualMs": {"type": "number", "minimum": 0,
                                     "$comment": "mark: the step's start on the virtual timeline"},
                       "deterministic": {"type": "boolean",
                                         "$comment": "start: a documentation capture; media "
                                                     "carry no wall-clock time"},
                       "mask": {"type": "array", "items": {"type": "string"},
                                "$comment": "still: instances whose region the still masks "
                                            "(declared volatile regions)"}},
            ["op"]),
        req("hit", {"x": {"type": "number"}, "y": {"type": "number"}}, ["x", "y"]),
        req("act", {"use": {"type": "string", "pattern": f"^{NAME}$",
                            "$comment": "an action the pack declares: a change outside the "
                                        "application (Proposal-Outside-Actions.md)"},
                    "with": {"type": "object"}},
            ["use"]),
        req("client", {"op": {"enum": ["adopt", "open", "select", "reload", "duplicate", "close"],
                              "$comment": "a client of the application as a whole "
                                          "(Proposal-Multiple-Clients.md); select addresses "
                                          "the calls that follow"},
                       "name": {"type": "string", "pattern": f"^{NAME}$"},
                       "open": {"type": "string", "pattern": f"^{NAME}$",
                                "$comment": "open: the pack's client kind"},
                       "isolation": {"enum": ["separate", "shared"]},
                       "from": {"type": "string", "pattern": f"^{NAME}$",
                                "$comment": "duplicate: the client duplicated"}},
            ["op", "name"]),
        req("shutdown", {}),
    ]
    ok = lambda props, required=(): {
        "type": "object", "required": ["id", "ok", *required], "additionalProperties": False,
        "properties": {"id": {"type": "integer"}, "ok": {"const": True}, **props}}
    responses = {
        "error": {"type": "object", "required": ["id", "ok", "error"], "additionalProperties": False,
                  "properties": {"id": {"type": ["integer", "null"]}, "ok": {"const": False},
                                 "error": {"type": "object", "required": ["kind", "message"],
                                           "additionalProperties": False,
                                           "properties": {"kind": {"enum": [
                                               "unsupported", "refused", "not-found", "stage-closed",
                                               "stage", "protocol", "crashed", "internal"]},
                                               "message": {"type": "string"}}}}},
        "hello": ok({"backend": {"type": "string"}, "version": {"type": "string"},
                     "platform": {"enum": ["linux", "macos", "windows"]},
                     "capabilities": {"type": "array", "items": {"enum": CAPABILITIES + BACKEND_ONLY_CAPABILITIES}},
                     "bindings": {"type": ["object", "null"]},
                     "units": {"enum": ["cell", "px"]}},
                    ["backend", "capabilities", "units"]),
        "locate": ok({"outcome": {"enum": ["one", "none", "ambiguous"]},
                      "instance": {"type": "string"}, "role": {"type": "string"},
                      "candidates": {"type": "array", "items": {"type": "string"}}},
                     ["outcome"]),
        "read": ok({"values": {"type": "object",
                               "properties": {"geometry": {"$ref": "#/$defs/geometry"}}}},
                   ["values"]),
        # progress: not met, but still progressing at the deadline (the
        # window was still changing): a longer wait may meet it; reason: what
        # the backend last observed, for the message of a settle at its cap
        "children": ok({"children": {"type": "array", "items": {
                            "type": "object", "required": ["instance", "values"],
                            "additionalProperties": False,
                            "properties": {"instance": {"type": "string"},
                                           "values": {"type": "object"}}}},
                        "truncated": {"type": "boolean"},
                        # with a locator: the parent resolved as `locate` answers
                        "outcome": {"enum": ["one", "none", "ambiguous"]},
                        "instance": {"type": "string"}, "role": {"type": "string"},
                        "candidates": {"type": "array", "items": {"type": "string"}}},
                       ["children", "truncated"]),
        "await": ok({"met": {"type": "boolean"}, "progress": {"type": "boolean"},
                     "reason": {"type": "string"}}, ["met"]),
        "resolve-chord": ok({"chord": {"type": ["string", "null"]}}, ["chord"]),
        "hit": ok({"locator": {"type": ["string", "null"]}}, ["locator"]),
        "record": ok({"files": {"type": "array", "items": {"type": "string"}}}, ["files"]),
        # a send: where its pointer actions landed, for the runner's input
        # timeline (the notes of an input overlay)
        "send": {"type": "object", "required": ["id", "ok"], "additionalProperties": False,
                 "$comment": "An input delivered. 'delivered' (optional) says where its pointer "
                             "actions landed, in the backend's units: the runner's input timeline "
                             "places them there instead of at the target's centre.",
                 "properties": ok({"delivered": {
            "type": "object", "additionalProperties": False,
            "properties": {"pointer": {"type": "array", "items": {
                "type": "object", "required": ["action", "x", "y"],
                "properties": {
                    "action": {"enum": ["move", "press", "release", "click", "wheel"]},
                    "x": {"type": "number"}, "y": {"type": "number"},
                    "button": {"enum": ["left", "right", "middle"]},
                    "cursor": {"type": "string",
                               "$comment": "the pointer's shape where it landed, when the "
                                           "backend can read it"}}}}}}})["properties"]},
        "empty": ok({}),
    }
    rdefs = {f"response-{k}": v for k, v in responses.items()}
    return {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "$id": BASE + "backend-protocol.schema.json",
        "title": "DemoVideoScript backend protocol, version 1 (JSON lines)",
        "$comment": "A response answers the request with the same id: response-<call> "
                    "(response-empty for stage, end-stage, client, shutdown) or response-error.",
        "$defs": {**d, **rdefs,
                  "request": {"oneOf": requests},
                  "response": {"anyOf": [{"$ref": f"#/$defs/{k}"} for k in rdefs]}},
        "oneOf": [{"$ref": "#/$defs/request"}, {"$ref": "#/$defs/response"}],
    }


def render(schema):
    return json.dumps(schema, indent=2, ensure_ascii=False) + "\n"


def main():
    out = Path(__file__).resolve().parent.parent / "schemas" / "v1"
    files = {"scenario.schema.json": render(scenario_schema()),
             "pack.schema.json": render(pack_schema()),
             "backend-protocol.schema.json": render(protocol_schema())}
    check = "--check" in sys.argv
    stale = []
    for name, text in files.items():
        path = out / name
        if check:
            if not path.exists() or path.read_text() != text:
                stale.append(name)
        else:
            path.write_text(text)
    if stale:
        print("stale schemas (run tools/generate_schemas.py):", ", ".join(stale))
        sys.exit(1)


if __name__ == "__main__":
    main()
