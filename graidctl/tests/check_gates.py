#!/usr/bin/env python3
"""List every UI call site of an AppModel operation and the .disabled(...) gate near it.

Usage: python3 -I gates.py <path-to-Sources/App>
Prints: file:line  op  gate-or-NONE  (and whether the model method guards itself)
"""
import re
import sys
from pathlib import Path

OPS = ["eject", "mount", "unmount", "mountAgain", "checkSpinState", "requestAccess",
       "rebuild", "changeMode", "startSpeedTest", "refreshNow", "cancelWait"]
call = re.compile(r"model\.(" + "|".join(OPS) + r")\(")
root = Path(sys.argv[1])

# Which model methods guard themselves (first statements after the signature).
model_src = (root / "Model.swift").read_text() + (root / "VolumeCreate.swift").read_text()
self_guard = {}
for op in OPS:
    m = re.search(r"func " + op + r"\([^)]*\)[^{]*\{(.{0,300})", model_src, re.S)
    body = m.group(1) if m else ""
    g = re.search(r"guard ([^\n]*?) else", body)
    self_guard[op] = g.group(1).strip() if g else "none"

def indent(l):
    return len(l) - len(l.lstrip())

def disabled_arg(lines, i, span):
    """The argument of the first .disabled( within lines[i:i+span], parens balanced."""
    text = "\n".join(lines[i:i + span])
    k = text.find(".disabled(")
    if k < 0:
        return "NONE"
    k += len(".disabled(")
    depth, out = 1, []
    for ch in text[k:]:
        depth += ch == "("
        depth -= ch == ")"
        if depth == 0:
            break
        out.append(ch)
    return " ".join("".join(out).split())

for f in sorted(root.glob("*.swift")):
    if f.name in ("Model.swift", "VolumeCreate.swift"):
        continue
    lines = f.read_text().splitlines()
    for i, line in enumerate(lines):
        for m in call.finditer(line):
            op = m.group(1)
            gate = disabled_arg(lines, i, 4)
            # Inside a Menu { ... }: the Menu's own .disabled applies to every item in it.
            if gate == "NONE":
                for j in range(i, max(-1, i - 12), -1):
                    if re.search(r"\bMenu\(\"", lines[j]):
                        close = next((k for k in range(i, min(len(lines), i + 20)) if re.match(r"\s*\}\s*$", lines[k]) and indent(lines[k]) == indent(lines[j])), None)
                        if close is not None:
                            g = disabled_arg(lines, close + 1, 1)
                            if g != "NONE": gate = "Menu: " + g
                        break
            print(f"{f.name}:{i + 1}\t{op}\tgate: {gate}\tmodel guard: {self_guard[op]}")
