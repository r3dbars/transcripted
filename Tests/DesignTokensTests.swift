import AppKit
import Foundation
import SwiftUI

@MainActor
func testDesignTokens() {
    runSuite("DesignTokens — six text roles at the agreed sizes") {
        let sizes = TextRole.allCases.map(\.size)
        assertEqual(sizes, [28, 15, 13, 12, 11, 11], "display, heading, body, meta, small, label")
        assertTrue(TextRole.label.isUppercased, "the label role is uppercase")
        assertEqual(TextRole.label.tracking, 0.5, "labels use half-point tracking")
        assertTrue(
            TextRole.allCases.filter { $0 != .label }.allSatisfy { !$0.isUppercased && $0.tracking == 0 },
            "only the label role changes case or tracking"
        )
    }

    runSuite("DesignTokens — SF Symbol sizes are the agreed four") {
        let points = DesignTokens.IconSize.allCases.map(\.points)
        assertEqual(points, [9, 11, 12, 14], "chevron, glyph, control, large")
    }

    runSuite("DesignTokens — a caller's tracking after a text role still applies") {
        let title = "Weekly planning with the design team"
        let roleThenTracking = fittedWidth(Text(title).textRole(.heading).tracking(-0.2))
        let fontThenTracking = fittedWidth(Text(title).font(TextRole.heading.font()).tracking(-0.2))
        let untracked = fittedWidth(Text(title).textRole(.heading))
        assertEqual(roleThenTracking, fontThenTracking, "textRole doesn't override the caller's tracking")
        assertTrue(roleThenTracking < untracked, "the -0.2 tracking narrows the title (\(roleThenTracking) vs \(untracked))")
    }

    runSuite("DesignTokens — the label role applies both uppercase and half-point tracking") {
        let font = TextRole.label.font()
        let label = fittedWidth(Text("today").textRole(.label))
        let upperAndTracked = fittedWidth(Text("TODAY").font(font).tracking(0.5))
        let upperOnly = fittedWidth(Text("TODAY").font(font))
        let trackedOnly = fittedWidth(Text("today").font(font).tracking(0.5))
        assertEqual(label, upperAndTracked, "label renders as uppercase text with 0.5 pt tracking")
        assertTrue(label > upperOnly, "dropping the tracking would narrow the label (\(label) vs \(upperOnly))")
        assertTrue(label != trackedOnly, "dropping the uppercase would change the label's width (\(label) vs \(trackedOnly))")
    }

    runSuite("DesignTokens — page titles are the system font, semibold") {
        let display = TextRole.display.nsFont()
        let system = NSFont.systemFont(ofSize: 28, weight: .semibold)
        assertEqual(display.pointSize, 28)
        assertEqual(display.fontName, system.fontName, "display is the system sans, not a serif")
    }

    runSuite("DesignTokens — section labels are the system sans font, 11 pt semibold") {
        let label = TextRole.label.nsFont()
        let system = NSFont.systemFont(ofSize: 11, weight: .semibold)
        assertEqual(label.pointSize, 11, "label uses 11 pt")
        assertEqual(label.fontName, system.fontName, "label uses the native system sans face")
        assertFalse(label.isFixedPitch, "label is proportional sans, not monospaced")
        assertEqual(TextRole.label.defaultWeight, .semibold, "label defaults to semibold")
        assertEqual(
            TextRole.label.nsFont(weight: .medium).fontName,
            NSFont.systemFont(ofSize: 11, weight: .medium).fontName,
            "weight override applies to label like the other system roles"
        )
    }

    runSuite("DesignTokens — the popover and main window read the shared colors") {
        assertTrue(MenuTokens.textPrimaryNS === DesignTokens.NS.ink, "popover ink is the shared ink")
        assertTrue(MenuTokens.buttonBackgroundNS === DesignTokens.NS.ink, "popover filled buttons are ink")
        assertTrue(MenuTokens.statusReadyNS !== DesignTokens.NS.live, "ready is not green")
        assertEqual(MenuTokens.cardCornerRadius, DesignTokens.Radius.control, "popover cards use the control radius")
        assertEqual(LibraryTokens.radiusRaised, DesignTokens.Radius.surface, "raised cards use the surface radius")
    }

    runSuite("DesignTokens — normal text meets contrast targets in light and dark appearances") {
        let appearances: [(NSAppearance.Name, Bool)] = [
            (.aqua, false),
            (.darkAqua, false),
            (.accessibilityHighContrastAqua, true),
            (.accessibilityHighContrastDarkAqua, true)
        ]
        for (name, highContrast) in appearances {
            guard let appearance = NSAppearance(named: name) else {
                assertTrue(false, "Could not load \(name.rawValue)")
                continue
            }

            DesignTokens.withHighContrastOverride(highContrast) {
                appearance.performAsCurrentDrawingAppearance {
                    let paper = TokenSRGB(DesignTokens.NS.paper)
                    let sidebar = TokenSRGB(DesignTokens.NS.paperSidebar)
                    let fill = TokenSRGB(DesignTokens.NS.fill).composited(over: paper)
                    let selectedSidebar = TokenSRGB(DesignTokens.NS.fillStrong).composited(over: sidebar)
                    let ink = TokenSRGB(DesignTokens.NS.ink)
                    let ink2 = TokenSRGB(DesignTokens.NS.ink2)
                    let ink3 = TokenSRGB(DesignTokens.NS.ink3)
                    let live = TokenSRGB(DesignTokens.NS.live)
                    let attention = TokenSRGB(DesignTokens.NS.attention)

                    for (surface, background) in [("paper", paper), ("sidebar", sidebar), ("fill", fill)] {
                        let ink2Contrast = ink2.contrast(on: background)
                        let ink3Contrast = ink3.contrast(on: background)
                        let context = "\(name.rawValue) on \(surface)"
                        assertTrue(ink2Contrast >= 5, "ink2 \(context): \(ink2Contrast):1")
                        assertTrue(ink3Contrast >= 4.5, "ink3 \(context): \(ink3Contrast):1")
                        assertTrue(ink.contrast(on: background) > ink2Contrast && ink2Contrast > ink3Contrast, "ink hierarchy \(context)")
                    }

                    assertTrue(live.contrast(on: paper) >= 4.9, "live on paper in \(name.rawValue)")
                    assertTrue(live.contrast(on: selectedSidebar) >= 4.5, "live timer on selected sidebar in \(name.rawValue)")
                    assertTrue(live.contrast(on: fill) >= 4.5, "live on fill in \(name.rawValue)")
                    assertTrue(attention.contrast(on: paper) >= 4.7, "attention on paper in \(name.rawValue)")
                    assertTrue(attention.contrast(on: fill) >= 4.7, "attention on fill in \(name.rawValue)")
                }
            }
        }
    }

    runSuite("DesignTokens — High Contrast keeps the base surfaces and strengthens ink and borders") {
        let appearancePairs: [(NSAppearance.Name, NSAppearance.Name)] = [
            (.aqua, .accessibilityHighContrastAqua),
            (.darkAqua, .accessibilityHighContrastDarkAqua)
        ]
        for (standardName, highContrastName) in appearancePairs {
            let tokens = [DesignTokens.NS.paper, DesignTokens.NS.paperSidebar, DesignTokens.NS.ink,
                          DesignTokens.NS.ink2, DesignTokens.NS.ink3, DesignTokens.NS.hairline,
                          DesignTokens.NS.hairlineStrong]
            guard let standard = DesignTokens.withHighContrastOverride(false, perform: {
                      resolvedTokens(tokens, in: standardName)
                  }),
                  let highContrast = DesignTokens.withHighContrastOverride(true, perform: {
                      resolvedTokens(tokens, in: highContrastName)
                  }) else {
                continue
            }

            assertEqual(Array(highContrast.prefix(3)), Array(standard.prefix(3)), highContrastName.rawValue)
            for (normal, boosted) in zip(standard.dropFirst(3), highContrast.dropFirst(3)) {
                assertTrue(boosted.contrast(on: highContrast[0]) > normal.contrast(on: standard[0]), highContrastName.rawValue)
            }
            assertTrue(highContrast[6].contrast(on: highContrast[0]) >= 3, "secondary border in \(highContrastName.rawValue)")
        }
    }

    runSuite("DesignTokens — island prompt buttons take their style from what they do") {
        let note = MeetingAutoRecordNoteCopy.prompt
        assertEqual(note.primaryTitle, "Stop", "auto-record note primary is Stop")
        assertEqual(note.primaryRole, .primary, "Stop keeps the recording, so it is the safe primary, not red")
        assertEqual(note.secondaryTitle, "Discard", "auto-record note secondary is Discard")
        assertEqual(note.secondaryRole, .standard, "the first Discard only asks, so it stays grey; red is the confirm")

        let warning = NotchIslandMeetingContent.Prompt(
            title: "No sound",
            detail: "Nothing heard for 2 minutes.",
            countdown: "",
            primaryTitle: "Stop",
            secondaryTitle: "Dismiss",
            tertiaryTitle: nil
        )
        assertEqual(warning.primaryRole, .primary, "a warning's Stop and transcribe defaults to the primary, not red")
        assertEqual(warning.secondaryRole, .standard, "Dismiss stays the quiet pill")
    }
}

