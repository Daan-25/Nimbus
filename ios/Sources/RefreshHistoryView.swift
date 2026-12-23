import SwiftUI

/// What automatic refreshing did, under Settings.
struct RefreshHistoryView: View {
    @State private var records = RefreshHistory.load()

    var body: some View {
        List(records) { record in
            VStack(alignment: .leading, spacing: 3) {
                Label(title(record), systemImage: symbol(record))
                    .foregroundStyle(record.outcome == .failed ? .orange : .primary)
                if !record.detail.isEmpty {
                    Text(record.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("\(record.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(.app))) · \(cause(record))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .overlay {
            if records.isEmpty {
                ContentUnavailableView("Nothing yet", systemImage: "clock",
                                       description: Text("What Nimbus refreshes shows up here, also when it does so in the background."))
            }
        }
        .navigationTitle("Refresh History")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { records = RefreshHistory.load() }
        .onAppear { records = RefreshHistory.load() }
    }

    private func title(_ record: RefreshRecord) -> String {
        switch record.outcome {
        case .running: "Refreshing…"
        case .nothingDue: "Nothing to refresh yet"
        case .refreshed: "Refreshed"
        case .failed: "Didn't work"
        }
    }

    private func symbol(_ record: RefreshRecord) -> String {
        switch record.outcome {
        case .running: "arrow.clockwise"
        case .nothingDue: "clock"
        case .refreshed: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private func cause(_ record: RefreshRecord) -> String {
        switch record.trigger {
        case .background: "in the background"
        case .opened: "when you opened Nimbus"
        case .shortcut: "from Shortcuts"
        case .button: "you asked for it"
        }
    }
}
