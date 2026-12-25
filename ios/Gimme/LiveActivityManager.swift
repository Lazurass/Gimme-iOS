import ActivityKit
import Foundation

/// Starts/updates/ends the single aggregate download Live Activity.
/// All calls on main queue; updates throttled to ~2s.
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    private var activity: Activity<GimmeActivityAttributes>?
    private var lastUpdate = Date.distantPast
    private var lastTitle: String?

    private init() {}

    /// Call whenever download state/progress changes. Pass nil state to end.
    func refresh(title: String?, state: GimmeActivityAttributes.ContentState?) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let title, let state else {
            end()
            return
        }
        // Title is an immutable attribute; restart if it changed (e.g. a
        // second download joined and title became "2 downloads").
        if activity != nil, lastTitle != title {
            end()
        }
        if let activity {
            let now = Date()
            guard now.timeIntervalSince(lastUpdate) >= 2 else { return }
            lastUpdate = now
            Task {
                await activity.update(ActivityContent(state: state, staleDate: nil))
            }
        } else {
            do {
                activity = try Activity.request(
                    attributes: GimmeActivityAttributes(title: title),
                    content: ActivityContent(state: state, staleDate: nil),
                    pushType: nil
                )
                lastTitle = title
                lastUpdate = Date()
            } catch {
                // Live Activities unavailable (disabled / sideload limits):
                // downloads themselves are unaffected.
                activity = nil
            }
        }
    }

    func end(finalState: GimmeActivityAttributes.ContentState? = nil) {
        guard let activity else { return }
        self.activity = nil
        lastTitle = nil
        Task {
            if let finalState {
                await activity.end(ActivityContent(state: finalState, staleDate: nil),
                                   dismissalPolicy: .after(Date().addingTimeInterval(4)))
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
