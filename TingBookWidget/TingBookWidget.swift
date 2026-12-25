import WidgetKit
import ActivityKit
import SwiftUI
import UIKit
import AppIntents

// MARK: - 桌面/锁屏小组件（显示 + 播放/暂停/下一集按钮 + 点开 App）
// 按钮走 AudioPlaybackIntent（TogglePlayIntent/NextEpisodeIntent，共享文件
// TingBookIntents.swift），系统在主 App 进程后台执行，不打开 App、
// 扩展进程不抢音频。
// 数据由主 App 通过 App Group 共享 UserDefaults 同步：
// 书名/章节名/集数/封面 URL/播放状态/进度/时长/更新时间。
// App Group 未授权（重签扩展拿不到权限）时共享数据读空，兜底读当前
// 实时活动 content.state 显示；无实时活动时显示空状态，不崩溃。

private let appGroupId = "group.8b9a62a8a6a3b04f.1"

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
    var startDate: Date? = nil // 播放时按倍速折算的起止时间，进度由系统自动推进
    var endDate: Date? = nil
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
        // 封面优先读 App Group 缓存文件（主 App 同步时已下载），不联网；
        // 缓存没有/对不上当前封面 URL 时才异步下载并回写缓存，失败用占位图。
        if entry.coverData != nil {
            completion(Timeline(entries: [entry], policy: .never))
            return
        }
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
                if let file = Self.coverCacheURL() {
                    try? data.write(to: file, options: .atomic)
                    UserDefaults(suiteName: appGroupId)?.set(entry.coverURL, forKey: "widget.coverFileURL")
                }
            }
            completion(Timeline(entries: [entry], policy: .never))
        }.resume()
    }

    static func coverCacheURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId)?
            .appendingPathComponent("widget-cover.img")
    }

    private func readEntry() -> TingBookEntry {
        // 兜底：LCSign 重签后扩展可能拿不到 App Group 权限，共享数据读空；
        // 此时改读当前实时活动的 content.state（系统代管，不依赖 App Group），
        // 桌面/锁屏小组件共用此入口，自动同样兜底。实时活动关闭/无活动时
        // 保持空状态。封面走 entry.coverURL 原有网络加载逻辑。
        func liveActivityEntry() -> TingBookEntry? {
            guard let state = Activity<TingBookActivityAttributes>.activities.first?.content.state,
                  !state.bookTitle.isEmpty else { return nil }
            return TingBookEntry(
                date: Date(),
                bookTitle: state.bookTitle,
                chapterTitle: state.chapterTitle,
                episode: state.episode,
                coverURL: state.coverURL,
                coverData: nil,
                playing: state.isPlaying,
                current: state.current,
                duration: state.duration,
                startDate: state.startDate,
                endDate: state.endDate
            )
        }
        guard let d = UserDefaults(suiteName: appGroupId) else {
            return liveActivityEntry() ?? TingBookEntry(date: Date())
        }
        if (d.string(forKey: "widget.bookTitle") ?? "").isEmpty,
           let fallback = liveActivityEntry() {
            return fallback
        }
        let coverURL = d.string(forKey: "widget.coverURL") ?? ""
        var coverData: Data? = nil
        if d.string(forKey: "widget.coverFileURL") == coverURL, !coverURL.isEmpty,
           let file = Self.coverCacheURL() {
            coverData = try? Data(contentsOf: file)
        }
        let startAt = d.double(forKey: "widget.startAt")
        let endAt = d.double(forKey: "widget.endAt")
        return TingBookEntry(
            date: Date(),
            bookTitle: d.string(forKey: "widget.bookTitle") ?? "",
            chapterTitle: d.string(forKey: "widget.chapterTitle") ?? "",
            episode: d.integer(forKey: "widget.episode"),
            coverURL: coverURL,
            coverData: coverData,
            playing: d.bool(forKey: "widget.playing"),
            current: d.double(forKey: "widget.current"),
            duration: d.double(forKey: "widget.duration"),
            startDate: startAt > 0 ? Date(timeIntervalSince1970: startAt) : nil,
            endDate: endAt > startAt ? Date(timeIntervalSince1970: endAt) : nil
        )
    }
}

