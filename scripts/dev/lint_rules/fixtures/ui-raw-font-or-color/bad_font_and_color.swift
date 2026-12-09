// lint-fixture-path: Sources/UI/Settings/HomeView.swift
import SwiftUI

struct Row: View {
    static let barFont = Font.system(size: 9, weight: .bold)
    let flag = true
    var body: some View {
        Text("12.5 is not a role")
            .font(.system(size: 12.5, weight: .medium))
            .background(Color(red: 0.043, green: 0.043, blue: 0.047))
        Text("ternary")
            .font(flag ? .system(size: 11.5) : .body)
            .foregroundStyle(SwiftUI.Color(red: 0.1, green: 0.1, blue: 0.1))
        Rectangle()
            .fill(Color(.sRGB, red: 0.2, green: 0.2, blue: 0.2, opacity: 1))
            .overlay(Color(white: 0.5))
            .background(NSColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1).asColor)
    }
    func field() -> NSFont { NSFont.systemFont(ofSize: 13) }
}
