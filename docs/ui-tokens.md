# UI tokens

One source for the look ("quiet paper, live green"): `Sources/UI/Shared/DesignTokens.swift`. `LibraryTokens` (main window), `MenuTokens` (popover) and `NotchIslandPalette` (island) all read from it, so use whichever name your file already uses. Don't add colors, sizes, radii, fonts or button looks in a screen; add the missing token there, small, and say so.

## Colors (`DesignTokens`, AppKit twins in `DesignTokens.NS`)

| Token | Use |
|---|---|
| `paper`, `paperSidebar` | Content and sidebar backgrounds |
| `ink`, `ink2`, `ink3` | Text: primary, secondary (meta), tertiary (hints, labels). `ink` is also the primary-button fill |
| `hairline`, `hairlineStrong` | Dividers; the secondary-button border |
| `fill`, `fillStrong` | The one neutral fill (hover, raised cards, chips); selected or pressed |
| `live` (`NS.liveOnDark` on the island) | Capture green. Live or just-worked only: listening, recording, pasted, live progress, played audio. The recording dot is this green everywhere (`LibraryTokens.recording`, `MenuTokens.statusRecordingNS`, `NotchIslandPalette.recording`) |
| `attention` (`NS.attentionOnDark` on the island) | Failed or needs action |
| `danger` | Only the confirm step of a destructive action (Discard this recording?, Move to Trash). Never recording, never a button at rest |
| `dictationStream`, `meetingsStream`, `writingStream` | Small marks per stream, never fills |
| `controlTint` | The window-root tint (below) |

Green is never a button, "starred", "copied", "saved", "ready", "You" or today's date. Those are `ink`/`ink2`. Speaker names use the voice-print palette (`HomeMeetingSpeakerColor`, `VoicePrintStyle`), so a person is one color everywhere.

Text contrast is measured after compositing translucent tokens over the surface.
In light and dark appearances, `ink2` reaches 5:1 and `ink3` reaches 4.5:1 on paper,
sidebar, and raised paper (paper with `fill`). Capture green reaches 4.9:1 on
paper and 4.5:1 on the selected sidebar. Attention amber reaches 4.7:1 on paper
and raised paper. macOS Increase Contrast keeps each appearance's base surfaces
and strengthens secondary and tertiary ink, dividers, and button borders.

## Shape

`DesignTokens.Radius.control` (6: buttons, rows, chips, inputs), `.surface` (12: cards, toasts, lists), `.pill(height:)`. `LibraryTokens.radiusControl` / `radiusRaised` are the same values. Minimum hit target: `DesignTokens.minimumHitTarget` (40).

## Text roles (`TextRole`)

| Role | Face | Use |
|---|---|---|
| `.display` | SF 28 semibold | Page titles (`PageScaffold`; `SettingsPageIntro` on Agent and Settings) |
| `.heading` | SF 15 semibold | Card and sheet headings |
| `.body` | SF 13 (`.medium` for row titles) | Reading text, rows |
| `.meta` | SF 12 | Durations, counts, subtitles |
| `.small` | SF 11 | Footnotes, chips |
| `.label` | SF 11 semibold, uppercase, 0.5 pt tracking | Section labels (`LibrarySectionLabel`, `SettingsCardLabel`, day headers) |

SwiftUI: `Text("Today").textRole(.label)` applies font, tracking and case; `TextRole.heading.font()` gives just the font. AppKit: `TextRole.meta.nsFont(weight: .semibold)`. Timers use monospaced digits at a role's size, formatted `5:07` (`MeetingDurationFormatter.formatDuration`, `NotchIslandPresentation.timerText`).

SF Symbols aren't text, so they don't take a role. Pick a size from `DesignTokens.IconSize` (`chevron` 9, `glyph` 11, `control` 12, `large` 14): `Image(systemName: "xmark").font(DesignTokens.IconSize.chevron.font(weight: .bold))`. Don't write a raw point size (`.system(size:)`, `NSFont.systemFont(ofSize:)`) or a raw color (`Color(red:)`, `Color(white:)`, `Color(.sRGB, ...)`, `NSColor(red:)`) in `Sources/UI`; the `ui-raw-font-or-color` lint rule ratchets them, so files with older hits (counted in `.agents/lint-baseline.json`) can't add more. It skips parametric wrappers (a size or color component that isn't a number literal) and hero figures (30 pt and up, above the 28 pt display role). Snap an odd size (11.5, 12.5, 13.5) to the nearest role when you're changing that screen anyway. `DesignTokens.darkCardSurface` and `darkCardEdge` are the always-dark review card (Speakers "Who spoke?"); `DesignTokens.HeatmapAxis` holds the Stats heatmap's 9.5 and 10 pt axis labels, which sit below the role scale to fit the grid. `.textRole` sets only the font for roles without tracking, so a `.tracking(...)` chained after it still applies.

All six roles use the system font (SF Pro); the app bundles no third-party fonts (serif page titles were turned down 2026-11-19 and JetBrains Mono labels were removed 2026-12-03).

## Buttons (`Sources/UI/Shared/DesignButtonStyles.swift`)

```swift
Button("Record a meeting") { … }.buttonStyle(.transcriptedPrimary)   // ink fill, paper text
Button("Show in Finder") { … }.buttonStyle(.transcriptedSecondary)   // hairline border
Button("Not now") { … }.buttonStyle(.transcriptedQuiet)              // text only
```

Height follows `.controlSize`: mini 20, small 24, regular 28, large 40 (onboarding and setup nav). Inline Settings actions use a 40-point hit target with compact text. The button styles skip hover and press animations when Reduce Motion is on. One primary per view. Destructive actions stay secondary or quiet ink behind their existing confirm; only the confirm itself is red. No `.borderedProminent`, no `.tint(.orange)`, no green or blue fills.

On the black island the same three are `NotchIslandButton.Style.accent` (white pill, the primary), `.plain` / `.subtle`, and `.link`; `.destructive` is red only for the confirm step that loses something (the island's "Discard this recording?"). Every drop-down's buttons come from `NotchIslandDropButtons` with a role (`NotchIslandPromptButtonRole`), never from the title. In the popover, filled rows (`MenuTokens.buttonBackgroundNS`) are the ink primary.

## Root tint

Each SwiftUI window root calls `.transcriptedRootTint()` (main window, onboarding, feedback popover), so switches, checkboxes, progress and focus are ink instead of the Mac's accent color. On dark it's a light grey so a switch's white knob still reads. Don't put `.tint(.accentColor)` on controls; let the root tint apply.
