// lint-fixture-path: Sources/UI/Settings/HomeView.swift
import SwiftUI

struct Row: View {
    var body: some View {
        Text("12.5 is not a role")
            .font(.system(size: 12.5, weight: .medium))
            .background(Color(red: 0.043, green: 0.043, blue: 0.047))
    }
}
