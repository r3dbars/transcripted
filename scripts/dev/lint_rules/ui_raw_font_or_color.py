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
- hero figures: a literal font size of 20 pt or more (a 46 pt Stats headline,
  a 30 pt empty-state symbol) is outside the role scale on purpose.

It's a ratchet: `.agents/lint-baseline.json` holds today's count per file, a
file fails when it gains one, and `lint.py --shrink` lowers counts as files
get cleaned. Don't raise a count to get a change through.
"""

from __future__ import annotations

import re

from lint_rules._base import swift_file

# Literal sizes at or above this are hero figures and big symbols, not text.
HERO_MIN_POINTS = 20.0

RULE = {
    "id": "ui-raw-font-or-color",
    "summary": "no raw font point size (`.system(size:`, `systemFont(ofSize:`) or raw color (`Color(red:`, `Color(white:`, `Color(.sRGB`, `NSColor(red:`) in Sources/UI outside DesignTokens.swift",
    "why": "19 text sizes (8 to 46, many off by half a point) and a hand-mixed dark card color had crept into Sources/UI; the six TextRoles were meant to be the only sizes",
    "fix": "text: `.textRole(.small, weight: .medium)` or `TextRole.x.font(weight:)`; SF Symbols: `DesignTokens.IconSize.glyph.font(weight:)`; colors: add or reuse a token in Sources/UI/Shared/DesignTokens.swift. Exempt: a size or first color component that isn't a number literal (parametric wrappers) and literals of 20 pt or more (hero figures). Existing hits are baselined in .agents/lint-baseline.json and may only shrink",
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

# The size argument is captured up to the next `,` or `)`.
_FONT = re.compile(
    r"(?:\.system\(\s*size|\b(?:system|boldSystem|monospacedDigitSystem)Font\(\s*ofSize)\s*:\s*([^,)]*)"
)
# The first color component is captured up to the next `,` or `)`.
_COLOR = re.compile(
    r"(?<!\w)(?:NS)?Color\(\s*(?:\.(?:sRGB|sRGBLinear|displayP3)\s*,\s*)?"
    r"(?:red|white|hue|srgbRed|calibratedRed|deviceRed|calibratedWhite|deviceWhite|genericGamma22White)"
    r"\s*:\s*([^,)]*)"
)
_NUMBER = re.compile(r"^\d+(?:\.\d+)?$")

_FONT_MSG = ("raw font point size in UI code. Use `.textRole(_:weight:)` for text or "
             "`DesignTokens.IconSize.<case>.font(weight:)` for an SF Symbol (sizes that aren't a "
             "number literal, and literals of 20 pt or more, are exempt)")
_COLOR_MSG = ("raw color in UI code. Reuse or add a named color in "
              "Sources/UI/Shared/DesignTokens.swift")


def _is_exempt_size(arg: str) -> bool:
    arg = arg.strip()
    if not _NUMBER.match(arg):
        return True  # parametric: the wrapper's caller supplies the value
    return float(arg) >= HERO_MIN_POINTS


def check(path: str, text: str) -> list:
    if "ize" not in text and "Color" not in text:
        return []
    sf = swift_file(text)
    hits = []
    for line, m in sf.find(_FONT):
        if _is_exempt_size(m.group(1)):
            continue
        hits.append((line, _FONT_MSG))
    for line, m in sf.find(_COLOR):
        if not _NUMBER.match(m.group(1).strip()):
            continue  # parametric: converts a value computed elsewhere
        hits.append((line, _COLOR_MSG))
    return sorted(hits)
