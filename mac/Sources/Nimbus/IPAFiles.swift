import AppKit
import UniformTypeIdentifiers

/// Which app Finder opens .ipa files with. By default that's one of macOS itself, which only
/// installs apps from the App Store on the Mac.
@MainActor
enum IPAFiles {
    private static let previousKey = "previousIPAApp"

    static var openWithNimbus: Bool {
        NSWorkspace.shared.urlForApplication(toOpen: .ipa).map(isNimbus) ?? false
    }

    /// Makes Nimbus the app for .ipa files, or gives them back to the app that had them.
    static func openWithNimbus(_ on: Bool) async {
        let workspace = NSWorkspace.shared
        var app = Bundle.main.bundleURL
        if on {
            if let current = workspace.urlForApplication(toOpen: .ipa), !isNimbus(current) {
                UserDefaults.standard.set(current.path, forKey: previousKey)
            }
        } else {
            let others = workspace.urlsForApplications(toOpen: .ipa).filter { !isNimbus($0) }
            let previous = UserDefaults.standard.string(forKey: previousKey)
            guard let other = others.first(where: { $0.path == previous }) ?? others.first else { return }
            app = other
        }
        try? await workspace.setDefaultApplication(at: app, toOpen: .ipa)
    }

    private static func isNimbus(_ app: URL) -> Bool {
        Bundle(url: app)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }
}
