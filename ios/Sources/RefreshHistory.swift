import Foundation

/// One time Nimbus refreshed apps, or looked whether it had to.
struct RefreshRecord: Codable, Identifiable, Equatable {
    enum Trigger: String, Codable {
        /// iOS gave Nimbus time while it wasn't on screen.
        case background
        /// Nimbus was opened when a refresh was due.
        case opened
        case shortcut
        /// The user tapped a button.
        case button
    }

    enum Outcome: String, Codable {
        case running, nothingDue, refreshed, failed
    }

    var id = UUID()
    var date = Date.now
    let trigger: Trigger
    var outcome = Outcome.running
    var detail = ""
    /// Until when Nimbus itself worked when this started. Refreshing Nimbus ends the app before
    /// it hears how that went; a later date at the next start tells.
    var ownExpiry: Date?
}

/// What automatic refreshing did, also while nobody was looking. A file in Documents, so the
/// Mac can read it too.
enum RefreshHistory {
    private static let file = Library.documents.appendingPathComponent("refresh-history.json")
    private static let limit = 50

    static func load() -> [RefreshRecord] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RefreshRecord].self, from: data)) ?? []
    }

    private static func save(_ records: [RefreshRecord]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(Array(records.prefix(limit))).write(to: file, options: .atomic)
    }

    /// Adds a record, newest first.
    static func add(_ record: RefreshRecord) {
        save([record] + load())
    }

    static func finish(_ id: UUID, _ outcome: RefreshRecord.Outcome, _ detail: String) {
        var records = load()
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].outcome = outcome
        records[index].detail = detail
        save(records)
    }

    /// At the start of the app: works out how a refresh ended that the app didn't live to see.
    static func settle(ownExpiry: Date?) {
        let records = load()
        let settled = settle(records, ownExpiry: ownExpiry)
        if settled != records { save(settled) }
    }

    static func settle(_ records: [RefreshRecord], ownExpiry: Date?) -> [RefreshRecord] {
        records.map { record in
            guard record.outcome == .running else { return record }
            var record = record
            if let before = record.ownExpiry, let ownExpiry, ownExpiry > before.addingTimeInterval(60) {
                record.outcome = .refreshed
                record.detail = "Nimbus restarted to finish."
            } else {
                record.outcome = .failed
                record.detail = "Nimbus was stopped before it was done."
            }
            return record
        }
    }
}

/// The profile this copy of Nimbus was signed with, which says until when it really works.
enum OwnProfile {
    static let expiry: Date? = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap(expiry(in:))

    /// The profile is a property list inside a signed envelope.
    static func expiry(in profile: Data) -> Date? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                from: profile[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }
}

enum RefreshPlan {
    /// How long before an app expires a refresh is due.
    static let window: TimeInterval = 2 * 24 * 60 * 60
    /// The least time between two automatic refreshes, as each signs in to Apple.
    static let interval: TimeInterval = 6 * 60 * 60

    /// When to look in the background again. Once a day while nothing is due: iOS picks its own
    /// moment, often not the first one, and the history then shows whether it runs Nimbus at
    /// all. When a refresh is due, again a few hours after the last try.
    static func nextLook(expiry: Date, lastRefresh: Date?, lastLook: Date?, now: Date) -> Date {
        let due = expiry.addingTimeInterval(-window)
        guard due <= now else {
            // Counted from the last look, not from now: this runs each time Nimbus opens, which
            // would put it off again and again. A few hours from now is still the same night.
            let soon = now.addingTimeInterval(4 * 60 * 60)
            return min(due, max(soon, lastLook?.addingTimeInterval(20 * 60 * 60) ?? soon))
        }
        return [
            now.addingTimeInterval(15 * 60),
            lastRefresh?.addingTimeInterval(interval),
            lastLook?.addingTimeInterval(3 * 60 * 60),
        ].compactMap { $0 }.max() ?? now
    }
}
