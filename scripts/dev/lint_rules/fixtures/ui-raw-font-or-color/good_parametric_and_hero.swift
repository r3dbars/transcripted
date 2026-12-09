// lint-fixture-path: Sources/UI/Settings/HomeView.swift
import SwiftUI

// A parametric wrapper: the caller picks the size, so the literal is checked there.
struct Monogram: View {
    let fontSize: CGFloat
    var body: some View {
        Text("AB").font(.system(size: fontSize, weight: .semibold))
    }
}

// Hero figures and big empty-state symbols (30 pt and up) sit outside the role scale.
struct Headline: View {
    var body: some View {
        Text("128").font(.system(size: 46, weight: .semibold))
        Image(systemName: "tray").font(.system(size: 30, weight: .light))
    }
}

// A color wrapper converts a value computed elsewhere.
func ink(_ rgba: (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat)) -> NSColor {
    NSColor(srgbRed: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha)
}

// A ternary whose literal branches are both hero sizes, and a size built from a variable.
struct Mixed: View {
    let flag: Bool
    let scale: CGFloat
    var body: some View {
        Text("a").font(.system(size: flag ? 30 : 46))
        Text("b").font(.system(size: 11 * scale))
    }
}
