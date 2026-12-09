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
    // literal arithmetic, hex, casts, ternaries, and role-scale sizes are still raw
    let a = Color(red: 242 / 255, green: 0.1, blue: 0.1)
    let b = Color(red: 0xF2 / 255.0, green: 0.1, blue: 0.1)
    let c = NSColor(srgbRed: CGFloat(0.5), green: 0.1, blue: 0.1, alpha: 1)
    let d = Font.system(size: flag ? 11 : 12.5)
    let e = Font.system(size: 28, weight: .semibold)
    let f = NSFont.systemFont(ofSize: 22)
    let g = Font.system(size: 6 * 4)
    func field() -> NSFont { NSFont.systemFont(ofSize: 13) }
}
