import ActivityKit
import Foundation

/// Live Activity describing Gimme's active downloads in aggregate.
/// Compiled into both the app (starts/updates it) and the GimmeWidgets
/// extension (renders Lock Screen + Dynamic Island).
struct GimmeActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// 0...1 aggregate progress; negative means unknown total size.
        var progress: Double
        var speedText: String
        /// e.g. "120 MB of 716 MB"
        var detailText: String
        /// e.g. "Downloading" / "Done"
        var stateText: String
    }

    /// Single filename, or "3 downloads" when several are active.
    var title: String
}