/// The width SwiftUI lays a view out at, unconstrained.
@MainActor
private func fittedWidth<V: View>(_ view: V) -> CGFloat {
    NSHostingView(rootView: view.fixedSize()).fittingSize.width
}

private func resolvedTokens(_ tokens: [NSColor], in name: NSAppearance.Name) -> [TokenSRGB]? {
    guard let appearance = NSAppearance(named: name) else {
        assertTrue(false, "Could not load \(name.rawValue)")
        return nil
    }
    var resolved: [TokenSRGB] = []
    appearance.performAsCurrentDrawingAppearance {
        resolved = tokens.map { TokenSRGB($0) }
    }
    return resolved
}

private struct TokenSRGB: Equatable {
    let channels: [Double]
    let alpha: Double

    init(_ color: NSColor) {
        // Resolve the dynamic color while the test appearance is current.
        let rgb = color.usingColorSpace(.sRGB)!
        self.init(
            channels: [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)],
            alpha: Double(rgb.alphaComponent)
        )
    }

    private init(channels: [Double], alpha: Double) {
        self.channels = channels
        self.alpha = alpha
    }

    func composited(over background: Self) -> Self {
        let blended = zip(channels, background.channels).map { foreground, background in
            alpha * foreground + (1 - alpha) * background
        }
        return Self(channels: blended, alpha: 1)
    }

    func contrast(on background: Self) -> Double {
        let foreground = composited(over: background).luminance
        let backdrop = background.luminance
        return (max(foreground, backdrop) + 0.05) / (min(foreground, backdrop) + 0.05)
    }

    private var luminance: Double {
        let linear = channels.map { channel in
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
