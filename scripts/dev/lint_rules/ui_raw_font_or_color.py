"""ui-raw-font-or-color: UI text sizes and colors come from DesignTokens.

Under Sources/UI a one-off `.font(.system(size: 11.5))` or `Color(red: ...)`
quietly adds a 19th text size or a 2nd dark surface. The six `TextRole`s,
`DesignTokens.IconSize` and the color tokens in
Sources/UI/Shared/DesignTokens.swift are the only place those values live
(see docs/ui-tokens.md), so this rule fails a raw point size or raw color
anywhere else in Sources/UI.

What counts as raw:
- fonts: `.system(size: <number>` in any spelling (`.font(.system(size:`,
  `Font.system(size:`, a ternary), and AppKit `systemFont(ofSize: <number>`
  (also `boldSystemFont` and `monospacedDigitSystemFont`);
- colors: `Color(red:`, `SwiftUI.Color(red:`, `Color(white:`, `Color(hue:`,
  `Color(.sRGB, ...)` / `Color(.displayP3, ...)`, and `NSColor(red:` with its
  `srgbRed:` / `calibratedRed:` / `deviceRed:` / `white:` variants.

Two exemptions:
- parametric wrappers: when the size, or a color's first component, is not a
  number literal (`.system(size: points, weight: weight)`,
  `NSColor(srgbRed: rgba.red, ...)`), the wrapper's caller picks the value,
  so the literal is what gets checked there;
- hero figures: a literal font size of 30 pt or more (a 46 pt Stats headline,
  a 30 pt empty-state symbol) is outside the role scale on purpose. That sits
  above `TextRole.display` (28 pt), so a raw 28 pt or 22 pt size is caught.

An argument made only of number literals and operators counts as a literal:
`242 / 255`, `0xF2`, `CGFloat(12)`, `a ? 11 : 12.5` (each branch is checked).

It's a ratchet: `.agents/lint-baseline.json` holds today's count per file, a
file fails when it gains one, and `lint.py --shrink` lowers counts as files
get cleaned. Don't raise a count to get a change through.
"""

from __future__ import annotations

import re

from lint_rules._base import swift_file

# Literal sizes at or above this are hero figures and big symbols, not text.
# Keep it above TextRole.display (28 pt) so the role scale is never exempt.
HERO_MIN_POINTS = 30.0

RULE = {
    "id": "ui-raw-font-or-color",
    "summary": "no raw font point size (`.system(size:`, `systemFont(ofSize:`) or raw color (`Color(red:`, `Color(white:`, `Color(.sRGB`, `NSColor(red:`) in Sources/UI outside DesignTokens.swift",
    "why": "19 text sizes (8 to 46, many off by half a point) and a hand-mixed dark card color had crept into Sources/UI; the six TextRoles were meant to be the only sizes",
    "fix": "text: `.textRole(.small, weight: .medium)` or `TextRole.x.font(weight:)`; SF Symbols: `DesignTokens.IconSize.glyph.font(weight:)`; colors: add or reuse a token in Sources/UI/Shared/DesignTokens.swift. Exempt: a size or first color component that isn't a number literal (parametric wrappers) and literals of 30 pt or more (hero figures). Existing hits are baselined in .agents/lint-baseline.json and may only shrink",
    "owner_doc": "docs/ui-tokens.md",
    "level": "lint",
    "paths": ["Sources/UI/**/*.swift"],
    "exclude": ["Sources/UI/Shared/DesignTokens.swift"],
    "ratchet": True,
    "proof": [
        "0dfe640bd:Sources/UI/Settings/HomeView.swift",
        "0dfe640bd:Sources/UI/Settings/SpeakerWhoSpokeCards.swift",
    ],
}

# The pattern ends at the start of the argument; _argument() reads it to the
# next top-level `,` or the closing `)`, so nested parens and casts stay whole.
_FONT = re.compile(
    r"(?:\.system\(\s*size|\b(?:system|boldSystem|monospacedDigitSystem)Font\(\s*ofSize)\s*:\s*()"
)
_COLOR = re.compile(
    r"(?<!\w)(?:NS)?Color\(\s*(?:\.(?:sRGB|sRGBLinear|displayP3)\s*,\s*)?"
    r"(?:red|white|hue|srgbRed|calibratedRed|deviceRed|calibratedWhite|deviceWhite|genericGamma22White)"
    r"\s*:\s*()"
)
_NUM_TOKEN = re.compile(r"0[xX][0-9a-fA-F_]+|0[bB][01_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?|\.\d+")
_CAST = re.compile(r"\b(?:CGFloat|Double|Float|Int|CGFloat)\s*\(")
_OPERATORS_ONLY = re.compile(r"^[\s+\-*/%()<>&|^~]*$")


def _argument(code: str, start: int) -> str:
    """The argument text from `start` to the next top-level `,` or unmatched `)`."""
    depth = 0
    for i in range(start, len(code)):
        c = code[i]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            if depth == 0:
                return code[start:i]
            depth -= 1
        elif c == "," and depth == 0:
            return code[start:i]
    return code[start:]


def _branches(arg: str) -> list:
    """A top-level `cond ? a : b` becomes [a, b]; anything else is [arg]."""
    depth = 0
    q = None
    for i, c in enumerate(arg):
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "?" and depth == 0 and q is None:
            q = i
        elif c == ":" and depth == 0 and q is not None:
            return _branches(arg[q + 1:i]) + _branches(arg[i + 1:])
    return [arg]


def _literal_value(arg: str):
    """(True, value-or-None) when `arg` is only number literals and operators."""
    stripped = _CAST.sub("(", arg.strip())
    if not stripped or not _NUM_TOKEN.search(stripped):
        return False, None
    if not _OPERATORS_ONLY.match(_NUM_TOKEN.sub("", stripped)):
        return False, None
    expr = _NUM_TOKEN.sub(lambda m: str(float(int(m.group(0).replace("_", ""), 0)))
                          if m.group(0)[:2].lower() in ("0x", "0b") else m.group(0).replace("_", ""),
                          stripped)
    try:
        return True, float(eval(expr, {"__builtins__": {}}, {}))  # numbers and operators only
    except Exception:
        return True, None


def _literals(arg: str) -> list:
    """Values of each literal branch of `arg` (None when a literal can't be evaluated)."""
    out = []
    for branch in _branches(arg):
        is_lit, value = _literal_value(branch)
        if is_lit:
            out.append(value)
    return out


_FONT_MSG = ("raw font point size in UI code. Use `.textRole(_:weight:)` for text or "
             "`DesignTokens.IconSize.<case>.font(weight:)` for an SF Symbol (sizes that aren't a "
             "number literal, and literals of 30 pt or more, are exempt)")
_COLOR_MSG = ("raw color in UI code. Reuse or add a named color in "
              "Sources/UI/Shared/DesignTokens.swift")


def check(path: str, text: str) -> list:
    if "ize" not in text and "Color" not in text:
        return []
    sf = swift_file(text)
    hits = []
    for line, m in sf.find(_FONT):
        values = _literals(_argument(sf.code, m.start(1)))
        # Parametric branches are the caller's; each literal branch must be a hero size.
        if any(v is None or v < HERO_MIN_POINTS for v in values):
            hits.append((line, _FONT_MSG))
    for line, m in sf.find(_COLOR):
        if _literals(_argument(sf.code, m.start(1))):
            hits.append((line, _COLOR_MSG))
    return sorted(hits)