struct TingBookWidgetView: View {
    var entry: TingBookEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryRectangular: rectangularView
            case .accessoryCircular: circularView
            case .accessoryInline: inlineView
            default:
                if entry.hasRecord {
                    if family == .systemMedium { mediumView } else { smallView }
                } else {
                    emptyView
                }
            }
        }
        .containerBackground(for: .widget) {
            if family == .accessoryRectangular || family == .accessoryCircular
                || family == .accessoryInline {
                AccessoryWidgetBackground()
            } else if let data = entry.coverData, let img = UIImage(data: data) {
                // 封面模糊背景 + 深色罩，照播放页风格（黑白灰）
                ZStack {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 22)
                        .scaleEffect(1.25)
                    Color.black.opacity(0.55)
                }
            } else {
                LinearGradient(colors: [Color(white: 0.16), Color(white: 0.05)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .widgetURL(URL(string: "tingbook://open"))
    }

    // MARK: 小号：封面 + 书名 + 集数/状态
    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                cover(size: 44)
                Spacer()
                toggleButton(size: 34, icon: 15)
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
                HStack(spacing: 10) {
                    toggleButton(size: 36, icon: 16)
                    Button(intent: NextEpisodeIntent()) {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    if entry.duration > 0 {
                        Text("\(timeText(entry.current)) / \(timeText(entry.duration))")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer(minLength: 0)
                }
                progressBar
            }
            Spacer(minLength: 0)
        }
    }

    /// 播放/暂停按钮（AudioPlaybackIntent，主 App 后台执行不打开 App）
    private func toggleButton(size: CGFloat, icon: CGFloat) -> some View {
        Button(intent: TogglePlayIntent()) {
            Image(systemName: entry.playing ? "pause.fill" : "play.fill")
                .font(.system(size: icon, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.white.opacity(0.2)))
        }
        .buttonStyle(.plain)
    }

    // MARK: 锁屏矩形：书名/集数/进度 + 暂停按钮
    private var rectangularView: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.hasRecord ? entry.bookTitle : "听书")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(entry.hasRecord ? chapterText : "还没开始听")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if entry.hasRecord { progressBar }
            }
            Spacer(minLength: 0)
            if entry.hasRecord {
                Button(intent: TogglePlayIntent()) {
                    Image(systemName: entry.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: 锁屏圆形：进度环 + 播放/暂停按钮
    private var circularView: some View {
        ZStack {
            if entry.duration > 0 {
                Gauge(value: min(max(entry.current, 0), entry.duration),
                      in: 0...entry.duration) { EmptyView() }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(.white)
            } else {
                Circle().stroke(Color.white.opacity(0.3), lineWidth: 3)
            }
            if entry.hasRecord {
                Button(intent: TogglePlayIntent()) {
                    Image(systemName: entry.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
            } else {
                Image(systemName: "headphones")
                    .font(.system(size: 15))
            }
        }
    }

    // MARK: 锁屏单行：状态 + 集数 + 书名
    private var inlineView: some View {
        Text(entry.hasRecord
             ? "\(entry.playing ? "播放中" : "已暂停") · \(chapterText) · \(entry.bookTitle)"
             : "听书 · 还没开始听")
            .lineLimit(1)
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
        if entry.playing, let start = entry.startDate, let end = entry.endDate, end > start {
            // 播放时系统按起止时间（已按倍速折算）自动推进，不等下次同步
            ProgressView(timerInterval: start...end, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.linear)
            .tint(.white)
        } else if entry.duration > 0 {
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
        .description("显示正在听的书和进度，可直接播放/暂停、下一集，点按打开听书。")
        .supportedFamilies([.systemSmall, .systemMedium,
                            .accessoryRectangular, .accessoryCircular, .accessoryInline])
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
                Button(intent: TogglePlayIntent()) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.white.opacity(0.18)))
                }
                .buttonStyle(.plain)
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
