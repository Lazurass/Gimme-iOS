import SwiftUI
import UserNotifications

/// First launch: welcome, then pick a folder and allow notifications.
struct SetupView: View {
    let onDone: () -> Void

    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager
    @State private var showingSetup = false
    @State private var appeared = false
    @State private var showingFolderPicker = false
    @State private var notificationStatus = "Allow"
    @State private var folderError = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                Spacer()
                if showingSetup {
                    setup.transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                    welcome
                        .opacity(appeared ? 1 : 0)
                        .offset(y: appeared ? 0 : 20)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                Spacer()
                Button {
                    if showingSetup {
                        onDone()
                    } else {
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { showingSetup = true }
                    }
                } label: {
                    Text(showingSetup ? "Done" : "Get started")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(accent, in: Capsule())
                }
                .buttonStyle(PressStyle())
            }
            .foregroundStyle(.white)
            .padding(24)
            .frame(maxWidth: 500)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.6)) { appeared = true }
        }
        .sheet(isPresented: $showingFolderPicker) {
            FolderPicker { url in
                if !manager.setCustomFolder(url) { folderError = true }
            }
            .ignoresSafeArea()
        }
        .alert("Couldn't use that folder", isPresented: $folderError) {
            Button("OK", role: .cancel) {}
        }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image("GimmeLogo").resizable().scaledToFit().frame(width: 120, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 28))
            Text("Gimme").font(.system(size: 38, weight: .bold))
            Text("Catch it. Keep it.").foregroundStyle(.white.opacity(0.6))
        }
    }

    private var setup: some View {
        VStack(spacing: 14) {
            Text("Quick setup").font(.title.weight(.bold)).padding(.bottom, 10)
            row("folder.fill", "Save to", manager.customFolderName ?? "Gimme Downloads", "Change") {
                showingFolderPicker = true
            }
            row("bell.fill", "Notifications", "Know when a file is done", notificationStatus) {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    DispatchQueue.main.async { notificationStatus = granted ? "On" : "Off" }
                }
            }
        }
    }

    private func row(_ icon: String, _ title: String, _ detail: String,
                     _ button: String, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(accent).frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer()
            Button(button, action: action).buttonStyle(.bordered).tint(accent)
        }
        .padding(16)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
    }
}
