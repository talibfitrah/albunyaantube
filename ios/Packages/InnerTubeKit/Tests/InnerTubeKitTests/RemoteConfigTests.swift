import Foundation
import Testing
@testable import InnerTubeKit

@Suite struct RemoteConfigTests {
    @Test func bundledDefaultDecodesWithConfirmedClientTable() {
        let config = RemoteConfig.bundledDefault
        // The bundled default is the native rungs; IOS_PRODUCER, last, carries the made-for-kids videos VISIONOS
        // refuses and ANDROID (SABR-only since 2026-12) answers without an itag 18.
        #expect(config.resolverOrder == ["visionosHLS", "androidItag18", "iosProducerHLS"])
        #expect(config.clients["iosProducer"]?.clientName == "IOS_PRODUCER")
        #expect(config.schemaVersion == 1)
        #expect(config.minAppVersion == "1.0.0")
        #expect(config.manifestCacheSeconds == 3600)
        #expect(config.clients["visionos"]?.clientNameId == 101)
        #expect(config.clients["android"]?.userAgent == "com.google.android.youtube/21.26.364 (Linux; U; Android 11) gzip")
        #expect(config.clients["web"]?.userAgent == nil)
        #expect(config.featuredCategoryId == "itirf9pGpAvoBT5VSkEc")
    }

