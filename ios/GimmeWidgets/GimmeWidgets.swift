import ActivityKit
import SwiftUI
import WidgetKit

private let gimmePurple = Color(red: 0x7C / 255.0, green: 0x3A / 255.0, blue: 0xED / 255.0)

@main
struct GimmeWidgets: WidgetBundle {
    var body: some Widget {
        GimmeLiveActivity()
        GimmeDownloadWidget()
    }
}

struct GimmeLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GimmeActivityAttributes.self) { context in
            // Lock Screen / banner presentation.
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(gimmePurple)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(context.attributes.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(percentText(context.state.progress))
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(gimmePurple)
                    }
                    if context.state.progress >= 0 {
                        ProgressView(value: context.state.progress)
                            .tint(gimmePurple)
                    }
                    Text(subtitle(context.state))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(14)
            .activityBackgroundTint(Color.black.opacity(0.85))
            .activitySystemActionForegroundColor(gimmePurple)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.title3)
                        .foregroundStyle(gimmePurple)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(percentText(context.state.progress))
                        .font(.headline)
                        .foregroundStyle(gimmePurple)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 4) {
                        if context.state.progress >= 0 {
                            ProgressView(value: context.state.progress)
                                .tint(gimmePurple)
                        }
                        Text(subtitle(context.state))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(gimmePurple)
            } compactTrailing: {
                Text(percentText(context.state.progress))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(gimmePurple)
            } minimal: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(gimmePurple)
            }
            .keylineTint(gimmePurple)
        }
    }

    private func percentText(_ progress: Double) -> String {
        progress >= 0 ? "\(Int(progress * 100))%" : "…"
    }

    private func subtitle(_ state: GimmeActivityAttributes.ContentState) -> String {
        var parts = [state.stateText]
        if !state.detailText.isEmpty { parts.append(state.detailText) }
        if !state.speedText.isEmpty { parts.append(state.speedText) }
        return parts.joined(separator: " · ")
    }
}


struct GimmeDownloadWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "GimmeDownloadWidget", provider: GimmeWidgetProvider()) { _ in
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").font(.largeTitle).foregroundStyle(gimmePurple)
                Text("Download clipboard link").font(.headline).multilineTextAlignment(.center)
                Text("Tap to grab the copied link").font(.caption).foregroundStyle(.secondary)
            }
            .padding()
            .widgetURL(URL(string: "gimme://clipboard"))
            .containerBackground(Color.black, for: .widget)
        }
        .configurationDisplayName("Gimme Download")
        .description("Download the link on your clipboard.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
struct GimmeWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> SimpleEntry { SimpleEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (SimpleEntry) -> Void) { completion(SimpleEntry(date: Date())) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<SimpleEntry>) -> Void) {
        completion(Timeline(entries: [SimpleEntry(date: Date())], policy: .never))
    }
}
struct SimpleEntry: TimelineEntry { let date: Date }
