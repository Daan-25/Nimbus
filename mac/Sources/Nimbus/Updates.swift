import Foundation

/// A release of Nimbus on GitHub.
struct Release: Codable, Equatable {
    /// Without the "v" of its tag, such as "0.1.12".
    let version: String

    /// The page with the notes and the download. Made here instead of read from the answer, so
    /// the button can't lead anywhere else.
    var page: URL { URL(string: "https://github.com/\(Self.repository)/releases/tag/v\(version)")! }

    private static let repository = "Daan-25/Nimbus"

    /// The version of this copy of Nimbus.
    static let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    /// Asks GitHub for the newest release. That sends nothing about the user or their device.
    static func latest() async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Nimbus", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let release = Release(answer: data) else {
            throw URLError(.badServerResponse)
        }
        return release
    }

    init?(answer: Data) {
        struct Answer: Decodable { let tag_name: String }
        guard let tag = try? JSONDecoder().decode(Answer.self, from: answer).tag_name else { return nil }
        self.init(tag: tag)
    }

    /// Takes tags like "v0.1.12" and nothing else.
    init?(tag: String) {
        guard tag.wholeMatch(of: #/v[0-9]+(\.[0-9]+)*/#) != nil else { return nil }
        version = String(tag.dropFirst())
    }

    /// Compares number by number, so 0.1.10 is newer than 0.1.9.
    func isNewer(than other: String) -> Bool {
        let (mine, theirs) = (Self.numbers(version), Self.numbers(other))
        for index in 0..<max(mine.count, theirs.count) {
            let (a, b) = (index < mine.count ? mine[index] : 0, index < theirs.count ? theirs[index] : 0)
            if a != b { return a > b }
        }
        return false
    }

    private static func numbers(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0) ?? 0 }
    }
}
