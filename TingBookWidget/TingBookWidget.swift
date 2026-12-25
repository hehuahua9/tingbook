import WidgetKit
import ActivityKit
import SwiftUI
import UIKit

// MARK: - 桌面小组件（只读显示 + 点开 App；播放控制走锁屏/灵动岛，避免扩展进程抢音频）
// 数据由主 App 通过 App Group 共享 UserDefaults 同步：
// 书名/章节名/集数/封面 URL/播放状态/进度/时长/更新时间。
// App Group 未授权（签名未勾选）时读不到数据，显示空状态，不崩溃。

private let appGroupId = "group.com.tingbook.app"

struct TingBookEntry: TimelineEntry {
    let date: Date
    var bookTitle: String = ""
    var chapterTitle: String = ""
    var episode: Int = 0
    var coverURL: String = ""
    var coverData: Data? = nil
    var playing: Bool = false
    var current: Double = 0
    var duration: Double = 0
    var hasRecord: Bool { !bookTitle.isEmpty }
}

struct TingBookProvider: TimelineProvider {
    func placeholder(in context: Context) -> TingBookEntry {
        TingBookEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (TingBookEntry) -> Void) {
        completion(readEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TingBookEntry>) -> Void) {
        var entry = readEntry()
        // 有封面 URL 时异步下载封面图再刷新时间线；失败就用占位图，不阻塞太久
        guard entry.hasRecord, let url = URL(string: entry.coverURL),
              url.scheme == "http" || url.scheme == "https" else {
            completion(Timeline(entries: [entry], policy: .never))
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data, UIImage(data: data) != nil {
                entry.coverData = data
            }
            completion(Timeline(entries: [entry], policy: .never))
        }.resume()
    }

    private func readEntry() -> TingBookEntry {
        guard let d = UserDefaults(suiteName: appGroupId) else {
            return TingBookEntry(date: Date())
        }
        return TingBookEntry(
            date: Date(),
            bookTitle: d.string(forKey: "widget.bookTitle") ?? "",
            chapterTitle: d.string(forKey: "widget.chapterTitle") ?? "",
            episode: d.integer(forKey: "widget.episode"),
            coverURL: d.string(forKey: "widget.coverURL") ?? "",
            coverData: nil,
            playing: d.bool(forKey: "widget.playing"),
            current: d.double(forKey: "widget.current"),
            duration: d.double(forKey: "widget.duration")
        )
    }
}

struct TingBookWidgetView: View {
    var entry: TingBookEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if entry.hasRecord {
                if family == .systemMedium {
                    mediumView
                } else {
                    smallView
                }
            } else {
                emptyView
            }
        }
        .containerBackground(for: .widget) {
            LinearGradient(colors: [Color(white: 0.16), Color(white: 0.05)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .widgetURL(URL(string: "tingbook://open"))
    }

    // MARK: 小号：封面 + 书名 + 集数/状态
    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                cover(size: 44)
                Spacer()
                Image(systemName: entry.playing ? "waveform" : "pause.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            Spacer(minLength: 0)
            Text(entry.bookTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
            Text(episodeText)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(1)
            progressBar
        }
    }

    // MARK: 中号：左封面，右书名/章节/进度/状态
    private var mediumView: some View {
        HStack(spacing: 14) {
            cover(size: 96)
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.bookTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(chapterText)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(2)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Image(systemName: entry.playing ? "play.fill" : "pause.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(entry.playing ? "播放中" : "已暂停")
                        .font(.system(size: 12))
                    if entry.duration > 0 {
                        Text("\(timeText(entry.current)) / \(timeText(entry.duration))")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                .foregroundStyle(.white.opacity(0.9))
                progressBar
            }
            Spacer(minLength: 0)
        }
    }

    private var emptyView: some View {
        VStack(spacing: 8) {
            Image(systemName: "headphones")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.white.opacity(0.85))
            Text("听书")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            Text("还没开始听")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func cover(size: CGFloat) -> some View {
        if let data = entry.coverData, let img = UIImage(data: data) {
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.16, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                .fill(Color.white.opacity(0.12))
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "headphones")
                        .font(.system(size: size * 0.42, weight: .light))
                        .foregroundStyle(.white.opacity(0.8))
                }
        }
    }

    @ViewBuilder
    private var progressBar: some View {
        if entry.duration > 0 {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.25))
                    Capsule().fill(Color.white.opacity(0.9))
                        .frame(width: geo.size.width * CGFloat(min(max(entry.current / entry.duration, 0), 1)))
                }
            }
            .frame(height: 4)
        }
    }

    private var episodeText: String {
        if entry.episode > 0 {
            return entry.playing ? "第 \(entry.episode) 集 · 播放中" : "第 \(entry.episode) 集 · 已暂停"
        }
        return entry.playing ? "播放中" : "已暂停"
    }

    private var chapterText: String {
        let ep = entry.episode > 0 ? "第 \(entry.episode) 集" : ""
        if ep.isEmpty { return entry.chapterTitle }
        if entry.chapterTitle.isEmpty || entry.chapterTitle.contains(ep) { return entry.chapterTitle.isEmpty ? ep : entry.chapterTitle }
        return "\(ep) · \(entry.chapterTitle)"
    }

    private func timeText(_ s: Double) -> String {
        let t = Int(max(0, s))
        if t >= 3600 { return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60) }
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