    /// RULING 63: `featuredCategoryId` is optional so a config persisted before the field existed
    /// (or a published one that omits it) still decodes, leaving the bundled default untouched.
    @Test func aDocumentWithoutFeaturedCategoryIdDecodesWithNil() throws {
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS"],"manifestCacheSeconds":3600,"clients":{}}
            """.utf8)
        let decoded = try JSONDecoder().decode(RemoteConfig.self, from: body)
        #expect(decoded.featuredCategoryId == nil)
        #expect(RemoteConfig.bundledDefault.featuredCategoryId == "itirf9pGpAvoBT5VSkEc")
    }

    /// OWNER DIRECTIVE 2026-08-27: the app never hands off to YouTube. `openInYouTube` is no longer
    /// a known strategy, so a published config that still lists it -- an older config, or one
    /// authored before the directive -- must have that rung DROPPED rather than honoured. This is
    /// the same drop-and-continue filter unknown strategies already went through.
    @Test func refreshDropsAPublishedOpenInYouTubeRung() async {
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS","openInYouTube","androidItag18"],"manifestCacheSeconds":3600,"clients":{}}
            """.utf8)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: body))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        #expect(await store.current().resolverOrder == ["visionosHLS", "androidItag18"])
    }

    /// OWNER DIRECTIVE 2026-10-14: no YouTube player of any kind. Builds 1.0.0 / 1.0.2 were served a
    /// published config that listed `embed` as a third rung; `embed` is no longer a known strategy,
    /// so `sanitized(_:)` must drop it exactly as it drops `openInYouTube` -- the published file can
    /// never turn a YouTube player back on.
    @Test func refreshDropsAPublishedEmbedStrategy() async {
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS","androidItag18","embed"],"manifestCacheSeconds":3600,"clients":{}}
            """.utf8)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: body))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        #expect(await store.current().resolverOrder == ["visionosHLS", "androidItag18"])
    }

    @Test func refreshDedupesAndCapsResolverOrderAndClampsANegativeCacheTTL() async {
        // Cubic #10: a published config could repeat a rung arbitrarily (each duplicate is a full
        // extra ladder walk per resolve) and ship a negative `manifestCacheSeconds` (which back-dates
        // every cache entry's expiry, silently disabling the manifest cache). Dedupe preserves first
        // occurrence order, the ladder is capped at 8 rungs, and the TTL floor is 0 (0 = no cache is
        // a legitimate published choice; negative is not).
        let repeated = Array(repeating: "\"visionosHLS\",\"androidItag18\"", count: 6).joined(separator: ",")
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":[\(repeated)],"manifestCacheSeconds":-5,"clients":{}}
            """.utf8)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: body))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        let config = await store.current()
        #expect(config.resolverOrder == ["visionosHLS", "androidItag18"])
        #expect(config.manifestCacheSeconds == 0)
    }

    @Test func refreshDropsUnknownResolverStrategy() async {
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS","magic","androidItag18"],"manifestCacheSeconds":3600,"clients":{}}
            """.utf8)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: body))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        let config = await store.current()
        #expect(config.resolverOrder == ["visionosHLS", "androidItag18"])
    }

    /// CF-G-13: a published order that sanitizes to EMPTY (all-unknown, or literally `[]`) must not
    /// stick as fetched/lastGood — `current()` would then never reach the bundled default, and
    /// `performResolve` walks zero rungs -> `allRungsFailed` for every video, surviving relaunch.
    /// One operator typo must never brick playback: an empty sanitized order falls back to the
    /// bundled default's order.
    @Test func refreshWithAnAllUnknownResolverOrderFallsBackToTheBundledDefaultOrder() async {
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":["typo"],"manifestCacheSeconds":3600,"clients":{}}
            """.utf8)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: body))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        #expect(await store.current().resolverOrder == RemoteConfig.bundledDefault.resolverOrder)
    }

    @Test func oversizedFetchIsRejectedKeepingLastGood() async {
        let goodBody = Data(
            """
            {"schemaVersion":2,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS"],"manifestCacheSeconds":60,"clients":{}}
            """.utf8)
        // Well-formed (fully decodable) RemoteConfig padded past 64 KiB via one client's
        // oversized userAgent — NOT non-JSON garbage. Garbage would fail to decode regardless of
        // check ordering, so it can't catch a "decode before size check" regression; this can.
        let oversizedConfig = RemoteConfig(
            schemaVersion: 3, minAppVersion: "1.0.0", resolverOrder: ["visionosHLS"], manifestCacheSeconds: 60,
            clients: [
                "padding": ClientContext(
                    clientName: "PADDING", clientVersion: "1", clientNameId: 1,
                    userAgent: String(repeating: "a", count: 64 * 1024 + 1024))
            ])
        let oversizedBody = try! JSONEncoder().encode(oversizedConfig)
        #expect(oversizedBody.count > RemoteConfigStore.maxBodyBytes)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: goodBody))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        #expect(await store.current().schemaVersion == 2)

        let oversizedTransport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: oversizedBody))
        ])
        let store2 = RemoteConfigStore(
            transport: oversizedTransport, keyValueStore: keyValueStoreWithLastGood(goodBody),
            url: URL(string: "https://example.com/remote-config.json")!)
        await store2.refresh()
        #expect(await store2.current().schemaVersion == 2)
    }

    @Test func aNon200ResponseWithADecodableBodyKeepsLastGood() async {
        let goodBody = Data(
            """
            {"schemaVersion":2,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS"],"manifestCacheSeconds":60,"clients":{}}
            """.utf8)
        let errorBody = Data(
            """
            {"schemaVersion":3,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS"],"manifestCacheSeconds":60,"clients":{}}
            """.utf8)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 500, headers: [:], body: errorBody))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: keyValueStoreWithLastGood(goodBody),
            url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        #expect(await store.current().schemaVersion == 2)
    }

    @Test func refreshDropsClientWithMismatchedClientName() async {
        // "visionos" renamed to something other than the expected "VISIONOS" — bad remote data,
        // must drop-and-continue (same pattern as the unknown-resolver-strategy filter above)
        // rather than crash `PlayerRequestBuilder.build`'s family/context precondition.
        let config = RemoteConfig(
            schemaVersion: 1, minAppVersion: "1.0.0", resolverOrder: ["visionosHLS"], manifestCacheSeconds: 3600,
            clients: [
                "visionos": ClientContext(clientName: "RENAMED_CLIENT", clientVersion: "1", clientNameId: 101),
                "android": ClientContext(clientName: "ANDROID", clientVersion: "1", clientNameId: 3),
            ])
        let body = try! JSONEncoder().encode(config)
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: body))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        let sanitized = await store.current()
        #expect(sanitized.clients["visionos"] == nil)
        #expect(sanitized.clients["android"] != nil)
    }

    @Test func malformedFetchLeavesCurrentAtBundledDefault() async {
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: Data("not json".utf8)))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        let config = await store.current()
        #expect(config == RemoteConfig.bundledDefault)
    }

    /// Plan C Task 6: the published repo-root `ios-remote-config.json` through the REAL decoder +
    /// sanitizer. The file is inert until it reaches `main`, but a typo in it is silent at runtime --
    /// `refresh()` swallows a decode failure and `current()` falls back to the bundled default, so
    /// the app looks fine and the runbook's "remote config first" rows quietly do nothing. Seeding
    /// lastGood is what runs the private `sanitized` (`RemoteConfig.swift:110-117`) without exposing
    /// it. Runs everywhere (a plain `swift test` too), and a missing file FAILS rather than skips:
    /// for installed 1.0.0 / 1.0.2 builds that file is the only guard against `embed`.
    @Test func thePublishedRepoRootConfigSurvivesSanitizing() async throws {
        let data = try Data(contentsOf: publishedConfigURL)
        // I1, checked RAW before the sanitizer hides it: installed 1.0.0 / 1.0.2 builds still know
        // `embed` and would show YouTube's player if the published file listed it.
        let raw = try JSONDecoder().decode(RemoteConfig.self, from: data)
        #expect(!raw.resolverOrder.contains("embed"), "never publish embed: 1.0.0/1.0.2 would show YouTube's player")
        let store = RemoteConfigStore(
            transport: FixtureTransport(routes: []), keyValueStore: keyValueStoreWithLastGood(data),
            url: URL(string: "https://example.invalid/none")!)
        let config = await store.current()
        // Playback Phase 2 (spec R2): the two native rungs, then the HD upgrade's switch, and the TV context as the fourth
        // family. The published ladder lost its `embed` rung to owner directive 2026-10-14, and `sanitized` would drop
        // that entry even if it came back.
        #expect(config.resolverOrder == ["visionosHLS", "androidItag18", "iosProducerHLS", "tvSamsungAdaptive"])
        #expect(config.resolverOrder == raw.resolverOrder)   // no fallback may mask a bad published order
        #expect(config.clients.count == 5)            // no clientName mismatch dropped a family
        #expect(config.clients["iosProducer"]?.clientName == "IOS_PRODUCER")
        #expect(config.clients["tvSamsung"]?.clientName == "TVHTML5")
        #expect(config.featuredCategoryId != nil)     // ruling 63's key is present
    }

    /// Task 5 (Phase 3): the kill-switch field is optional so a pre-Phase-3 persisted
    /// last-known-good config (or a published one that omits it) still decodes -- and nil must
    /// read as ENABLED, or the last-known-good darks the feature (the `featuredCategoryId`
    /// optional pattern, verbatim).
    @Test func aDocumentWithoutDownloadsEnabledDecodesNilAndReadsEnabled() throws {
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS"],"manifestCacheSeconds":3600,"clients":{}}
            """.utf8)
        let decoded = try JSONDecoder().decode(RemoteConfig.self, from: body)
        #expect(decoded.downloadsEnabled == nil)
        #expect(decoded.isDownloadsEnabled == true)
    }

    /// The OFF state must survive persistence: `false` fetched once -> sanitized -> persisted as
    /// last-known-good -> a fresh store (relaunch) still reads the feature as OFF.
    @Test func downloadsEnabledFalseRoundTripsThroughLastKnownGood() async throws {
        let body = Data(
            """
            {"schemaVersion":1,"minAppVersion":"1.0.0","resolverOrder":["visionosHLS"],"manifestCacheSeconds":3600,"clients":{},"downloadsEnabled":false}
            """.utf8)
        let keyValueStore = InMemoryKeyValueStore()
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: body))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: keyValueStore, url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        #expect(await store.current().downloadsEnabled == false)
        #expect(await store.current().isDownloadsEnabled == false)

        // Relaunch: a fresh store over the same persistence, no network.
        let relaunched = RemoteConfigStore(
            transport: FixtureTransport(routes: []), keyValueStore: keyValueStore, url: URL(string: "https://example.invalid/none")!)
        #expect(await relaunched.current().isDownloadsEnabled == false)
    }

    // MARK: - Playback Phase 2 (spec R2, R3)

    @Test func theTVRungIsKnownAndTheBundledDefaultCarriesItsContextButNotTheRung() throws {
        #expect(RemoteConfig.knownResolverStrategies.contains("tvSamsungAdaptive"))
        let tv = try #require(RemoteConfig.bundledDefault.clients["tvSamsung"])
        #expect(tv.clientName == "TVHTML5")
        #expect(tv.clientNameId == 7)
        #expect(tv.userAgent == "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1")
        #expect(!RemoteConfig.bundledDefault.resolverOrder.contains("tvSamsungAdaptive"))
    }

    @Test func aPublishedTVRungIsKeptAndAMisnamedTVContextIsDropped() async {
        var config = RemoteConfig.bundledDefault
        config.resolverOrder = ["visionosHLS", "androidItag18", "tvSamsungAdaptive"]
        config.clients["tvSamsung"]?.clientName = "WEB"
        let transport = FixtureTransport(routes: [
            .init(match: { _ in true }, response: .init(status: 200, headers: [:], body: try! JSONEncoder().encode(config)))
        ])
        let store = RemoteConfigStore(
            transport: transport, keyValueStore: InMemoryKeyValueStore(), url: URL(string: "https://example.com/remote-config.json")!)
        await store.refresh()
        let sanitized = await store.current()
        #expect(sanitized.resolverOrder == ["visionosHLS", "androidItag18", "tvSamsungAdaptive"])
        #expect(sanitized.clients["tvSamsung"] == nil)
    }

    /// Stage 6 I-M10: HD needs two edits, the rung in `resolverOrder` AND the `tvSamsung` context (the fetched `clients`
    /// replace the bundled table wholesale). Publishing the rung alone keeps HD silently off, so `sanitized` logs it once
    /// (per fetch or launch), off this flag.
    @Test func aListedTVRungWithoutItsContextIsFlagged() {
        var config = RemoteConfig.bundledDefault
        #expect(!config.hdContextMissing)                    // no rung: HD is off on purpose
        config.resolverOrder.append("tvSamsungAdaptive")
        #expect(!config.hdContextMissing)                    // both edits
        config.clients["tvSamsung"] = nil
        #expect(config.hdContextMissing)                     // the rung alone
    }

    @Test func semVerComparesNumericSegmentsNotLexicographically() {
        #expect(SemVer.compare("1.0.0", "1.0.10") == .orderedAscending)
        #expect(SemVer.compare("1.2.0", "1.10.0") == .orderedAscending)
    }

    @Test func semVerTreatsMissingTrailingSegmentsAsZero() {
        #expect(SemVer.compare("1.0", "1.0.0") == .orderedSame)
    }

    @Test func requiresUpdateComparesAppVersionAgainstMinAppVersion() {
        var config = RemoteConfig.bundledDefault
        config.minAppVersion = "1.5.0"

        #expect(config.requiresUpdate(appVersion: "1.4.9") == true)
        #expect(config.requiresUpdate(appVersion: "1.5.0") == false)
        #expect(config.requiresUpdate(appVersion: "1.5.1") == false)
    }
}

/// `IOS_REMOTE_CONFIG_PATH` (set by `ios/scripts/test.sh`), else the repo root found from this file.
private let publishedConfigURL: URL = ProcessInfo.processInfo.environment["IOS_REMOTE_CONFIG_PATH"]
    .map { URL(filePath: $0) }
    ?? URL(filePath: #filePath)        // …/ios/Packages/InnerTubeKit/Tests/InnerTubeKitTests/RemoteConfigTests.swift
        .deletingLastPathComponent()   // …/InnerTubeKitTests
        .deletingLastPathComponent()   // …/Tests
        .deletingLastPathComponent()   // …/InnerTubeKit
        .deletingLastPathComponent()   // …/Packages
        .deletingLastPathComponent()   // …/ios
        .deletingLastPathComponent()   // repo root
        .appending(path: "ios-remote-config.json")

private func keyValueStoreWithLastGood(_ data: Data) -> InMemoryKeyValueStore {
    let store = InMemoryKeyValueStore()
    store.set(RemoteConfigStore.lastGoodKey, data)
    return store
}
