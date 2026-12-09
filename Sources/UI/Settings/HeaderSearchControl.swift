import SwiftUI

/// Inline folding search control for page headers (Meetings, Dictations, Speakers).
///
/// Sits folded as a quiet magnifier icon (`QuietHeaderIconButton`) at rest.
/// Clicking the icon or triggering a focus request (⌘F / ⇧⌘F) expands it
/// inline into a compact 205 pt search pill right in the header, matching
/// `QuietHomeHeader` on Meetings. An empty field folds back on `Esc`, the
/// close (`×`) button, or blur.
struct HeaderSearchControl: View {
    @Binding var query: String
    let placeholder: String
    let helpText: String
    var clearAccessibilityLabel: String = "Clear search"
    let toggleAutomationIdentifier: String
    let fieldAutomationIdentifier: String
    /// Focus moves here when this changes while the page is showing (⌘F),
    /// never just because the page appears again with an old request.
    /// Supply `consumeFocusRequest` when the token lives on an external model
    /// so a request raised before the page mounted still opens once.
    var focusRequestToken: Int = 0
    var consumeFocusRequest: (@MainActor () -> Bool)? = nil
    var onFocusChange: (Bool) -> Void = { _ in }

    @FocusState private var isFocused: Bool
    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isOpen: Bool { isExpanded || isFocused || !query.isEmpty }

    var body: some View {
        Group {
            if isOpen {
                field
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .scale(scale: 0.96, anchor: .trailing))
                    )
            } else {
                QuietHeaderIconButton(
                    systemName: "magnifyingglass",
                    help: helpText,
                    automationIdentifier: toggleAutomationIdentifier
                ) {
                    open()
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isOpen)
        .onChange(of: focusRequestToken) { _, _ in
            guard consumeFocusRequest == nil else { return }
            open()
        }
        .task(id: focusRequestToken) {
            guard let consumeFocusRequest, consumeFocusRequest() else { return }
            open()
        }
        .onChange(of: isFocused) { _, focused in
            onFocusChange(focused)
            // An empty field folds back once the reader moves on.
            if !focused, query.isEmpty { isExpanded = false }
        }
        .onChange(of: query) { _, newValue in
            // A programmatic clear (e.g. review deep link) folds an unfocused field back.
            if newValue.isEmpty, !isFocused {
                isExpanded = false
            }
        }
    }

    private var field: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(DesignTokens.IconSize.glyph.font(weight: .medium))
                .foregroundStyle(LibraryTokens.ink3)
                .accessibilityHidden(true)
            TextField(
                placeholder,
                text: $query,
                prompt: Text(placeholder).foregroundStyle(LibraryTokens.ink3)
            )
            .textFieldStyle(.plain)
            .font(LibraryTokens.meta)
            .focused($isFocused)
            .onExitCommand {
                query = ""
                close()
            }
            .accessibilityLabel(Text(placeholder))
            .accessibilityIdentifier(fieldAutomationIdentifier)
            Button {
                query = ""
                close()
            } label: {
                Image(systemName: "xmark")
                    .font(DesignTokens.IconSize.chevron.font(weight: .bold))
                    .foregroundStyle(LibraryTokens.ink3)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // A 24 pt target drawn in the old 16 pt slot.
            .padding(-4)
            .help("Close search")
            .accessibilityLabel(Text(clearAccessibilityLabel))
        }
        .padding(.horizontal, 8)
        .frame(width: 205, height: HomeHitTarget.compactVisibleSize + 4)
        .background(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl + 1, style: .continuous)
                .fill(DesignTokens.fill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl + 1, style: .continuous)
                .strokeBorder(DesignTokens.hairlineStrong, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
        // Keeps the find affordance discoverable open or folded.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(toggleAutomationIdentifier)
    }

    private func open() {
        isExpanded = true
        // Focus once the field exists.
        Task { @MainActor in
            isFocused = true
        }
    }

    private func close() {
        isFocused = false
        isExpanded = false
    }
}
