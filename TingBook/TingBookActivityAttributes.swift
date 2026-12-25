import ActivityKit
import Foundation

// MARK: - 实时活动（Live Activity）共享定义
// 主 App 与小组件扩展共用同一份文件（project.yml 两个 target 的 sources 都包含），
// 保证 ActivityAttributes 类型名与 ContentState 字段两边完全一致，避免重复定义。
// 证书重签后点系统灵动岛「正在播放」无法跳回 App，自有实时活动点按走
// widgetURL（tingbook://player）打开听书，不依赖系统 Now Playing 的跳转。

struct TingBookActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var bookTitle: String
        var chapterTitle: String
        var episode: Int
        var coverURL: String
        var isPlaying: Bool
        /// 当前进度秒数（暂停时静态显示；播放时配合起止时间让系统自动走进度）
        var current: Double
        var duration: Double
        /// 播放时的进度时间区间（已按倍速折算）：系统按此自动推进进度条，
        /// 不需要 App 每秒 update。暂停时为 nil，显示静态进度。
        var startDate: Date?
        var endDate: Date?
    }
}
