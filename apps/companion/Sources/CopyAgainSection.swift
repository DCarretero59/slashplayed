import SwiftUI

/// Settings > Games' Copy Everything Again, a row for each device that copies. Told what to show, so a test can draw it.
struct CopyAgainSection: View {
    struct Row: Identifiable {
        var id: String, name: String
        /// Its size is being worked out, for the question.
        var working = false
        var unfinished = false, disabled = false
    }
    var rows: [Row]
    var ask: (String) -> Void

    var body: some View {
        Section {
            ForEach(rows) { row in
                LabeledContent {
                    if row.working { ProgressView().controlSize(.small) }
                    Button("Copy Everything Again…") { ask(row.id) }.disabled(row.disabled)
                } label: {
                    Text(row.name)
                    if row.unfinished { Text("Not finished: the next Play finishes it.") }
                }
            }
        } header: {
            Text("Repair Copied Game Files")
        } footer: {
            Text("If a game says its data is damaged, or stopped starting after a copy: replaces every game file on the device, not just what changed. It asks first.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
