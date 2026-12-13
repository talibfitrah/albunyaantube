import Foundation
import InnerTubeKit

/// Owner 2026-12-13: every Short opens in the Shorts screen, wherever it is tapped. The backend has no Short flag, so
/// YouTube answers: `HEAD youtube.com/shorts/{id}`, redirects not followed, is 200 for a Short and a redirect to
/// `/watch` for any other video (probed live 2026-12-13). A browser User-Agent is required: an app's gets a 302 to
/// m.youtube.com for both. A definite answer is kept for good (a video never changes kind). A 404 (no such video) is
/// "not a Short" but not kept; anything else (offline, the timeout, a consent wall) is unknown, never kept, and the
/// caller opens the regular player.
@MainActor final class ShortsDetector {
    private let transport: any HTTPTransport
    private let defaults: UserDefaults
    // ponytail: one dictionary in UserDefaults, ~30 bytes an id; a few thousand opens stay well under a megabyte.
    private var known: [String: Bool]
    private static let key = "shortsDetector.known"

    /// Production passes `URLSessionTransport(followsRedirects: false, timeout: 2)` (`AppContainer.shortsDetector`).
    init(transport: any HTTPTransport, defaults: UserDefaults) {
        self.transport = transport
        self.defaults = defaults
        known = defaults.dictionary(forKey: Self.key) as? [String: Bool] ?? [:]
    }

    func cached(_ videoId: String) -> Bool? { known[videoId] }

    func remember(_ videoId: String, isShort: Bool) {
        guard known[videoId] != isShort else { return }
        known[videoId] = isShort
        defaults.set(known, forKey: Self.key)
    }

    /// The rows of a list that are Shorts by YouTube's own label (a channel's Shorts tab, Me's feed): one save for the
    /// whole list, and an answer YouTube already gave is kept (as Android's `remember`).
    func rememberShorts(_ videoIds: [String]) {
        let new = videoIds.filter { known[$0] == nil }
        guard !new.isEmpty else { return }
        new.forEach { known[$0] = true }
        defaults.set(known, forKey: Self.key)
    }

    func isShort(_ videoId: String) async -> Bool? {
        if let answer = known[videoId] { return answer }
        guard let url = URL(string: "https://www.youtube.com/shorts/\(videoId)") else { return nil }
        let request = HTTPRequest(method: "HEAD", url: url, headers: ["User-Agent": "Mozilla/5.0"], body: nil)
        guard let response = try? await transport.send(request) else { return nil }
        // No such video (removed, or never was; probed live 2026-12-13): not a Short, and not kept, should it return.
        if response.status == 404 { return false }
        let location = response.headers.first { $0.key.caseInsensitiveCompare("Location") == .orderedSame }?.value
        let answer: Bool? = switch response.status {
        case 200: true
        case 300..<400 where location?.contains("/watch") == true: false
        default: nil
        }
        if let answer { remember(videoId, isShort: answer) }
        return answer
    }
}
