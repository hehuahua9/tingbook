import AppIntents
import Foundation

// MARK: - 小组件 / 实时活动播放控制意图（主 App 与小组件扩展共享此文件）
//
// TogglePlayIntent / NextEpisodeIntent 是 AudioPlaybackIntent：
// 系统会在主 App 进程里后台执行 perform（不打开 App 界面），
// 因此主 App 被挂起/被杀后点小组件按钮也能唤醒主 App 暂停/续播/切集，
// 音频会话始终归主 App，不会出现扩展进程抢音频的问题。
// 小组件扩展只负责构造意图（Button(intent:)），perform 里的闭包由主 App
// 启动时（TingBookApp.init）注册到 TingBookIntentHandler；扩展进程里闭包为空，
// 但 perform 不在扩展进程执行，所以不受影响。

/// 主 App 注册的播放控制闭包（仅主 App 进程内有效）
enum TingBookIntentHandler {
    @MainActor static var togglePlay: (() -> Void)?
    @MainActor static var nextEpisode: (() -> Void)?
}

struct TogglePlayIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "播放/暂停"
    static var description = IntentDescription("暂停或继续播放听书。")

    func perform() async throws -> some IntentResult {
        await MainActor.run { TingBookIntentHandler.togglePlay?() }
        return .result()
    }
}

struct NextEpisodeIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "下一集"
    static var description = IntentDescription("切到下一集播放。")

    func perform() async throws -> some IntentResult {
        await MainActor.run { TingBookIntentHandler.nextEpisode?() }
        return .result()
    }
}
