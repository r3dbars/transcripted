"""ui-raw-font-or-color: UI text sizes and colors come from DesignTokens.

Under Sources/UI a one-off `.font(.system(size: 11.5))` or `Color(red: ...)`
quietly adds a 19th text size or a 2nd dark surface. The six `TextRole`s,
`DesignTokens.IconSize` and the color tokens in
Sources/UI/Shared/DesignTokens.swift are the only place those values live
(see docs/ui-tokens.md), so this rule fails a raw point size or raw RGB color
anywhere else in Sources/UI.

Files still waiting on an in-flight rewrite are listed in `ALLOWLIST` with the
reason. Delete an entry when its file is clean; don't add one to get a change
through. SF Symbol sizes are not an exception: use `DesignTokens.IconSize`.
"""

from __future__ import annotations

import re

from lint_rules._base import swift_file

_IN_FLIGHT = "owned by in-flight branch"

# file -> reason. Keep this list short and only shrinking.
ALLOWLIST = {
    "Sources/UI/Settings/QuietHomeLibrary.swift": _IN_FLIGHT,
    "Sources/UI/Settings/HomeCaptureList.swift": _IN_FLIGHT,
    "Sources/UI/Settings/SpeakerPeopleSettingsSection.swift": _IN_FLIGHT,
    "Sources/UI/Settings/Pages/TodaySettingsPage.swift": _IN_FLIGHT,
    "Sources/UI/Settings/Pages/HomeSettingsPage.swift": _IN_FLIGHT,
    "Sources/UI/Settings/Pages/StorageSettingsPage.swift": _IN_FLIGHT,
    "Sources/UI/Settings/TranscriptedSettingsComponents.swift": _IN_FLIGHT,
    "Sources/UI/Settings/AgentConnectionSettingsPage.swift": _IN_FLIGHT,
    "Sources/UI/Settings/AgentWritingCaptureRow.swift": _IN_FLIGHT,
}

RULE = {
    "id": "ui-raw-font-or-color",
    "summary": "no `.font(.system(size:` or `Color(red:` in Sources/UI outside DesignTokens.swift",
    "why": "19 text sizes (8 to 46, many off by half a point) and a hand-mixed dark card color had crept into Sources/UI; the six TextRoles were meant to be the only sizes",
    "fix": "text: `.textRole(.small, weight: .medium)` or `TextRole.x.font(weight:)`; SF Symbols: `DesignTokens.IconSize.glyph.font(weight:)`; colors: add or reuse a token in Sources/UI/Shared/DesignTokens.swift",
    "owner_doc": "docs/ui-tokens.md",
    "level": "lint",
    "paths": ["Sources/UI/**/*.swift"],
    "exclude": ["Sources/UI/Shared/DesignTokens.swift"],
    "ratchet": False,
    "proof": [
        "0dfe640bd:Sources/UI/Settings/HomeView.swift",
        "0dfe640bd:Sources/UI/Settings/SpeakerWhoSpokeCards.swift",
    ],
}

_FONT = re.compile(r"\.font\(\s*\.system\(\s*size\s*:")
_COLOR = re.compile(r"(?<![\w.])Color\(\s*red\s*:")


def check(path: str, text: str) -> list:
    if path in ALLOWLIST:
        return []
    if "size" not in text and "red" not in text:
        return []
    sf = swift_file(text)
    hits = []
    for line, _ in sf.find(_FONT):
        hits.append((line, "raw `.font(.system(size:))` in UI code. Use `.textRole(_:weight:)` for text or "
                           "`DesignTokens.IconSize.<case>.font(weight:)` for an SF Symbol"))
    for line, _ in sf.find(_COLOR):
        hits.append((line, "raw `Color(red:...)` in UI code. Reuse or add a named color in "
                           "Sources/UI/Shared/DesignTokens.swift"))
    return sorted(hits)
