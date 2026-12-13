import Foundation
import Testing
@testable import InnerTubeKit

@Suite struct HTTPTransportTests {
    @Test func fixtureTransportReturnsMatchedResponse() async throws {
        let t = FixtureTransport(routes: [
            .init(match: { $0.url.path.hasSuffix("/player") }, response: .init(status: 200, headers: [:], body: Data("{\"ok\":true}".utf8)))
        ])
        let resp = try await t.send(HTTPRequest(method: "POST", url: URL(string: "https://youtubei.googleapis.com/youtubei/v1/player")!, headers: [:], body: nil))
        #expect(resp.status == 200)
        #expect(String(decoding: resp.body, as: UTF8.self) == "{\"ok\":true}")
    }

    /// `followsRedirects: false` hands back the 3xx itself (the app's Shorts check, measured 2026-12-13 on catalog
    /// lectures): `/shorts/{id}` is 200 for a Short and a 303 to `/watch` for a regular video. Live, gated as
    /// `LiveResolveTests`: `INNERTUBE_LIVE=1 swift test --filter HTTPTransportTests`.
    @Test(.tags(.live), .enabled(if: ProcessInfo.processInfo.environment["INNERTUBE_LIVE"] == "1"))
    func aTransportThatRefusesRedirectsReturnsTheRedirect() async throws {
        let transport = URLSessionTransport(followsRedirects: false, timeout: 5)
        func head(_ id: String) async throws -> HTTPResponse {
            try await transport.send(HTTPRequest(method: "HEAD", url: URL(string: "https://www.youtube.com/shorts/\(id)")!,
                                                 headers: ["User-Agent": "Mozilla/5.0"], body: nil))
        }
        #expect(try await head("VBa1gUirtjg").status == 200)
        let regular = try await head("kuCeDPGJnus")
        #expect(regular.status == 303)
        #expect(regular.headers.first { $0.key.lowercased() == "location" }?.value.contains("/watch?v=kuCeDPGJnus") == true)
    }

    /// A byte source that counts what was pulled from it, so a test can see how much of a body was ever read.
    final class Pulled: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    struct CountingBytes: AsyncSequence {
        typealias Element = UInt8
        let total: Int
        let pulled: Pulled
        struct AsyncIterator: AsyncIteratorProtocol {
            var sent = 0
            let total: Int
            let pulled: Pulled
            mutating func next() async throws -> UInt8? {
                guard sent < total else { return nil }
                sent += 1
                pulled.add()
                return 0x2A
            }
        }
        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(total: total, pulled: pulled) }
    }

    /// Stage 6 I-C1: a body over the cap is read one byte past it and no further (a 5 MB stand-in for a whole video).
    @Test func aBoundedReadStopsOneBytePastTheCap() async throws {
        let pulled = Pulled()
        let body = try await URLSessionTransport.boundedBody(CountingBytes(total: 5_000_000, pulled: pulled), status: 206,
                                                             declaredLength: -1, maxBytes: 100)
        #expect(body.count == 101)
        #expect(pulled.value == 101)
    }

    /// No body byte is read for a declared oversize length or a non-2xx.
    @Test(arguments: [(200, Int64(5_000_000)), (403, Int64(-1)), (404, Int64(50))])
    func aBoundedReadOfARefusedHeadReadsNothing(_ status: Int, _ declaredLength: Int64) async throws {
        let pulled = Pulled()
        let body = try await URLSessionTransport.boundedBody(CountingBytes(total: 5_000_000, pulled: pulled), status: status,
                                                             declaredLength: declaredLength, maxBytes: 100)
        #expect(body.isEmpty)
        #expect(pulled.value == 0)
    }

    @Test func aBoundedReadWithinTheCapIsReadWhole() async throws {
        let pulled = Pulled()
        let body = try await URLSessionTransport.boundedBody(CountingBytes(total: 100, pulled: pulled), status: 206,
                                                             declaredLength: 100, maxBytes: 100)
        #expect(body == Data(repeating: 0x2A, count: 100))
    }

    @Test func manualClockAdvances() {
        let c = ManualClock()
        #expect(c.now == .zero)
        c.advance(by: .seconds(30))
        #expect(c.now == .seconds(30))
    }
}
