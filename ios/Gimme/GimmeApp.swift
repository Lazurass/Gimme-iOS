import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Touch the shared manager so the background session exists and can
        // receive events even when iOS relaunches us just for a download.
        _ = DownloadManager.shared
        // Resume location keep-alive if it was left on (no prompt on
        // launch) — deferred so location setup never blocks first frame.
        DispatchQueue.main.async {
            _ = KeepAliveManager.shared
        }
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        DownloadManager.shared.backgroundCompletionHandler = completionHandler
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .badge])
    }
}

@main
struct GimmeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // No @StateObject managers here: subscribing at App level
    // re-evaluated the whole scene on every progress publish.
    init() {
        URLCache.shared = URLCache(memoryCapacity: 32 * 1024 * 1024,
                                   diskCapacity: 128 * 1024 * 1024)
    }
    @AppStorage("gimmeAppearanceV2") private var appearanceRaw = GimmeAppearance.liquidGlass.rawValue
    @AppStorage("gimmeAppColor") private var appColorRaw = GimmeAppColor.purple.rawValue
    @AppStorage("gimmeColorScheme") private var colorSchemeRaw = "system"
    @AppStorage("gimmeTheme") private var themeRaw = GimmeTheme.none.rawValue

    private var appearance: GimmeAppearance {
        GimmeAppearance(rawValue: appearanceRaw) ?? .liquidGlass
    }

    private var accent: Color {
        if let themed = (GimmeTheme(rawValue: themeRaw) ?? .none).accent {
            return themed
        }
        return (GimmeAppColor(rawValue: appColorRaw) ?? .purple).color
    }

    /// Style picker = surface style; segmented control = color scheme.
    /// Dark/Light styles force their scheme; Liquid Glass/Purple follow
    /// the segmented choice (System = follow iOS).
    private var effectiveColorScheme: ColorScheme? {
        if (GimmeTheme(rawValue: themeRaw) ?? .none) != .none { return .dark }
        switch appearance {
        case .dark: return .dark
        case .light: return .light
        case .liquidGlass, .purple:
            switch colorSchemeRaw {
            case "dark": return .dark
            case "light": return .light
            default: return nil
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(DownloadManager.shared)
                .environmentObject(TorrentManager.shared)
                .environment(\.gimmeAccent, accent)
                .environment(\.gimmeAppearance, (GimmeTheme(rawValue: themeRaw) ?? .none) == .none ? appearance : .dark)
                .environment(\.gimmeTheme, GimmeTheme(rawValue: themeRaw) ?? .none)
                .preferredColorScheme(effectiveColorScheme)
                .tint(accent)
                .fontDesign((GimmeTheme(rawValue: themeRaw) ?? .none).fontDesign)
        }
    }
}