struct TingBookWidget: Widget {
    let kind: String = "TingBookWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: TingBookProvider()) { entry in
            TingBookWidgetView(entry: entry)
        }
        .configurationDisplayName("听书")
        .description("显示正在听的书和播放进度，点按打开听书。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

// MARK: - 实时活动（灵动岛 + 锁屏卡片）
// 证书重签后点系统「正在播放」灵动岛无法跳回 App；自有活动点按走
// widgetURL（tingbook://player）打开听书播放页。黑白灰配色，不用蓝色/紫色。
// 封面有 URL 异步加载，失败/无 URL 用耳机图标占位；进度播放时由系统按
// 起止时间自动推进，暂停时静态显示。

struct TingBookLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TingBookActivityAttributes.self) { context in
            // 锁屏卡片
            HStack(spacing: 12) {
                cover(context.state.coverURL, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(context.state.bookTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(chapterText(context.state))
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                    progress(context.state)
                }
                Spacer(minLength: 0)
                Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(14)
            .activityBackgroundTint(Color(white: 0.08))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(URL(string: "tingbook://player"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    cover(context.state.coverURL, size: 44)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.bookTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(chapterText(context.state))
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    progress(context.state)
                }
            } compactLeading: {
                cover(context.state.coverURL, size: 22)
            } compactTrailing: {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            } minimal: {
                Image(systemName: context.state.isPlaying ? "waveform" : "headphones")
                    .foregroundStyle(.white)
            }
            .widgetURL(URL(string: "tingbook://player"))
            .keylineTint(.white)
        }
    }

    @ViewBuilder
    private func cover(_ urlString: String, size: CGFloat) -> some View {
        if let url = URL(string: urlString),
           url.scheme == "http" || url.scheme == "https" {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    coverPlaceholder(size: size)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
        } else {
            coverPlaceholder(size: size)
        }
    }

    private func coverPlaceholder(size: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            .fill(Color.white.opacity(0.14))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "headphones")
                    .font(.system(size: size * 0.44, weight: .light))
                    .foregroundStyle(.white.opacity(0.85))
            }
    }

    @ViewBuilder
    private func progress(_ state: TingBookActivityAttributes.ContentState) -> some View {
        if state.isPlaying, let start = state.startDate, let end = state.endDate, end > start {
            // 系统按起止时间自动走进度，App 不需要每秒更新活动
            ProgressView(timerInterval: start...end, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.linear)
            .tint(.white)
        } else if state.duration > 0 {
            ProgressView(value: min(max(state.current, 0), state.duration),
                         total: state.duration)
                .progressViewStyle(.linear)
                .tint(.white)
        }
    }

    private func chapterText(_ state: TingBookActivityAttributes.ContentState) -> String {
        let ep = state.episode > 0 ? "第 \(state.episode) 集" : ""
        if ep.isEmpty { return state.chapterTitle }
        if state.chapterTitle.isEmpty { return ep }
        if state.chapterTitle.contains(ep) { return state.chapterTitle }
        return "\(ep) · \(state.chapterTitle)"
    }
}

@main
struct TingBookWidgetBundle: WidgetBundle {
    var body: some Widget {
        TingBookWidget()
        TingBookLiveActivity()
    }
}
