import Foundation

enum LaunchArguments {
    /// Test hooks (`-fitrah-*`). Compiled to an empty list in Release so no flag can reach a
    /// shipped binary -- every hook site reads this, never `ProcessInfo` directly.
    static var debug: [String] {
        #if DEBUG
        ProcessInfo.processInfo.arguments
        #else
        []
        #endif
    }

    /// Xcode's host process for the unit tests (`FitrahTubeTests`), never an app a UI test launches: Xcode sets this
    /// variable for the bundle it injects. A test plan's arguments do not reach that process. Always false in Release.
    static var isUnitTestHost: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #else
        false
        #endif
    }

    /// The value following `flag` in `debug`, or nil when the flag is absent or last.
    static func value(after flag: String) -> String? {
        let args = debug
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }
}
