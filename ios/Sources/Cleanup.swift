import Foundation

/// What Nimbus keeps for the apps on the device, and removes again when they're gone.
extension Library {
    private static let kept = [(signed, ".app"), (profiles, ".mobileprovision"), (icons, ".png")]

    /// Whether an app is archived: off the device, with its data kept here.
    static func isArchived(_ bundleID: String) -> Bool {
        FileManager.default.fileExists(atPath: archive.appendingPathComponent(bundleID).path)
    }

    /// The apps Nimbus has a signed copy, a profile or an icon of.
    static func keptBundleIDs() -> Set<String> {
        Set(kept.flatMap { folder, ending in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix(ending) }
                .map { String($0.dropLast(ending.count)) }
        })
    }

    /// Removes all that Nimbus keeps for an app besides its .ipa file, archived data included.
    static func deleteKept(for bundleID: String) {
        // Without a name, or with "..", this would be a folder with more in it than one app.
        guard let first = bundleID.first, first != ".", !bundleID.contains("/") else { return }
        let files = kept.map { $0.appendingPathComponent(bundleID + $1) } + [archive.appendingPathComponent(bundleID)]
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    /// Removes what an install unpacked but didn't get to remove. That's every refresh of
    /// Nimbus itself, which ends the app. Only for when nothing is being installed.
    static func deleteUnpacked() {
        let folder = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".ipa_extracted") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}

enum RemovedApps {
    /// An app that's deleted from the Home Screen just isn't in the device's list anymore.
    /// Nimbus waits this long, in case the list left out an app that's still there.
    static let wait: TimeInterval = 24 * 60 * 60

    /// Since when each of these apps has been missing, and which of them for long enough.
    static func look(at missing: Set<String>, since: [String: Date], now: Date) -> (since: [String: Date], gone: Set<String>) {
        let since = Dictionary(uniqueKeysWithValues: missing.map { ($0, since[$0] ?? now) })
        return (since, missing.filter { now.timeIntervalSince(since[$0] ?? now) >= wait })
    }
}
