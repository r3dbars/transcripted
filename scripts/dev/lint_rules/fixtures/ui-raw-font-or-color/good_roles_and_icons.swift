// lint-fixture-path: Sources/UI/Settings/HomeView.swift
import SwiftUI

struct Row: View {
    var body: some View {
        // .font(.system(size: 12.5)) in a comment is fine, and so is a string:
        let note = "Color(red: 0.1, green: 0.1, blue: 0.1)"
        HStack {
            Text(note).textRole(.meta, weight: .medium)
            Image(systemName: "chevron.down")
                .font(DesignTokens.IconSize.chevron.font(weight: .semibold))
        }
        .foregroundStyle(DesignTokens.darkCardSurface)
        .background(NSColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1).asColor)
    }
}
