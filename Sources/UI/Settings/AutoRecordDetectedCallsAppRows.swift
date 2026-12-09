// AutoRecordDetectedCallsAppRows.swift
// The per-app choice under "Record detected meetings automatically". Shown
// only while the master switch is on; every supported app starts selected.

import SwiftUI

struct AutoRecordDetectedCallsAppRows: View {
    var onToggle: (String, Bool) -> Void = { _, _ in }

    @State private var selected: [String: Bool] = Self.readSelection()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(AutoRecordDetectedCallsPreferences.apps, id: \.id) { app in
                GeneralToggleRow(
                    title: app.title,
                    isOn: Binding(
                        get: { selected[app.id] ?? true },
                        set: { newValue in
                            selected[app.id] = newValue
                            AutoRecordDetectedCallsPreferences.setAppSelected(app.id, newValue)
                            onToggle(app.id, newValue)
                        }
                    ),
                    help: (selected[app.id] ?? true)
                        ? "\(app.title) calls start recording on their own."
                        : "\(app.title) calls ask first.",
                    automationIdentifier: "transcripted.settings.general.auto-record-app.\(app.id)"
                )
                .padding(.leading, 16)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .autoRecordDetectedCallsPrefsDidChange)) { _ in
            selected = Self.readSelection()
        }
    }

    private static func readSelection() -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: AutoRecordDetectedCallsPreferences.apps.map {
            ($0.id, AutoRecordDetectedCallsPreferences.isAppSelected($0.id))
        })
    }
}
