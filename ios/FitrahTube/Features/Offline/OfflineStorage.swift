import Foundation

/// The three on-disk shapes a save can land as: HLS movpkg (engine dormant until hardware
/// proves it — `OfflineEngineSupport`), a video save's mp4 (combined on device from a video-only
/// file and the itag 140, which waits as the `m4a` until then), itag 140 audio-only.
nonisolated enum OfflineFileKind: String, CaseIterable, Sendable {
    case movpkg, mp4, m4a
}

/// File layout + storage math, pure. The manager (Task 4) owns the actual `FileManager`
/// calls, directory creation, and `isExcludedFromBackup` (pinned in Task 7).
enum OfflineStorage {
    /// `Application Support/offline/` — owner ruling: app-container storage only.
    nonisolated static func directoryURL(base: URL) -> URL {
        base.appending(path: "offline", directoryHint: .isDirectory)
    }

    /// The stored `OfflineItem.localPath` is exactly this relative name, never absolute
    /// (the container path changes across reinstalls).
    nonisolated static func fileName(itemId: String, kind: OfflineFileKind) -> String {
        "\(itemId).\(kind.rawValue)"
    }

    /// 1.0.4 I9: the save's own copy of its thumbnail, next to the file, so the Saved row shows it
    /// offline. Derived from the id like the file's name, never stored.
    nonisolated static func thumbnailName(itemId: String) -> String {
        "\(itemId).jpg"
    }

    nonisolated static func thumbnailURL(itemId: String, base: URL) -> URL {
        fileURL(relativePath: thumbnailName(itemId: itemId), base: base)
    }

    nonisolated static func fileURL(relativePath: String, base: URL) -> URL {
        directoryURL(base: base).appending(path: relativePath)
    }

    /// Per-item accounting for the footer. No quota — device storage is the natural limit
    /// (`DownloadStorage.kt:61-67`). Each row's thumbnail copy counts too (1.0.4 round 2: I9's
    /// copies are ~150 KB each, on disk next to the files).
    /// Stage 9 I13 (Cubic r4 P3): the copies' total is one stat per row, and the Saved footer and Settings' Storage
    /// row re-render on every progress tick, so both cache it off a `.task` (`thumbnailBytes`); a render sums the rows'
    /// in-memory bytes and takes that cache. Nil is the first frame, before the task lands: one read then, the
    /// `availableBytes(cached:base:)` shape.
    static func usedBytes(items: [OfflineItem], thumbnailBytes cached: Int64?, base: URL) -> Int64 {
        items.reduce(0) { $0 + $1.bytesWritten } + (cached ?? thumbnailBytes(items: items, base: base))
    }

    /// The thumbnail copies' share of `usedBytes`: one file stat per row, so never per render.
    static func thumbnailBytes(items: [OfflineItem], base: URL) -> Int64 {
        items.reduce(0) { total, item in
            let copy = thumbnailURL(itemId: item.id, base: base)
            return total + Int64((try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// The Saved screen's storage footer — "%lld saved • %@ used • %@ available", digits and
    /// byte units localized (RTL-safe numerals via `Format.localizedFormat`).
    static func footer(count: Int, used: Int64, available: Int64, locale: Locale) -> String {
        Format.localizedFormat("offline_footer_format", locale: locale, Int64(count),
                               byteText(used, locale: locale), byteText(available, locale: locale))
    }

    nonisolated static func byteText(_ bytes: Int64, locale: Locale) -> String {
        bytes.formatted(.byteCount(style: .file).locale(Format.numberLocale(locale)))
    }

    /// Free space the save could actually use — `volumeAvailableCapacityForImportantUsage`
    /// includes purgeable space iOS would clear for a user-initiated save. A read, not a mutation:
    /// the manager still owns every write/delete.
    /// Returns 0 when `resourceValues` throws — which in practice means `base` doesn't exist.
    /// That never happens for `AppContainer.offlineBase` in a running app: SwiftData creates its
    /// store there before any caller renders (a real coupling, named here). If that store ever
    /// moves, add an `NSHomeDirectory()` fallback; until then it's a
    /// fallback nothing can reach.
    ///
    /// `base` is required, with no default: a default would be a SECOND spelling of
    /// `AppContainer.offlineBase`, which documents itself as the ONE spelling of this directory.
    nonisolated static func availableBytes(base: URL) -> Int64 {
        let values = try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// The Saved footer's and Settings' Storage row's shared read. Both cache the capacity in
    /// `@State` off a `.task`, because their `body` re-runs on every persisted progress tick while
    /// a save is running and a stat of the volume twice a second is not free; both still need a
    /// real number on the FIRST frame, before that task lands, or the row renders
    /// "Zero KB available".
    nonisolated static func availableBytes(cached: Int64?, base: URL) -> Int64 {
        cached ?? availableBytes(base: base)
    }

    /// The Settings Storage row's value — "%@ used • %@ available" (no count; the Saved screen's
    /// footer carries that).
    static func storageValue(used: Int64, available: Int64, locale: Locale) -> String {
        Format.localizedFormat("settings_offline_storage_value", locale: locale,
                               byteText(used, locale: locale), byteText(available, locale: locale))
    }
}
