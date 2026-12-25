import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import UniformTypeIdentifiers
import PhotosUI
import ImageIO

@main struct TingBookApp: App { var body: some Scene { WindowGroup { RootView() } } }

// MARK: - Models

struct Book: Identifiable, Hashable, Codable {
    let id: String
    let title: String
    let cover: String
    let author: String
    var count: Int = 0
    enum CodingKeys: String, CodingKey { case id, title, cover, author, count }
    init(id: String, title: String, cover: String, author: String, count: Int = 0) {
        self.id = id; self.title = title; self.cover = cover; self.author = author; self.count = count
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
    }
}
struct Chapter: Identifiable, Hashable { let id: Int; let title: String; var duration: Double = 0; var guid: String = "" }
struct HistoryItem: Identifiable, Codable {
    var id: String { book.id }
    let book: Book
    let chapterId: Int
    let chapterTitle: String
    let date: Date
}

func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

// MARK: - API helpers

/// 支持的源类型。App 不自带源：只有导入并识别为听友FM源或悦听吧源后，
/// 搜索/推荐/章节/播放才生效；未导入或导入其他源一律不请求接口。
enum SourceKind { case none, tingyou, yuetingba }
func sourceKind(of content: String) -> SourceKind {
    let lower = content.lowercased()
    if lower.contains("yuetingba") || lower.contains("docs-listen") || content.contains("悦听吧") {
        return .yuetingba
    }
    if lower.contains("tingyoufm") || lower.contains("tingyou.fm")
        || lower.contains("listening-api") || content.contains("听友") {
        return .tingyou
    }
    return .none
}
func isSupportedSourceContent(_ content: String) -> Bool { sourceKind(of: content) != .none }
/// 当前已导入源类型（读持久化内容，重启后仍有效）
func currentSourceKind() -> SourceKind {
    sourceKind(of: UserDefaults.standard.string(forKey: "sourceContent") ?? "")
}
/// 当前已导入源是否已生效
func sourceIsActive() -> Bool { currentSourceKind() != .none }

/// 书源列表条目：可导入多个源并存，点选任意一个切换为当前生效源。
struct SourceItem: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var content: String
    var importedAt: Date
    var kind: SourceKind { sourceKind(of: content) }
    var kindLabel: String {
        switch kind {
        case .tingyou: return "听友FM"
        case .yuetingba: return "悦听吧"
        case .none: return "暂不支持"
        }
    }
}

// MARK: - 悦听吧（yuetingba.cn）解析
// 搜索/榜单/详情均为服务端渲染 HTML；播放走 /api/app/docs-listen/{章节GUID}/audio-url，
// 返回纯文本签名 mp3 直链（约 10 分钟过期，每次播放现请求，不缓存直链）。无需登录。
func yuetingbaRequest(_ urlString: String) -> URLRequest? {
    guard let url = URL(string: urlString) else { return nil }
    var req = URLRequest(url: url)
    req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
    req.setValue("http://yuetingba.cn/", forHTTPHeaderField: "Referer")
    req.setValue("web", forHTTPHeaderField: "X-Ytb-Device")
    return req
}
func decodeHTMLEntities(_ text: String) -> String {
    text.replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&nbsp;", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
/// 返回每条匹配的捕获组数组（第 0 组为整段匹配）
func regexGroups(_ pattern: String, _ text: String) -> [[String]] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
        (0..<m.numberOfRanges).map { i in
            m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i))
        }
    }
}
func firstGroup(_ pattern: String, _ text: String) -> String {
    regexGroups(pattern, text).first?.dropFirst().first ?? ""
}
/// 解析悦听吧搜索/榜单页的书单 HTML。书籍 id 用 "ytb:{GUID}" 与听友FM 数字 id 区分，
/// 避免两个源的书架/历史/下载互相串扰。
func parseYuetingbaBooks(_ html: String) -> [Book] {
    let chunks = html.components(separatedBy: "box-list-item")
    let parts = chunks.count > 1 ? Array(chunks.dropFirst()) : [html]
    var seen = Set<String>()
    var books: [Book] = []
    for part in parts {
        let guid = firstGroup(#"/book/detail/([0-9a-f]{8}-[0-9a-f-]{27})"#, part)
        guard !guid.isEmpty, !seen.contains(guid) else { continue }
        var title = decodeHTMLEntities(firstGroup(#"text-title[^>]*>([^<]+)</a>"#, part))
        if title.isEmpty {
            let alt = decodeHTMLEntities(firstGroup(#"<img[^>]+alt=["']([^"']+)["']"#, part))
            title = decodeHTMLEntities(firstGroup("《([^》]+)》", alt))
        }
        guard !title.isEmpty else { continue }
        seen.insert(guid)
        let cover = decodeHTMLEntities(firstGroup(#"<img[^>]+src=["']([^"']+)["']"#, part))
        var author = decodeHTMLEntities(firstGroup(#"作者：\s*(?:<[^>]+>)?([^<]+)"#, part))
        if author.isEmpty {
            author = decodeHTMLEntities(firstGroup(#"演播：\s*(?:<[^>]+>)?([^<]+)"#, part))
        }
        let count = Int(firstGroup(#"集数：\s*(\d+)"#, part)) ?? 0
        books.append(Book(id: "ytb:" + guid, title: title, cover: cover, author: author, count: count))
    }
    if books.count > 1 { return books }
    // 榜单/分类页若不是 box-list-item 结构：按详情链接全局兜底解析（封面链接 + 标题链接合并）
    var byGuid: [String: Book] = [:]
    var order: [String] = []
    let links = regexGroups(#"<a[^>]+href=["'][^"']*/book/detail/([0-9a-f]{8}-[0-9a-f-]{27})/0["'][^>]*>(.*?)</a>"#, html)
    for link in links where link.count >= 3 {
        let guid = link[1]
        let inner = link[2]
        let cover = decodeHTMLEntities(firstGroup(#"<img[^>]+src=["']([^"']+)["']"#, inner))
        let alt = decodeHTMLEntities(firstGroup(#"<img[^>]+alt=["']([^"']+)["']"#, inner))
        var title = decodeHTMLEntities(inner.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
        if title.isEmpty { title = decodeHTMLEntities(firstGroup("《([^》]+)》", alt)) }
        let author = decodeHTMLEntities(firstGroup(#"作者([^\-—]+)"#, alt))
        if let old = byGuid[guid] {
            byGuid[guid] = Book(id: old.id,
                                title: old.title.isEmpty ? title : old.title,
                                cover: old.cover.isEmpty ? cover : old.cover,
                                author: old.author.isEmpty ? author : old.author,
                                count: old.count)
        } else if !title.isEmpty || !cover.isEmpty {
            byGuid[guid] = Book(id: "ytb:" + guid, title: title, cover: cover, author: author, count: 0)
            order.append(guid)
        }
    }
    let fallback = order.compactMap { byGuid[$0] }.filter { !$0.title.isEmpty }
    return fallback.count > books.count ? fallback : books
}
func fetchYuetingbaBooks(_ urlString: String) async -> [Book]? {
    guard let req = yuetingbaRequest(urlString),
          let (data, _) = try? await URLSession.shared.data(for: req),
          let html = String(data: data, encoding: .utf8) else { return nil }
    return parseYuetingbaBooks(html)
}

func apiRequest(_ path: String) -> URLRequest {
    var req = URLRequest(url: URL(string: "https://tingyoufm.com" + path)!)
    req.setValue("https://tingyoufm.com/", forHTTPHeaderField: "Referer")
    return req
}
func parseBooks(_ list: [[String: Any]]) -> [Book] {
    list.map { item in
        Book(id: "\(item["id"] ?? "")",
             title: item["title"] as? String ?? "",
             cover: item["cover_url"] as? String ?? "",
             author: (item["teller"] as? String) ?? (item["author"] as? String ?? ""),
             count: item["count"] as? Int ?? 0)
    }.filter { !$0.id.isEmpty && !$0.title.isEmpty }
}
func fetchChapters(_ bookId: String) async -> [Chapter] {
    guard sourceIsActive() else { return [] } // 未导入源不请求接口
    if currentSourceKind() == .yuetingba {
        // 悦听吧：详情页每页 200 集，路径尾数是起始偏移量（/0、/200、/400…）
        guard bookId.hasPrefix("ytb:") else { return [] } // 不是悦听吧的书（切源后旧书架）
        let guid = String(bookId.dropFirst(4))
        var all: [Chapter] = []
        var seen = Set<String>()
        var offset = 0
        while offset <= 10000 {
            guard let req = yuetingbaRequest("http://yuetingba.cn/book/detail/\(guid)/\(offset)"),
                  let (data, _) = try? await URLSession.shared.data(for: req),
                  let html = String(data: data, encoding: .utf8) else { break }
            let links = regexGroups(#"href=["'](?:https?://yuetingba\.cn)?/book/ting/([0-9a-f]{8}-[0-9a-f-]{27})["'][^>]*>([^<]{1,80})</a>"#, html)
            var added = 0
            for link in links where link.count >= 3 {
                let cg = link[1]
                let title = decodeHTMLEntities(link[2])
                guard !title.isEmpty, !seen.contains(cg) else { continue }
                seen.insert(cg)
                all.append(Chapter(id: all.count + 1, title: title, guid: cg))
                added += 1
            }
            if added == 0 || added < 200 { break }
            offset += 200
        }
        return all
    }
    guard !bookId.hasPrefix("ytb:") else { return [] } // 悦听吧的书需切回悦听吧源
    let req = apiRequest("/listening-api/chapters/\(bookId)")
    guard let (data, _) = try? await URLSession.shared.data(for: req),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = obj["chapters"] as? [[String: Any]] else { return [] }
    return list.map { Chapter(id: $0["index"] as? Int ?? 0, title: $0["title"] as? String ?? "", duration: ($0["duration"] as? NSNumber)?.doubleValue ?? 0) }
}
func fetchPlayURL(bookId: String, chapterId: Int, chapterGuid: String = "") async -> String? {
    guard sourceIsActive() else { return nil } // 未导入源不请求接口
    if currentSourceKind() == .yuetingba {
        // 悦听吧：按章节 GUID 现请求签名直链（约 10 分钟过期，勿缓存）
        var guid = chapterGuid
        if guid.isEmpty {
            guid = await fetchChapters(bookId).first(where: { $0.id == chapterId })?.guid ?? ""
        }
        guard !guid.isEmpty,
              let req = yuetingbaRequest("http://yuetingba.cn/api/app/docs-listen/\(guid)/audio-url"),
              let (data, _) = try? await URLSession.shared.data(for: req),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let url = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.hasPrefix("http") ? url : nil
    }
    guard !bookId.hasPrefix("ytb:") else { return nil }
    var req = apiRequest("/listening-api/play")
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["album_id": bookId, "chapter_idx": chapterId, "type": ""])
    guard let (data, _) = try? await URLSession.shared.data(for: req),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return obj["play_url"] as? String
}
func documentsDir() -> URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
}
func localFileURL(bookId: String, chapterId: Int) -> URL {
    let safe = bookId.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_")
    return documentsDir().appendingPathComponent("\(safe)-\(chapterId).m4a")
}

// MARK: - Cover image cache / downsampling / dominant color

/// 封面图缓存 + 降采样：列表小图只解码小尺寸，避免大图反复解码卡顿
final class CoverImageLoader {
    static let shared = CoverImageLoader()
    private let cache = NSCache<NSString, UIImage>()
    func cached(_ urlString: String, maxPixel: Int) -> UIImage? {
        cache.object(forKey: "\(urlString)#\(maxPixel)" as NSString)
    }
    func image(_ urlString: String, maxPixel: Int) async -> UIImage? {
        if let hit = cached(urlString, maxPixel: maxPixel) { return hit }
        guard let url = URL(string: urlString), !urlString.isEmpty,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let img = Self.downsample(data, maxPixel: maxPixel) else { return nil }
        cache.setObject(img, forKey: "\(urlString)#\(maxPixel)" as NSString)
        return img
    }
    static func downsample(_ data: Data, maxPixel: Int) -> UIImage? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, opts) else { return UIImage(data: data) }
        let thumbOpts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                         kCGImageSourceShouldCacheImmediately: true,
                         kCGImageSourceCreateThumbnailWithTransform: true,
                         kCGImageSourceThumbnailMaxPixelSize: maxPixel] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts) else { return UIImage(data: data) }
        return UIImage(cgImage: cg)
    }
}

struct CoverImage: View {
    let url: String
    var maxPixel: Int = 200
    @State var image: UIImage?
    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.gray.opacity(0.3)
            }
        }
        .task(id: "\(url)#\(maxPixel)") {
            if let hit = CoverImageLoader.shared.cached(url, maxPixel: maxPixel) { image = hit; return }
            image = await CoverImageLoader.shared.image(url, maxPixel: maxPixel)
        }
    }
}

struct CoverRGB: Equatable { var r: Double; var g: Double; var b: Double }

/// 从封面提取主色：缩到 48x48 后按颜色分桶，饱和度加权选最突出的一桶
func extractDominantColor(from image: UIImage) -> CoverRGB? {
    let size = CGSize(width: 48, height: 48)
    let renderer = UIGraphicsImageRenderer(size: size)
    let small = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    guard let cg = small.cgImage,
          let data = cg.dataProvider?.data,
          let bytes = CFDataGetBytePtr(data) else { return nil }
    let bpp = cg.bitsPerPixel / 8
    guard bpp >= 3 else { return nil }
    let total = cg.width * cg.height
    var buckets: [Int: (count: Int, r: Int, g: Int, b: Int, sat: Int)] = [:]
    for i in 0..<total {
        let o = i * bpp
        let r = Int(bytes[o]), g = Int(bytes[o + 1]), b = Int(bytes[o + 2])
        if bpp >= 4 && bytes[o + 3] < 128 { continue }
        let mx = max(r, g, b), mn = min(r, g, b)
        if mx < 24 || mn > 235 { continue } // 跳过近黑/近白
        let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
        var e = buckets[key] ?? (0, 0, 0, 0, 0)
        e.count += 1; e.r += r; e.g += g; e.b += b; e.sat += (mx - mn)
        buckets[key] = e
    }
    guard let best = buckets.values.max(by: {
        Double($0.count) * (0.4 + Double($0.sat) / Double(max($0.count, 1)) / 255.0)
            < Double($1.count) * (0.4 + Double($1.sat) / Double(max($1.count, 1)) / 255.0)
    }) else { return nil }
    let n = Double(best.count)
    var rgb = CoverRGB(r: Double(best.r) / n / 255, g: Double(best.g) / n / 255, b: Double(best.b) / n / 255)
    // 压暗到适合做背景：最亮通道不超过 0.55
    let mx = max(rgb.r, rgb.g, rgb.b)
    if mx > 0.55 { let s = 0.55 / mx; rgb.r *= s; rgb.g *= s; rgb.b *= s }
    return rgb
}

// MARK: - Store

final class Store: ObservableObject {
    @Published var shelf: [Book] = [] { didSet { save(shelf, "shelf") } }
    @Published var history: [HistoryItem] = [] { didSet { save(history, "history") } }
    @Published var sourceName: String = UserDefaults.standard.string(forKey: "sourceName") ?? "未导入源" {
        didSet { UserDefaults.standard.set(sourceName, forKey: "sourceName") }
    }
    @Published var sourceContent: String = UserDefaults.standard.string(forKey: "sourceContent") ?? "" {
        didSet { UserDefaults.standard.set(sourceContent, forKey: "sourceContent") }
    }
    /// 多源管理：源列表 + 当前源 id。sourceName/sourceContent 是当前源的镜像，
    /// 既有推荐重载/播放守卫/currentSourceKind 全部读镜像，切换时同步更新。
    @Published var sources: [SourceItem] = [] { didSet { save(sources, "sources") } }
    @Published var currentSourceId: String = UserDefaults.standard.string(forKey: "currentSourceId") ?? "" {
        didSet { UserDefaults.standard.set(currentSourceId, forKey: "currentSourceId") }
    }
    var currentSource: SourceItem? { sources.first { $0.id == currentSourceId } }
    /// 已导入源类型与是否已生效（听友FM/悦听吧才生效，未导入/其他源为 none/false）
    var sourceKind: SourceKind { currentSource?.kind ?? .none }
    var sourceActive: Bool { sourceKind != .none }
    /// 把当前源同步到镜像（无当前源/不支持时清空镜像，回到未导入状态）
    func syncCurrentMirror() {
        if let cur = currentSource, cur.kind != .none {
            sourceName = cur.name
            sourceContent = cur.content
        } else {
            sourceName = "未导入源"
            sourceContent = ""
        }
    }
    /// 点选切换当前源；不支持的源不能生效，返回 false
    @discardableResult
    func activateSource(id: String) -> Bool {
        guard let item = sources.first(where: { $0.id == id }), item.kind != .none else { return false }
        currentSourceId = id
        syncCurrentMirror()
        return true
    }
    /// 导入新源进列表并设为当前生效源；同内容或同名重复导入时更新已有条目，不重复堆积
    func addSource(name: String, content: String) -> String {
        if let i = sources.firstIndex(where: { $0.content == content || $0.name == name }) {
            sources[i].name = name
            sources[i].content = content
            sources[i].importedAt = Date()
            let item = sources.remove(at: i)
            sources.insert(item, at: 0)
            activateSource(id: item.id)
            return "导入成功：\(name)，已更新并生效（共 \(sources.count) 个源）"
        }
        let item = SourceItem(id: UUID().uuidString, name: name, content: content, importedAt: Date())
        sources.insert(item, at: 0)
        activateSource(id: item.id)
        return "导入成功：\(name)，已生效（共 \(sources.count) 个源）"
    }
    /// 删除单个源；删的是当前源则变为未导入状态（Root 监听后停播、推荐页空状态）
    func deleteSource(id: String) {
        let wasCurrent = (id == currentSourceId)
        sources.removeAll { $0.id == id }
        if wasCurrent {
            currentSourceId = ""
            syncCurrentMirror()
        }
    }
    /// 清除全部书源
    func clearSource() {
        sources = []
        currentSourceId = ""
        sourceName = "未导入源"
        sourceContent = ""
    }
    @Published var searchHistory: [String] = [] { didSet { save(searchHistory, "searchHistory") } }
    @Published var listened: Set<String> = [] { didSet { save(Array(listened), "listened") } }
    @Published var knownCount: [String: Int] = [:] { didSet { save(knownCount, "knownCount") } }
    @Published var skipIntro: Int = UserDefaults.standard.integer(forKey: "skipIntro") {
        didSet { UserDefaults.standard.set(skipIntro, forKey: "skipIntro") }
    }
    @Published var volumeBalance: Bool = UserDefaults.standard.bool(forKey: "volumeBalance") {
        didSet { UserDefaults.standard.set(volumeBalance, forKey: "volumeBalance") }
    }
    @Published var todaySeconds: Double = 0
    @Published var totalSeconds: Double = UserDefaults.standard.double(forKey: "totalSeconds")

    init() {
        // 多源迁移：旧版单源（sourceContent/sourceName）自动变成列表第一条并设为当前源，
        // 老用户升级不丢源、不需重新导入；旧的不支持源也进列表（可删除），但不生效。
        sources = load("sources")
        if sources.isEmpty {
            let legacyContent = UserDefaults.standard.string(forKey: "sourceContent") ?? ""
            if !legacyContent.isEmpty {
                let legacyName = UserDefaults.standard.string(forKey: "sourceName") ?? ""
                let fallback = sourceKind(of: legacyContent) == .yuetingba ? "[听]悦听吧"
                    : (sourceKind(of: legacyContent) == .tingyou ? "[听]听友FM" : "已导入源")
                let item = SourceItem(id: UUID().uuidString,
                                      name: (legacyName.isEmpty || legacyName == "未导入源") ? fallback : legacyName,
                                      content: legacyContent, importedAt: Date())
                sources = [item]
                currentSourceId = item.kind == .none ? "" : item.id
            }
        }
        if let cur = currentSource, cur.kind != .none {
            sourceName = cur.name
            sourceContent = cur.content
        } else {
            currentSourceId = ""
            sourceName = "未导入源"
            sourceContent = ""
        }
        // init 内赋值不触发 didSet，手动持久化迁移结果
        save(sources, "sources")
        UserDefaults.standard.set(currentSourceId, forKey: "currentSourceId")
        UserDefaults.standard.set(sourceName, forKey: "sourceName")
        UserDefaults.standard.set(sourceContent, forKey: "sourceContent")
        shelf = load("shelf")
        history = load("history")
        // 启动时按最近播放时间给书架排序，没听过的保持原顺序排后面
        let lastDate = Dictionary(history.map { ($0.book.id, $0.date) }, uniquingKeysWith: { a, _ in a })
        shelf = shelf.enumerated().sorted { a, b in
            let da = lastDate[a.element.id], db = lastDate[b.element.id]
            if let da, let db { return da > db }
            if da != nil { return true }
            if db != nil { return false }
            return a.offset < b.offset
        }.map { $0.element }
        searchHistory = load("searchHistory")
        listened = Set(load("listened") as [String])
        if let d = UserDefaults.standard.data(forKey: "knownCount"),
           let v = try? JSONDecoder().decode([String: Int].self, from: d) { knownCount = v }
        let today = Self.dayString()
        if UserDefaults.standard.string(forKey: "statsDay") == today {
            todaySeconds = UserDefaults.standard.double(forKey: "todaySeconds")
        } else {
            UserDefaults.standard.set(today, forKey: "statsDay")
            UserDefaults.standard.set(0.0, forKey: "todaySeconds")
        }
    }
    static func dayString() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }
    func save<T: Encodable>(_ v: T, _ k: String) {
        if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: k) }
    }
    func load<T: Decodable>(_ k: String) -> [T] {
        guard let d = UserDefaults.standard.data(forKey: k),
              let v = try? JSONDecoder().decode([T].self, from: d) else { return [] }
        return v
    }
    func toggleShelf(_ b: Book) {
        if let i = shelf.firstIndex(where: { $0.id == b.id }) { shelf.remove(at: i) } else { shelf.insert(b, at: 0) }
    }
    func record(_ b: Book, _ ch: Chapter) {
        history.removeAll { $0.book.id == b.id }
        history.insert(HistoryItem(book: b, chapterId: ch.id, chapterTitle: ch.title, date: Date()), at: 0)
        listened.insert("\(b.id)-\(ch.id)")
        // 书架排序：最近听的排前面（播放时把这本书挪到书架顶部）
        if let i = shelf.firstIndex(where: { $0.id == b.id }), i > 0 {
            var book = shelf.remove(at: i)
            if b.count > book.count { book.count = b.count }
            shelf.insert(book, at: 0)
        }
    }
    func lastChapter(_ b: Book) -> HistoryItem? { history.first { $0.book.id == b.id } }
    func addSearch(_ kw: String) {
        let k = kw.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return }
        searchHistory.removeAll { $0 == k }
        searchHistory.insert(k, at: 0)
        if searchHistory.count > 12 { searchHistory = Array(searchHistory.prefix(12)) }
    }
    func updateKnown(bookId: String, count: Int) {
        guard count > 0 else { return }
        knownCount[bookId] = count
        if let i = shelf.firstIndex(where: { $0.id == bookId }), shelf[i].count != count {
            var b = shelf[i]; b.count = count; shelf[i] = b
        }
    }
    func addListeningTime(_ seconds: Double) {
        if UserDefaults.standard.string(forKey: "statsDay") != Self.dayString() {
            UserDefaults.standard.set(Self.dayString(), forKey: "statsDay")
            todaySeconds = 0
        }
        todaySeconds += seconds
        totalSeconds += seconds
        UserDefaults.standard.set(todaySeconds, forKey: "todaySeconds")
        UserDefaults.standard.set(totalSeconds, forKey: "totalSeconds")
    }
}

// MARK: - Player

final class Player: ObservableObject {
    @Published var title = ""
    @Published var playing = false
    @Published var progress: Double = 0
    @Published var duration: Double = 0
    @Published var current: Double = 0
    @Published var book: Book?
    @Published var rate: Float = 1.0
    @Published var sleepMinutes: Int = 0 // 0=关闭, -1=本集结束, >0=分钟
    @Published var downloading = false
    @Published var downloadMsg = ""
    var timer: Timer?
    var sleepTimer: Timer?
    var av: AVPlayer?
    var chapters: [Chapter] = []
    var index = 0
    var currentChapterId = 0
    var resumePosition: Double = 0
    var tickCount = 0
    var artworkBookId = "" // 正在下载封面的书 id，避免重复下载
    var cachedArtwork: MPMediaItemArtwork? // 锁屏封面按书缓存，同一本书只创建一次并复用
    var cachedArtworkBookId = ""
    var remoteCommandsConfigured = false
    weak var store: Store?
    // 音频打断自动恢复：微信/QQ 发语音录音、来电、其他 App 播放音乐/视频时，
    // 系统会打断我们的播放（听书只播放不用麦克风，无法也不应阻止对方录音）。
    // 打断前正在播才记标志，打断结束且系统允许恢复时自动无缝续播；
    // 手动暂停/睡眠定时/清除源/耳机拔出都会清掉标志，绝不误恢复。
    var wasPlayingBeforeInterruption = false
    var wasPlayingBeforeSecondaryAudio = false
    var audioObservers: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        audioObservers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            self?.handleInterruption(n)
        })
        audioObservers.append(nc.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification, object: nil, queue: .main) { [weak self] n in
            self?.handleSilenceSecondaryHint(n)
        })
        audioObservers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            self?.handleRouteChange(n)
        })
    }
    deinit { audioObservers.forEach { NotificationCenter.default.removeObserver($0) } }

    /// 只播放、不录音：.playback 类别不请求麦克风权限、不占用麦克风，
    /// 微信/QQ 录语音时系统正常打断我们，结束后我们再自动恢复。
    /// 不用 .mixWithOthers：其他 App 播放音乐时我们应暂停而不是混音叠播。
    func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
    }
    @discardableResult
    func activateAudioSession() -> Bool {
        configureAudioSession()
        do { try AVAudioSession.sharedInstance().setActive(true); return true }
        catch { return false }
    }
    /// 主动停播时通知其他 App 可以恢复（只在停播时用，不抢占）。
    func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    func clearAutoResumeFlags() {
        wasPlayingBeforeInterruption = false
        wasPlayingBeforeSecondaryAudio = false
    }
    /// 打断/其他音频结束后自动无缝恢复：重新激活 session，从打断位置继续播。
    /// 恢复失败不崩溃，保留暂停状态供手动播放。
    func resumeAfterInterruption() {
        guard store?.sourceActive == true, let av, book != nil else { return }
        guard activateAudioSession() else {
            playing = false
            updateNowPlaying()
            return
        }
        av.play()
        av.rate = rate
        playing = true
        saveResume()
        updateNowPlaying() // 单次赋值带齐缓存封面，锁屏封面不闪
    }
    func handleInterruption(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            // 次要音频提示已先暂停并记了标志时，不要覆盖掉待恢复状态
            if playing {
                wasPlayingBeforeInterruption = true
                av?.pause()
                playing = false
                saveResume()
                updateNowPlaying()
            }
        case .ended:
            let rawOptions = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            let shouldAutoResume = wasPlayingBeforeInterruption && shouldResume
            clearAutoResumeFlags()
            if shouldAutoResume { resumeAfterInterruption() }
        @unknown default:
            break
        }
    }
    /// 其他 App 开始/结束播放音频的提示，做兜底：开始时暂停并记标志，结束时恢复。
    /// 已由 interruption 处理时不重复处理，避免重复恢复/误恢复。
    func handleSilenceSecondaryHint(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
              let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return }
        switch type {
        case .begin:
            if playing && !wasPlayingBeforeInterruption {
                wasPlayingBeforeSecondaryAudio = true
                av?.pause()
                playing = false
                saveResume()
                updateNowPlaying()
            }
        case .end:
            let shouldAutoResume = wasPlayingBeforeSecondaryAudio && !wasPlayingBeforeInterruption
            wasPlayingBeforeSecondaryAudio = false
            if shouldAutoResume { resumeAfterInterruption() }
        @unknown default:
            break
        }
    }
    func handleRouteChange(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        // 耳机拔出/蓝牙断开：按惯例暂停且不自动恢复，避免突然外放
        if reason == .oldDeviceUnavailable {
            clearAutoResumeFlags()
            if playing {
                av?.pause()
                playing = false
                saveResume()
                updateNowPlaying()
            }
        }
    }

    var hasContent: Bool { book != nil && !title.isEmpty }

    /// 清除源时立即停播并清空当前播放（迷你条随之隐藏，锁屏信息移除）。
    /// 书架/历史/下载和续播记录保留，重新导入源后可恢复。
    func stopAndClear() {
        clearAutoResumeFlags() // 清除源停播后，打断结束不要自动恢复
        saveResume()
        av?.pause()
        av = nil
        timer?.invalidate(); timer = nil
        sleepTimer?.invalidate(); sleepTimer = nil
        sleepMinutes = 0
        playing = false
        book = nil
        title = ""
        chapters = []
        index = 0
        currentChapterId = 0
        current = 0; progress = 0; duration = 0
        downloading = false; downloadMsg = ""
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        deactivateAudioSession()
    }

    func restoreFromStore() {
        guard store?.sourceActive == true else { return } // 未导入源不自动恢复播放
        guard book == nil,
              let d = UserDefaults.standard.data(forKey: "lastBook"),
              let b = try? JSONDecoder().decode(Book.self, from: d) else { return }
        book = b
        title = UserDefaults.standard.string(forKey: "lastChapterTitle") ?? ""
        currentChapterId = UserDefaults.standard.integer(forKey: "lastChapterId")
        resumePosition = UserDefaults.standard.double(forKey: "lastPosition")
        current = resumePosition
    }
    func saveResume() {
        guard let book else { return }
        if let d = try? JSONEncoder().encode(book) { UserDefaults.standard.set(d, forKey: "lastBook") }
        UserDefaults.standard.set(currentChapterId, forKey: "lastChapterId")
        UserDefaults.standard.set(title, forKey: "lastChapterTitle")
        UserDefaults.standard.set(current, forKey: "lastPosition")
    }

    func play(book: Book, chapters: [Chapter], index: Int) {
        guard store?.sourceActive == true else { return } // 未导入源不能播放
        self.book = book; self.chapters = chapters; self.index = index
        Task { await load() }
    }
    func resumePlay() {
        guard store?.sourceActive == true else { return }
        if av != nil { toggle(); return }
        guard let book else { return }
        let chapterId = currentChapterId
        Task {
            let list = await fetchChapters(book.id)
            await MainActor.run {
                if list.isEmpty { return }
                chapters = list
                index = list.firstIndex(where: { $0.id == chapterId }) ?? 0
            }
            await load()
        }
    }

    func load() async {
        guard store?.sourceActive == true else { return }
        guard let book, chapters.indices.contains(index) else { return }
        let ch = chapters[index]
        let savedBookId = (try? JSONDecoder().decode(Book.self, from: UserDefaults.standard.data(forKey: "lastBook") ?? Data()))?.id
        let savedChapterId = UserDefaults.standard.integer(forKey: "lastChapterId")
        let savedPosition = UserDefaults.standard.double(forKey: "lastPosition")
        await MainActor.run {
            title = ch.title
            currentChapterId = ch.id
            progress = 0; current = 0; duration = 0
            store?.record(book, ch)
        }
        let local = localFileURL(bookId: book.id, chapterId: ch.id)
        var url: URL?
        if FileManager.default.fileExists(atPath: local.path) {
            url = local
        } else if let s = await fetchPlayURL(bookId: book.id, chapterId: ch.id, chapterGuid: ch.guid) {
            url = URL(string: s)
        }
        guard let playURL = url else { return }
        var startAt: Double = 0
        if savedBookId == book.id && savedChapterId == ch.id && savedPosition > 5 {
            startAt = savedPosition
        } else if let store = store, store.skipIntro > 0 {
            startAt = Double(store.skipIntro)
        }
        await MainActor.run {
            guard store?.sourceActive == true else { return } // 请求期间源被清除则不播
            clearAutoResumeFlags()
            activateAudioSession()
            av = AVPlayer(url: playURL)
            av?.volume = 1.0
            if startAt > 0 {
                av?.seek(to: CMTime(seconds: startAt, preferredTimescale: 600))
                current = startAt
            }
            av?.play()
            av?.rate = rate
            playing = true
            saveResume()
            updateNowPlaying()
            startTimer()
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
            NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: av?.currentItem, queue: .main) { [weak self] _ in
                self?.handleEnded()
            }
        }
    }
    func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let av = self.av else { return }
            // 进度节流：0.5 秒一跳，数值没变就不发布，避免全页重绘
            let t = av.currentTime().seconds
            if t.isFinite && abs(t - self.current) > 0.01 { self.current = t }
            let d = av.currentItem?.duration.seconds ?? 0
            if d.isFinite && d > 0 {
                let hadDuration = self.duration > 0
                if abs(d - self.duration) > 0.01 { self.duration = d }
                // 总时长刚拿到时补更新一次锁屏（之后靠系统推算，不再定时刷新）
                if !hadDuration { self.updateNowPlaying() }
                let p = self.current / d
                if abs(p - self.progress) > 0.0005 { self.progress = p }
            }
            if self.playing {
                self.tickCount += 1
                // 听书统计攒 5 秒再写一次，不每跳都触发 Store 全量刷新
                if self.tickCount % 10 == 0 {
                    self.store?.addListeningTime(5)
                    self.saveResume()
                    // 不再定时刷新 Now Playing：系统会按 rate + elapsed 自行推算锁屏进度，
                    // 每 5 秒整表重写会让锁屏封面闪烁。只在播放/暂停/seek/切集/倍速时更新。
                }
            }
        }
    }
    func handleEnded() {
        if sleepMinutes == -1 {
            clearAutoResumeFlags() // 定时到点停播后不要被打断结束误恢复
            sleepMinutes = 0
            playing = false
            current = 0; progress = 0
            saveResume()
            updateNowPlaying()
            return
        }
        next()
    }
    func toggle() {
        guard store?.sourceActive == true else { return }
        if av == nil { clearAutoResumeFlags(); resumePlay(); return }
        if playing {
            clearAutoResumeFlags() // 手动暂停后不要被打断/其他音频结束误恢复
            av?.pause()
            playing = false
            deactivateAudioSession()
        } else {
            clearAutoResumeFlags()
            guard activateAudioSession() else { playing = false; updateNowPlaying(); return }
            av?.play(); av?.rate = rate
            playing = true
        }
        saveResume()
        updateNowPlaying()
    }
    func playChapter(at i: Int) {
        guard store?.sourceActive == true, chapters.indices.contains(i) else { return }
        index = i
        Task { await load() }
    }
    func next() { guard store?.sourceActive == true else { return }; if index + 1 < chapters.count { index += 1; Task { await load() } } }
    func prev() { guard store?.sourceActive == true else { return }; if index > 0 { index -= 1; Task { await load() } } }
    func skip(_ seconds: Double) {
        guard let av else { return }
        let target = max(0, av.currentTime().seconds + seconds)
        av.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        current = target
        updateNowPlaying(elapsedOverride: target)
    }
    func seek(toFraction f: Double) {
        guard duration > 0 else { return }
        let target = f * duration
        av?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        current = target
        progress = f
        saveResume()
        updateNowPlaying(elapsedOverride: target)
    }
    func setRate(_ r: Float) {
        rate = r
        if playing { av?.rate = r }
        updateNowPlaying()
    }
    func setSleep(_ minutes: Int) {
        sleepMinutes = minutes
        sleepTimer?.invalidate()
        sleepTimer = nil
        if minutes > 0 {
            sleepTimer = Timer.scheduledTimer(withTimeInterval: Double(minutes) * 60, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.clearAutoResumeFlags() // 睡眠定时停播后不要自动恢复
                self.av?.pause()
                self.deactivateAudioSession()
                self.playing = false
                self.sleepMinutes = 0
                self.saveResume()
                self.updateNowPlaying()
            }
        }
    }
    func downloadCurrent() {
        guard store?.sourceActive == true else { return }
        guard let book, currentChapterId > 0, !downloading else { return }
        let bookId = book.id
        let chapterId = currentChapterId
        let chapterGuid = chapters.indices.contains(index) ? chapters[index].guid : ""
        let dest = localFileURL(bookId: bookId, chapterId: chapterId)
        if FileManager.default.fileExists(atPath: dest.path) { downloadMsg = "本集已下载"; return }
        downloading = true
        downloadMsg = "下载中…"
        Task {
            var ok = false
            if let s = await fetchPlayURL(bookId: bookId, chapterId: chapterId, chapterGuid: chapterGuid), let url = URL(string: s),
               let (tmp, _) = try? await URLSession.shared.download(from: url) {
                try? FileManager.default.removeItem(at: dest)
                ok = (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil
            }
            await MainActor.run {
                downloading = false
                downloadMsg = ok ? "已下载本集" : "下载失败"
            }
        }
    }
    func updateNowPlaying(elapsedOverride: Double? = nil) {
        guard let book else { return }
        // 封面 artwork 按书缓存：同一本书只创建一次 MPMediaItemArtwork 并复用，换书才更新。
        // 关键：封面必须和标题/进度在同一次赋值里带齐，绝不先写无封面信息再补写，
        // 否则锁屏封面会消失/变暗一下再回来（每 5 秒闪一次的根因）。
        var artwork: MPMediaItemArtwork?
        if cachedArtworkBookId == book.id {
            artwork = cachedArtwork
        }
        if artwork == nil, let img = CoverImageLoader.shared.cached(book.cover, maxPixel: 600) {
            let art = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            cachedArtwork = art
            cachedArtworkBookId = book.id
            artwork = art
        }
        if artwork == nil, !book.cover.isEmpty {
            // 新书封面还没下载好：保留上一张封面，不写入空/占位，避免闪烁
            artwork = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        }
        var info: [String: Any] = [MPMediaItemPropertyTitle: title,
                                   MPMediaItemPropertyArtist: book.title,
                                   MPNowPlayingInfoPropertyPlaybackRate: playing ? Double(rate) : 0.0]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        let itemDur = av?.currentItem?.duration.seconds ?? 0
        let chDur = chapters.indices.contains(index) ? chapters[index].duration : 0
        let dur = (itemDur.isFinite && itemDur > 0) ? itemDur : chDur
        if dur > 0 { info[MPMediaItemPropertyPlaybackDuration] = dur; if duration == 0 { duration = dur } }
        let elapsed = elapsedOverride ?? av?.currentTime().seconds ?? current
        if elapsed.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, elapsed) }
        // 只赋值一次，带齐 artwork；系统按 rate + elapsed 自行推算进度，无需定时刷新
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        // 封面未缓存时异步下载一次（走降采样缓存），下好后缓存 artwork 并整体更新一次
        if cachedArtworkBookId != book.id, artworkBookId != book.id, !book.cover.isEmpty {
            artworkBookId = book.id
            let bookId = book.id
            let cover = book.cover
            Task {
                let img = await CoverImageLoader.shared.image(cover, maxPixel: 600)
                await MainActor.run {
                    guard self.book?.id == bookId else { return }
                    if let img {
                        self.cachedArtwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                        self.cachedArtworkBookId = bookId
                        self.updateNowPlaying()
                    } else if self.artworkBookId == bookId {
                        self.artworkBookId = "" // 下载失败允许下次更新时重试
                    }
                }
            }
        }
        // 远程控制只注册一次，不再每次更新都 remove/add target
        if !remoteCommandsConfigured {
            remoteCommandsConfigured = true
            let c = MPRemoteCommandCenter.shared()
            c.playCommand.isEnabled = true
            c.pauseCommand.isEnabled = true
            c.nextTrackCommand.isEnabled = true
            c.previousTrackCommand.isEnabled = true
            c.playCommand.addTarget { [weak self] _ in
                guard let self, self.store?.sourceActive == true else { return .commandFailed }
                self.clearAutoResumeFlags()
                if self.av == nil { self.resumePlay() }
                else if self.activateAudioSession() { self.av?.play(); self.av?.rate = self.rate; self.playing = true; self.updateNowPlaying() }
                else { self.playing = false; self.updateNowPlaying(); return .commandFailed }
                return .success
            }
            c.pauseCommand.addTarget { [weak self] _ in
                guard let self else { return .commandFailed }
                self.clearAutoResumeFlags() // 锁屏手动暂停后不要误恢复
                self.av?.pause(); self.playing = false; self.deactivateAudioSession(); self.saveResume(); self.updateNowPlaying()
                return .success
            }
            c.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
            c.previousTrackCommand.addTarget { [weak self] _ in self?.prev(); return .success }
        }
    }
}

// MARK: - Source import

/// 解析源内容（JSON / JS / 纯文本）。成功返回提示并保存原文；失败返回明确原因。
func importSourceData(_ data: Data, filename: String, store: Store) -> String {
    guard !data.isEmpty else { return "导入失败：文件是空的" }
    // 去 BOM，依次尝试 utf8 / utf16
    var bytes = data
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = Data(bytes.dropFirst(3)) }
    let text = String(data: bytes, encoding: .utf8)
        ?? String(data: bytes, encoding: .utf16)
        ?? String(decoding: bytes, as: UTF8.self)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "导入失败：内容为空" }
    // 不自带源、也不假装支持其他源：只有听友FM/悦听吧源导入后才生效。
    // 不支持的源不保存、不启用（已有已生效源时也不会被顶掉）。
    guard isSupportedSourceContent(trimmed) else {
        return "该源暂不支持，目前支持听友FM源和悦听吧源"
    }

    func save(_ name: String) -> String {
        // 进多源列表并设为当前生效源（重复导入更新已有条目）
        store.addSource(name: name, content: trimmed)
    }
    // JSON 源（Legado 格式：对象或数组，含 bookSourceName）
    if let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
        let dicts: [[String: Any]]
        if let arr = obj as? [[String: Any]] { dicts = arr }
        else if let d = obj as? [String: Any] { dicts = [d] }
        else { dicts = [] }
        for d in dicts {
            for key in ["bookSourceName", "name", "title", "sourceName"] {
                if let n = d[key] as? String, !n.isEmpty { return save(n) }
            }
        }
        if !dicts.isEmpty {
            let base = (filename as NSString).deletingPathExtension
            return save(base.isEmpty ? "已导入源" : base)
        }
    }
    // JS / 文本源：按特征识别
    return save(sourceKind(of: trimmed) == .yuetingba ? "[听]悦听吧" : "[听]听友FM")
}

func importSource(_ url: URL, store: Store) -> String {
    // 文档选择器 asCopy: true 时文件已复制进 App 沙盒，可直接读；
    // 仍保留安全作用域 + NSFileCoordinator 兜底，兼容其他来源的 URL。
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var data = try? Data(contentsOf: url)
    if data == nil {
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { u in
            data = try? Data(contentsOf: u)
        }
    }
    guard let data, !data.isEmpty else {
        return "导入失败：读不到「\(url.lastPathComponent)」，请确认文件已下载到本机（不是仅 iCloud 占位），或换粘贴/链接导入"
    }
    return importSourceData(data, filename: url.lastPathComponent, store: store)
}

/// 系统文档选择器（UIKit），不用 SwiftUI 的 .fileImporter。
/// 原因：.fileImporter 与同一视图上的 .alert 都是 SwiftUI presentation 修饰符，
/// 两者叠在同一层级时真机上会互相冲突，表现为点按钮选择器不弹出/文件选不了。
/// 这里直接从当前顶层 view controller present，绕开 SwiftUI presentation 冲突；
/// forOpeningContentTypes: [.item] 不限制类型，json/txt/js/无扩展名/微信转存文件都能选；
/// asCopy: true 把文件复制进 App 沙盒，免安全作用域权限问题。
final class SourceDocumentPicker: NSObject, UIDocumentPickerDelegate {
    static let shared = SourceDocumentPicker()
    private var onPick: ((URL) -> Void)?

    /// 弹出选择器；成功弹出返回 true，找不到顶层 VC 返回 false。
    func present(onPick: @escaping (URL) -> Void) -> Bool {
        guard let top = Self.topViewController() else { return false }
        self.onPick = onPick
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        picker.modalPresentationStyle = .pageSheet
        top.present(picker, animated: true)
        return true
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let callback = onPick
        onPick = nil
        guard let url = urls.first else { return }
        // 等选择器收起动画结束再回调弹结果提示，避免和 dismiss 动画打架
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { callback?(url) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onPick = nil // 取消选择不报错、不弹提示
    }

    /// 当前顶层 view controller（穿过 presented / 导航栈 / Tab）
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            ?? scenes.flatMap { $0.windows }.first
        guard var top = window?.rootViewController else { return nil }
        while true {
            if let presented = top.presentedViewController {
                top = presented
            } else if let nav = top as? UINavigationController, let visible = nav.visibleViewController {
                top = visible
            } else if let tab = top as? UITabBarController, let selected = tab.selectedViewController {
                top = selected
            } else {
                return top
            }
        }
    }
}

struct SourceManageView: View {
    @ObservedObject var store: Store
    @State var pasteText = ""
    @State var urlText = ""
    @State var msg = ""
    @State var showMsg = false
    @State var showClearConfirm = false
    @FocusState var focused: Bool
    func show(_ m: String) { msg = m; showMsg = true }
    var body: some View {
        Form {
            Section("当前书源") {
                HStack {
                    Label(store.sourceActive ? store.sourceName : "未导入源",
                          systemImage: store.sourceActive ? "checkmark.circle.fill" : "doc")
                    Spacer()
                    Text(store.sourceActive ? "已生效" : "未导入")
                        .font(.subheadline)
                        .foregroundStyle(store.sourceActive ? Color.primary : Color.secondary)
                }
                if !store.sourceActive {
                    Text(store.sources.isEmpty
                         ? "尚未导入书源。导入书源后，推荐、搜索和播放才会生效。"
                         : "尚未选择生效源，点下方列表里的源即可切换生效。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("书源列表（\(store.sources.count)）") {
                if store.sources.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("暂无书源", systemImage: "doc.badge.plus")
                            .foregroundStyle(.secondary)
                        Text("用下方任意一种方式导入，听友FM和悦听吧源可同时保存，点选随时切换。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(store.sources) { item in
                    Button {
                        dismissKeyboard()
                        if item.kind == .none {
                            show("该源暂不支持，目前支持听友FM源和悦听吧源")
                        } else if item.id != store.currentSourceId {
                            store.activateSource(id: item.id)
                            show("已切换到：\(item.name)，已生效")
                        }
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name)
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(item.kindLabel)
                                    Text(item.importedAt, style: .date)
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.id == store.currentSourceId && store.sourceActive {
                                Label("使用中", systemImage: "checkmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(Color.primary)
                            } else if item.kind == .none {
                                Text("暂不支持")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            } else {
                                Text("点选切换")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    // 先取 id 再删，避免边删边取下标错位；删当前源自动变为未导入
                    let ids = offsets.map { store.sources[$0].id }
                    ids.forEach { store.deleteSource(id: $0) }
                }
                if !store.sources.isEmpty {
                    Text("点选源即可切换生效；左滑可删除单个源。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("导入新源") {
                Button {
                    dismissKeyboard()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    let presented = SourceDocumentPicker.shared.present { url in
                        show(importSource(url, store: store))
                    }
                    if !presented { show("导入失败：打不开文件选择器，请重试，或用粘贴/链接导入") }
                } label: {
                    Label("选择源文件（JSON / JS / 文本）", systemImage: "folder")
                }
                Text("点上面按钮，在「文件」里选任意源文件（无扩展名、微信转存的也能选）。文件在微信里时，先存到「文件」App 再来选。")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $pasteText).frame(height: 110).focused($focused)
                Button("导入粘贴内容") {
                    dismissKeyboard()
                    show(importSourceData(Data(pasteText.utf8), filename: "粘贴源", store: store))
                }.disabled(pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                TextField("https://…/source.json", text: $urlText)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused).submitLabel(.go)
                    .onSubmit { Task { await importFromURL() } }
                Button("从链接导入") { Task { await importFromURL() } }
                    .disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !store.sources.isEmpty {
                Section {
                    Button("清除全部书源", role: .destructive) { showClearConfirm = true }
                }
            }
        }
        .navigationTitle("书源管理")
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focused = false; dismissKeyboard() }
            }
        }
        // 文件选择走 UIKit 文档选择器（SourceDocumentPicker），不再用 .fileImporter，
        // 避免与这里的 .alert 同层 presentation 冲突导致选择器弹不出/选不了文件。
        .alert(msg, isPresented: $showMsg) { Button("好", role: .cancel) {} }
        .confirmationDialog("清除全部书源？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清除全部", role: .destructive) {
                store.clearSource()
                show("已清除全部书源，书源已失效")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("源列表会被清空，推荐、搜索和播放将失效；书架、历史和下载记录保留。")
        }
    }
    func importFromURL() async {
        dismissKeyboard()
        let t = urlText.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: t), url.scheme == "http" || url.scheme == "https" else {
            show("导入失败：链接格式不对"); return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            show(importSourceData(data, filename: url.lastPathComponent, store: store))
        } catch {
            show("导入失败：下载不了（\(error.localizedDescription)）")
        }
    }
}

// MARK: - Shared views

/// 全局视觉常量：三页卡片圆角/间距/副文字统一
enum TBStyle {
    static let cardRadius: CGFloat = 20
    static let coverRadius: CGFloat = 10
    static let pageSpacing: CGFloat = 16
    /// 中性强调色：黑/白随深浅色自动反转，不用彩色
    static let accent = Color.primary
    /// 放在 accent 实底上的前景色（浅色白字、深色黑字）
    static let onAccent = Color(.systemBackground)
}

struct BookRow: View {
    let b: Book
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            CoverImage(url: b.cover, maxPixel: 160)
                .frame(width: 54, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: TBStyle.coverRadius, style: .continuous))
                .shadow(color: Color.black.opacity(0.14), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: 5) {
                // 固定两行高度，书名长短不同卡片也对齐
                Text(b.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2).truncationMode(.tail)
                    .frame(minHeight: 40, alignment: .topLeading)
                HStack(spacing: 8) {
                    if !b.author.isEmpty {
                        Text(b.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if b.count > 0 {
                        Text("共 \(b.count) 集")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(TBStyle.accent)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(TBStyle.accent.opacity(0.12), in: Capsule())
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }
}

/// 加载骨架屏：静态灰块占位（无无限动画，省电不卡），加载完淡入真实内容
struct SkeletonBookList: View {
    var body: some View {
        VStack(spacing: 18) {
            ForEach(0..<6, id: \.self) { _ in
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: TBStyle.coverRadius)
                        .fill(Color.primary.opacity(0.08)).frame(width: 54, height: 72)
                    VStack(alignment: .leading, spacing: 9) {
                        RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.10)).frame(height: 14)
                        RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.07)).frame(width: 130, height: 14)
                        RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.07)).frame(width: 84, height: 11)
                    }
                    Spacer()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 6)
        .transition(.opacity)
    }
}

struct SkeletonChapterList: View {
    var body: some View {
        VStack(spacing: 16) {
            ForEach(0..<8, id: \.self) { _ in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)).frame(width: 36, height: 13)
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.10)).frame(height: 13)
                    Spacer()
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.07)).frame(width: 34, height: 11)
                }
            }
        }
        .padding(.vertical, 10)
        .transition(.opacity)
    }
}

struct VolumeView: UIViewRepresentable {
    // Apple Music 同款音量条：粗胶囊轨道（高 7.5）、白色已填充 + 半透明白剩余、无滑块。
    // 用 MPVolumeView 官方的轨道/滑块图片接口定制，仍真正控制系统音量，
    // 且系统默认细轨道不会露出来。
    private func trackImage(color: UIColor, height: CGFloat = 7.5) -> UIImage {
        let cap = height / 2
        let size = CGSize(width: height * 2, height: height)
        let img = UIGraphicsImageRenderer(size: size).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size),
                         cornerRadius: cap).fill()
        }
        return img.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: cap, bottom: 0, right: cap),
                                  resizingMode: .stretch)
    }
    private func style(_ v: MPVolumeView) {
        v.showsRouteButton = false
        v.tintColor = .white
        v.setMinimumVolumeSliderImage(trackImage(color: .white), for: .normal)
        v.setMaximumVolumeSliderImage(trackImage(color: UIColor.white.withAlphaComponent(0.30)), for: .normal)
        // 透明滑块：看不见 knob，轨道填充端头就是胶囊圆头，和截图一致
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 7.5)).image { _ in }
        v.setVolumeThumbImage(thumb, for: .normal)
        v.setVolumeThumbImage(thumb, for: .highlighted)
    }
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: .zero)
        style(v)
        return v
    }
    // 只在创建时定制一次：update 时反复换轨道图片会打断拖动/闪烁
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

/// Apple Music 左下角同款音频输出选择（AirPlay 路由）：点按弹出系统输出选择
/// （iPhone / 耳机 / 蓝牙等）。白色图标，不露默认蓝色；
/// 无可用路由（如模拟器）时系统可能不显示按钮，属正常，不影响其他布局。
struct RoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .white
        v.prioritizesVideoDevices = false
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = .white
        uiView.activeTintColor = .white
    }
}

// MARK: - Recommend

// 三个主页面统一大标题：相同字号、相同顶部间距，避免导航栏大标题与自绘标题高低不一致
struct PageTitle: View {
    let title: String
    var body: some View {
        HStack {
            Text(title).font(.system(size: 34, weight: .bold))
            Spacer()
        }
        .padding(.top, 8)
    }
}

/// 按下缩放反馈（搜索按钮等小按钮用）
struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.75), value: configuration.isPressed)
    }
}

struct RecommendView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var keyword = ""
    @State var books: [Book] = []
    @State var msg = ""
    @State var selectedCategory = "有声小说"
    @State var loading = false
    @State var suggestions: [String] = []
    @State var suggestTask: Task<Void, Never>?
    @FocusState var searchFocused: Bool
    @State var showSourceManage = false
    let hotWords = ["三体", "盗墓笔记", "鬼吹灯", "凡人修仙传", "斗破苍穹", "庆余年", "雪中悍刀行", "诡秘之主"]
    var categories: [(String, String)] {
        if store.sourceKind == .yuetingba {
            return [
                ("最新更新", "/top/latest/1"),
                ("收听榜", "/top/plays/1"),
                ("推荐榜", "/top/recommend/1"),
                ("玄幻", "/book/1/1"),
                ("历史", "/book/2/1"),
                ("武侠", "/book/3/1")
            ]
        }
        return tingyouCategories
    }
    let tingyouCategories: [(String, String)] = [
        ("有声小说", "/listening-api/category?page=1&category=2"),
        ("评书", "/listening-api/category?page=1&category=1"),
        ("玄幻奇幻", "/listening-api/category?page=1&category=2&type=46"),
        ("武侠", "/listening-api/category?page=1&category=2&type=11"),
        ("言情", "/listening-api/category?page=1&category=2&type=19"),
        ("相声小品", "/listening-api/category?page=1&category=2&type=21"),
        ("恐怖惊悚", "/listening-api/category?page=1&category=2&type=14"),
        ("广播剧", "/listening-api/category?page=1&category=2&type=36"),
        ("悬疑灵异", "/listening-api/category?page=1&category=2&type=48"),
        ("都市现代", "/listening-api/category?page=1&category=2&type=49")
    ]
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                PageTitle(title: "推荐")
                if !store.sourceActive {
                    // 未导入源：不加载推荐、不搜索（App 不自带源）
                    Spacer()
                    VStack(spacing: 14) {
                        ZStack {
                            Circle().fill(Color.primary.opacity(0.08)).frame(width: 84, height: 84)
                            Image(systemName: "doc.badge.plus")
                                .font(.system(size: 34)).foregroundStyle(Color.primary)
                        }
                        Text("尚未导入书源").font(.headline)
                        Text("导入书源后，推荐、搜索和播放才会生效")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button { showSourceManage = true } label: {
                            Text("去导入")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(TBStyle.onAccent)
                                .padding(.horizontal, 28).frame(height: 44)
                                .background(Color.primary, in: Capsule())
                        }
                        .buttonStyle(PressScaleButtonStyle())
                    }
                    .padding(.horizontal, 40)
                    Spacer()
                } else {
                HStack(spacing: 10) {
                    // 胶囊毛玻璃搜索框：聚焦时描边/阴影轻微变化
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(searchFocused ? Color.primary : Color.secondary)
                        TextField("搜书名", text: $keyword)
                            .font(.system(size: 16))
                            .tint(.primary)
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .onSubmit { searchFocused = false; dismissKeyboard(); Task { await search() } }
                        if !keyword.isEmpty {
                            Button { keyword = ""; suggestions = [] } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule().stroke(
                            searchFocused ? Color.primary.opacity(0.35) : Color.primary.opacity(0.08),
                            lineWidth: searchFocused ? 1.2 : 0.7
                        )
                    )
                    .shadow(color: Color.black.opacity(searchFocused ? 0.10 : 0.04),
                            radius: searchFocused ? 10 : 4, y: 2)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: searchFocused)
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: keyword.isEmpty)
                    // 黑白反色胶囊搜索按钮：与搜索框等高，空关键词时弱化（仍可点，原逻辑不变）
                    Button {
                        suggestions = []; searchFocused = false; dismissKeyboard()
                        Task { await search() }
                    } label: {
                        Text("搜索")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(TBStyle.onAccent)
                            .lineLimit(1)
                            .padding(.horizontal, 20)
                            .frame(height: 44)
                            .background(Color.primary, in: Capsule())
                            .shadow(color: Color.black.opacity(0.18), radius: 8, y: 3)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .opacity(keyword.trimmingCharacters(in: .whitespaces).isEmpty ? 0.55 : 1)
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: keyword.isEmpty)
                }
                // 搜索联想下拉：本地历史 + 推荐书名 + 热门词匹配（听友FM 无联想接口）
                if searchFocused && !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions, id: \.self) { s in
                            Button {
                                keyword = s; suggestions = []
                                searchFocused = false; dismissKeyboard()
                                Task { await search() }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: store.searchHistory.contains(s) ? "clock" : "magnifyingglass")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(store.searchHistory.contains(s) ? Color.secondary : Color.primary)
                                        .frame(width: 18)
                                    Text(s).font(.system(size: 15)).lineLimit(1)
                                    Spacer()
                                }
                                .padding(.vertical, 11).padding(.horizontal, 14)
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            if s != suggestions.last { Divider().opacity(0.5).padding(.leading, 42) }
                        }
                    }
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.primary.opacity(0.06), lineWidth: 0.7)
                    )
                    .shadow(color: Color.black.opacity(0.08), radius: 14, y: 6)
                    .transition(.opacity.combined(with: .move(edge: .top))
                        .combined(with: .scale(scale: 0.98, anchor: .top)))
                }
                if !store.searchHistory.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
                            ForEach(store.searchHistory, id: \.self) { kw in
                                Button { keyword = kw; searchFocused = false; dismissKeyboard(); Task { await search() } } label: {
                                    Text(kw).font(.caption).foregroundStyle(.primary).lineLimit(1)
                                        .padding(.horizontal, 11).padding(.vertical, 6)
                                        .background(Color(.secondarySystemFill), in: Capsule())
                                }.buttonStyle(PressScaleButtonStyle())
                            }
                        }
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories, id: \.0) { cat in
                            Button {
                                searchFocused = false; dismissKeyboard()
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { selectedCategory = cat.0 }
                                Task { await loadCategory(cat.1) }
                            } label: {
                                Text(cat.0)
                                    .font(.subheadline.weight(selectedCategory == cat.0 ? .semibold : .regular))
                                    .foregroundStyle(selectedCategory == cat.0 ? TBStyle.onAccent : Color.primary)
                                    .padding(.horizontal, 15).padding(.vertical, 8)
                                    .background {
                                        if selectedCategory == cat.0 {
                                            Capsule().fill(Color.primary)
                                                .shadow(color: Color.black.opacity(0.16), radius: 7, y: 3)
                                        } else {
                                            Capsule().fill(Color(.secondarySystemFill))
                                        }
                                    }
                                    .overlay(Capsule().stroke(Color.primary.opacity(selectedCategory == cat.0 ? 0 : 0.06), lineWidth: 0.7))
                            }
                            .buttonStyle(PressScaleButtonStyle())
                        }
                    }
                }
                if !msg.isEmpty { Text(msg).font(.caption).foregroundStyle(.secondary) }
                if loading && books.isEmpty {
                    SkeletonBookList()
                } else {
                    List(books) { b in NavigationLink(value: b) { BookRow(b: b) } }
                        .listStyle(.plain)
                        .transition(.opacity)
                        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: books.map { $0.id })
                        .scrollDismissesKeyboard(.interactively)
                }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .animation(.spring(response: 0.4, dampingFraction: 0.88), value: suggestions)
            .animation(.easeInOut(duration: 0.3), value: loading)
            .navigationBarHidden(true)
            .navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
            .task {
                if store.sourceActive && books.isEmpty {
                    if !categories.contains(where: { $0.0 == selectedCategory }) { selectedCategory = categories[0].0 }
                    await loadCategory(categories[0].1)
                }
            }
            .onChange(of: store.sourceContent) { _, _ in
                // 导入/切换/清除源：旧源书单立即失效，按新源重新加载推荐
                books = []; msg = ""; suggestions = []; loading = false
                if store.sourceActive {
                    selectedCategory = categories[0].0
                    Task { await loadCategory(categories[0].1) }
                }
            }
            .sheet(isPresented: $showSourceManage) {
                NavigationStack {
                    SourceManageView(store: store)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("完成") { showSourceManage = false }
                            }
                        }
                }
            }
            .onChange(of: keyword) { _, newValue in
                // 防抖 300ms 再算联想，避免每敲一个字都刷新
                suggestTask?.cancel()
                let kw = newValue.trimmingCharacters(in: .whitespaces)
                if kw.isEmpty { suggestions = []; return }
                suggestTask = Task {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if Task.isCancelled { return }
                    await MainActor.run { suggestions = computeSuggestions(kw) }
                }
            }
        }
    }
    func computeSuggestions(_ kw: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        // 优先搜索历史，其次当前推荐书名，最后热门词；都按包含匹配
        let pool = store.searchHistory + books.map { $0.title } + hotWords
        for s in pool {
            if s == kw || seen.contains(s) { continue }
            if s.localizedCaseInsensitiveContains(kw) {
                seen.insert(s); out.append(s)
                if out.count >= 8 { break }
            }
        }
        return out
    }
    func loadCategory(_ path: String) async {
        guard store.sourceActive else { return } // 未导入源不请求接口
        loading = true
        if store.sourceKind == .yuetingba {
            if let list = await fetchYuetingbaBooks("http://yuetingba.cn" + path) {
                books = list
                msg = books.isEmpty ? "暂无书单" : ""
            } else {
                msg = "加载失败，检查网络"
            }
            loading = false
            return
        }
        let req = apiRequest(path)
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = obj["data"] as? [[String: Any]] {
            books = parseBooks(list)
            msg = books.isEmpty ? "暂无书单" : ""
        } else {
            msg = "加载失败，检查网络"
        }
        loading = false
    }
    func search() async {
        guard store.sourceActive else { return } // 未导入源不搜索
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        store.addSearch(kw)
        loading = true
        if store.sourceKind == .yuetingba {
            var comps = URLComponents(string: "http://yuetingba.cn/Search")!
            comps.queryItems = [URLQueryItem(name: "type", value: "1"),
                                URLQueryItem(name: "name", value: kw),
                                URLQueryItem(name: "pageIndex", value: "1")]
            if let url = comps.url, let list = await fetchYuetingbaBooks(url.absoluteString) {
                books = list
                selectedCategory = ""
                msg = books.isEmpty ? "没搜到" : ""
            } else {
                msg = "搜索失败，检查网络"
            }
            loading = false
            return
        }
        var req = apiRequest("/listening-api/search")
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["keyword": kw, "page": 1])
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let results = obj["results"] as? [[String: Any]] {
            books = parseBooks(results)
            selectedCategory = ""
            msg = books.isEmpty ? "没搜到" : ""
        } else {
            msg = "搜索失败，检查网络"
        }
        loading = false
    }
}

// MARK: - Chapters

/// 选集组件：区间跳转 + 倒序 + 集数/章节名列表。每次只渲染 100 集，集多不卡。
struct ChapterPickerView: View {
    let book: Book
    let chapters: [Chapter]
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    var onPlay: (Int) -> Void
    var isLoading: Bool = true
    @State var rangeStart = 0
    @State var reversed = false
    @State var jump = ""
    @FocusState var jumpFocused: Bool
    var ranges: [(Int, Int)] {
        stride(from: 0, to: max(chapters.count, 1), by: 100).map { ($0, min($0 + 100, chapters.count)) }
    }
    var shown: [Chapter] {
        let s = Array(chapters.dropFirst(rangeStart).prefix(100))
        return reversed ? Array(s.reversed()) : s
    }
    func doJump() {
        jumpFocused = false; dismissKeyboard()
        if let n = Int(jump.trimmingCharacters(in: .whitespaces)), n >= 1, n <= chapters.count {
            rangeStart = (n - 1) / 100 * 100
        }
        jump = ""
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("跳到第几集", text: $jump)
                    .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                    .focused($jumpFocused).submitLabel(.go)
                    .onSubmit { doJump() }
                Button("跳转") { doJump() }
                Button(reversed ? "正序" : "倒序") {
                    jumpFocused = false; dismissKeyboard(); reversed.toggle()
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ranges, id: \.0) { r in
                        Button("\(r.0 + 1)-\(r.1)") {
                            jumpFocused = false; dismissKeyboard(); rangeStart = r.0
                        }
                        .buttonStyle(.bordered)
                        .tint(rangeStart == r.0 ? Color.primary : Color.secondary)
                    }
                }
            }
            if chapters.isEmpty {
                if isLoading {
                    SkeletonChapterList()
                } else {
                    Text("暂无选集").font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(shown) { ch in
                        let isCurrent = player.book?.id == book.id && player.currentChapterId == ch.id
                        let isListened = store.listened.contains("\(book.id)-\(ch.id)")
                        Button {
                            jumpFocused = false; dismissKeyboard()
                            if let i = chapters.firstIndex(of: ch) { onPlay(i) }
                        } label: {
                            HStack(spacing: 12) {
                                Capsule()
                                    .fill(isCurrent ? TBStyle.accent : Color.clear)
                                    .frame(width: 3, height: 22)
                                Text("\(ch.id)")
                                    .font(.subheadline.monospacedDigit())
                                    .frame(minWidth: 44, alignment: .trailing)
                                    .foregroundStyle(isCurrent ? TBStyle.accent : .secondary)
                                Text(ch.title.isEmpty ? "第 \(ch.id) 集" : ch.title)
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                    .lineLimit(1).truncationMode(.tail)
                                    .foregroundStyle(isCurrent ? TBStyle.accent
                                                     : (isListened ? Color.secondary : Color.primary))
                                Spacer(minLength: 8)
                                if ch.duration > 0 {
                                    Text("\(Int(ch.duration) / 60)分")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if isCurrent {
                                    Image(systemName: player.playing ? "waveform" : "pause.fill")
                                        .font(.caption.weight(.semibold)).foregroundStyle(TBStyle.onAccent)
                                        .frame(width: 24, height: 24)
                                        .background(TBStyle.accent, in: Circle())
                                } else if isListened {
                                    Image(systemName: "checkmark")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 11).padding(.horizontal, 10)
                            .background(isCurrent ? TBStyle.accent.opacity(0.10) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider().padding(.leading, 76)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { jumpFocused = false; dismissKeyboard() }
            }
        }
        .onChange(of: chapters.count) { _, _ in locateCurrent() }
        .onAppear {
            locateCurrent()
        }
    }
    func locateCurrent() {
            if let last = store.lastChapter(book),
               let i = chapters.firstIndex(where: { $0.id == last.chapterId }) {
                rangeStart = i / 100 * 100
            }
            if player.book?.id == book.id,
               let i = chapters.firstIndex(where: { $0.id == player.currentChapterId }) {
                rangeStart = i / 100 * 100
            }
    }
}

struct ChapterView: View {
    let book: Book
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var chapters: [Chapter] = []
    @State var loadingChapters = true
    @State var showPlayer = false
    @State var appeared = false
    @State var showSourceManage = false
    var body: some View {
        if !store.sourceActive {
            // 未导入源：书架/历史点进来也只提示导入，不加载选集、不能播放
            VStack(spacing: 14) {
                ZStack {
                    Circle().fill(Color.primary.opacity(0.08)).frame(width: 84, height: 84)
                    Image(systemName: "doc.badge.plus")
                        .font(.system(size: 34)).foregroundStyle(Color.primary)
                }
                Text("尚未导入书源").font(.headline)
                Text("导入书源后才能选集和播放")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button { showSourceManage = true } label: {
                    Text("去导入")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TBStyle.onAccent)
                        .padding(.horizontal, 28).frame(height: 44)
                        .background(Color.primary, in: Capsule())
                }
                .buttonStyle(PressScaleButtonStyle())
            }
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("选集")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showSourceManage) {
                NavigationStack {
                    SourceManageView(store: store)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("完成") { showSourceManage = false }
                            }
                        }
                }
            }
            .onChange(of: store.sourceActive) { _, active in
                if active { Task { await load() } } // 导入后自动加载选集
            }
        } else {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 16) {
                    CoverImage(url: book.cover, maxPixel: 280)
                        .frame(width: 88, height: 118)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: Color.black.opacity(0.18), radius: 10, y: 5)
                    VStack(alignment: .leading, spacing: 7) {
                        Text(book.title).font(.title3.weight(.semibold)).lineLimit(3).truncationMode(.tail)
                        if !book.author.isEmpty {
                            Text(book.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text(chapters.isEmpty ? "加载选集中…" : "共 \(chapters.count) 集")
                            .font(.caption2.weight(.medium)).foregroundStyle(TBStyle.accent)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(TBStyle.accent.opacity(0.12), in: Capsule())
                        HStack(spacing: 10) {
                            Button(store.shelf.contains(where: { $0.id == book.id }) ? "已在书架" : "加入书架") {
                                store.toggleShelf(book)
                            }
                            .buttonStyle(.borderedProminent).tint(TBStyle.accent).foregroundStyle(TBStyle.onAccent)
                            ShareLink(item: "\(book.title) \(book.id.hasPrefix("ytb:") ? "http://yuetingba.cn" : "https://tingyoufm.com")") {
                                Image(systemName: "square.and.arrow.up")
                            }.buttonStyle(.bordered).tint(TBStyle.accent)
                        }
                        .padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))
                .shadow(color: Color.black.opacity(0.06), radius: 10, y: 4)
                if let last = store.lastChapter(book),
                   let idx = chapters.firstIndex(where: { $0.id == last.chapterId }) {
                    Button { play(idx) } label: {
                        Label("继续听：\(last.chapterTitle)", systemImage: "play.circle.fill")
                            .lineLimit(1).frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                }
                ChapterPickerView(book: book, chapters: chapters, player: player, store: store, onPlay: { play($0) }, isLoading: loadingChapters)
            }.padding()
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { appeared = true } }
        .navigationTitle("选集")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $showPlayer) { PlayerView(player: player, store: store) }
        .task { await load() }
        }
    }
    func play(_ i: Int) {
        guard store.sourceActive else { return }
        dismissKeyboard()
        player.play(book: book, chapters: chapters, index: i)
        withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { showPlayer = true }
    }
    func load() async {
        guard store.sourceActive else { loadingChapters = false; return }
        loadingChapters = true
        chapters = await fetchChapters(book.id)
        loadingChapters = false
        store.updateKnown(bookId: book.id, count: chapters.count)
    }
}

// MARK: - Shelf

struct ShelfView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
            PageTitle(title: "书架").padding(.horizontal, 16)
            if !store.sourceActive && !store.shelf.isEmpty {
                Text("尚未导入书源，导入书源后才能播放")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            List {
                ForEach(store.shelf) { b in
                    NavigationLink(value: b) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                BookRow(b: b)
                                if let known = store.knownCount[b.id], known > 0, b.count > known {
                                    Circle().fill(Color.red).frame(width: 9, height: 9).padding(.top, 8)
                                }
                            }
                            if let last = store.lastChapter(b) {
                                let total = max(b.count, store.knownCount[b.id] ?? 0)
                                HStack(spacing: 10) {
                                    Text("听到第 \(last.chapterId) 集")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    if total > 0 {
                                        // 真实进度：已听集数 / 总集数；没总集数就不画假进度
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule().fill(Color.primary.opacity(0.10))
                                                Capsule().fill(TBStyle.accent)
                                                    .frame(width: geo.size.width * min(1, Double(last.chapterId) / Double(total)))
                                            }
                                        }
                                        .frame(height: 4)
                                        Text("\(Int(min(1, Double(last.chapterId) / Double(total)) * 100))%")
                                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.leading, 68)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .onDelete { offsets in store.shelf.remove(atOffsets: offsets) }
            }
            .animation(.spring(response: 0.5, dampingFraction: 0.85), value: store.shelf.map { $0.id })
            }
            .navigationBarHidden(true)
            .navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
            .overlay {
                if store.shelf.isEmpty {
                    VStack(spacing: 14) {
                        ZStack {
                            Circle().fill(TBStyle.accent.opacity(0.12)).frame(width: 84, height: 84)
                            Image(systemName: "books.vertical")
                                .font(.system(size: 34)).foregroundStyle(TBStyle.accent)
                        }
                        Text("书架还是空的").font(.headline)
                        Text(store.sourceActive ? "去推荐页找一本喜欢的，加入书架慢慢听" : "先在「我的 → 书源管理」导入书源")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 40)
                }
            }
        }
    }
}

// MARK: - Mine

struct MineView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var downloadCount = 0
    @State var avatarItem: PhotosPickerItem?
    @State var avatarImage: UIImage?
    func fmtDuration(_ s: Double) -> String {
        let m = Int(s) / 60
        if m < 60 { return "\(m) 分钟" }
        return "\(m / 60) 小时 \(m % 60) 分钟"
    }
    var avatarURL: URL { documentsDir().appendingPathComponent("avatar.jpg") }
    func row(_ icon: String, _ title: String, _ trailing: String = "", color: Color = .primary) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(color).frame(width: 28)
            Text(title).font(.body).foregroundStyle(.primary)
            Spacer()
            if !trailing.isEmpty { Text(trailing).font(.subheadline).foregroundStyle(.secondary) }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 15).padding(.horizontal, 18)
        .contentShape(Rectangle())
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: TBStyle.pageSpacing) {
                    PageTitle(title: "我的")
                    // 顶部资料卡
                    HStack(spacing: 16) {
                        PhotosPicker(selection: $avatarItem, matching: .images) {
                            Group {
                                if let avatarImage {
                                    Image(uiImage: avatarImage).resizable().scaledToFill()
                                } else {
                                    ZStack {
                                        Circle().fill(Color.primary.opacity(0.10))
                                        Image(systemName: "headphones").font(.title2).foregroundStyle(Color.primary)
                                    }
                                }
                            }
                            .frame(width: 64, height: 64).clipShape(Circle())
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("主人").font(.title3.weight(.semibold))
                            Text("点头像可换图 · 今日已听 \(fmtDuration(store.todaySeconds))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(18)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))

                    Text("我的听书").font(.subheadline).foregroundStyle(.secondary).padding(.leading, 6)
                    VStack(spacing: 0) {
                        NavigationLink { HistoryList(player: player, store: store) } label: {
                            row("clock.fill", "最近播放", store.history.isEmpty ? "" : "\(store.history.count) 本")
                        }
                        Divider().padding(.leading, 60)
                        NavigationLink { DownloadsView() } label: {
                            row("arrow.down.circle.fill", "我的下载", downloadCount > 0 ? "\(downloadCount) 集" : "")
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))

                    VStack(spacing: 0) {
                        NavigationLink { SourceManageView(store: store) } label: {
                            row("doc.text.fill", "书源管理",
                                store.sourceActive ? "\(store.sourceName) · 已生效" : "未导入")
                        }
                        Divider().padding(.leading, 60)
                        NavigationLink {
                            List {
                                Label("今日 \(fmtDuration(store.todaySeconds))", systemImage: "calendar")
                                Label("总时长 \(fmtDuration(store.totalSeconds))", systemImage: "chart.bar")
                                Label("书架 \(store.shelf.count) 本", systemImage: "books.vertical")
                            }.navigationTitle("听书统计")
                        } label: { row("chart.bar.fill", "听书统计", fmtDuration(store.totalSeconds)) }
                        Divider().padding(.leading, 60)
                        NavigationLink {
                            Form {
                                Stepper("片头跳过 \(store.skipIntro) 秒", value: $store.skipIntro, in: 0...120, step: 5)
                                Toggle("音量均衡", isOn: $store.volumeBalance)
                            }.navigationTitle("设置")
                        } label: { row("gearshape.fill", "设置") }
                        Divider().padding(.leading, 60)
                        NavigationLink {
                            Text("听书 TingBook\n导入源、推荐、书架、选集、后台播放，封面同步系统播放器。")
                                .padding().navigationTitle("关于")
                        } label: { row("info.circle.fill", "关于") }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))
                    Spacer(minLength: 90)
                }
                .padding(.horizontal, 16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarHidden(true)
            .onAppear {
                let all = (try? FileManager.default.contentsOfDirectory(atPath: documentsDir().path)) ?? []
                downloadCount = all.filter { $0.hasSuffix(".m4a") }.count
                if avatarImage == nil, let d = try? Data(contentsOf: avatarURL) { avatarImage = UIImage(data: d) }
            }
            .onChange(of: avatarItem) { _, item in
                Task {
                    if let data = try? await item?.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        avatarImage = img
                        if let jpg = img.jpegData(compressionQuality: 0.85) { try? jpg.write(to: avatarURL) }
                    }
                }
            }
        }
    }
}

struct BookList: View {
    let title: String
    let books: [Book]
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    var body: some View {
        List(books) { b in NavigationLink(value: b) { BookRow(b: b) } }
            .navigationTitle(title)
            .navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
            .overlay { if books.isEmpty { Text("空空的，去推荐页添加吧").foregroundStyle(.secondary) } }
    }
}

struct HistoryList: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    var body: some View {
        List(store.history) { h in
            NavigationLink(value: h.book) {
                VStack(alignment: .leading) {
                    BookRow(b: h.book)
                    Text("听到：\(h.chapterTitle)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("历史")
        .navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
        .overlay { if store.history.isEmpty { Text("还没有听过").foregroundStyle(.secondary) } }
    }
}

struct DownloadsView: View {
    @State var files: [String] = []
    var body: some View {
        List {
            ForEach(files, id: \.self) { name in
                Label(name, systemImage: "arrow.down.circle.fill")
            }
            .onDelete { offsets in
                for i in offsets {
                    try? FileManager.default.removeItem(at: documentsDir().appendingPathComponent(files[i]))
                }
                reload()
            }
        }
        .navigationTitle("下载")
        .overlay { if files.isEmpty { Text("还没有下载，在播放页点下载本集").foregroundStyle(.secondary) } }
        .onAppear { reload() }
    }
    func reload() {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: documentsDir().path)) ?? []
        files = all.filter { $0.hasSuffix(".m4a") }.sorted()
    }
}

// MARK: - Mini player bar

struct MiniPlayerBar: View {
    @ObservedObject var player: Player
    var onTap: () -> Void
    var fraction: Double {
        if player.duration > 0 { return min(max(player.current / player.duration, 0), 1) }
        return min(max(player.progress, 0), 1)
    }
    var body: some View {
        VStack(spacing: 7) {
        HStack(spacing: 12) {
            CoverImage(url: player.book?.cover ?? "", maxPixel: 120)
                .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(player.title).font(.subheadline).lineLimit(1)
                Text(player.book?.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { player.prev() } label: { Image(systemName: "backward.fill") }
            Button { player.toggle() } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.title3)
            }
            Button { player.next() } label: { Image(systemName: "forward.fill") }
        }
        // 底部细进度线：复用 player 节流后的 current/duration，不额外刷新
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(TBStyle.accent)
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 3)
        .padding(.horizontal, 6)
        .allowsHitTesting(false)
        .animation(.linear(duration: 0.5), value: fraction)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.18), radius: 12, y: 4)
        .padding(.horizontal, 14)
        .contentShape(Capsule())
        .onTapGesture { onTap() }
    }
}

// MARK: - Root

struct RootView: View {
    @StateObject var player = Player()
    @StateObject var store = Store()
    @State var showPlayer = false
    @State var selectedTab = 0
    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                RecommendView(player: player, store: store)
                    .tabItem { Label("推荐", systemImage: "sparkles") }.tag(0)
                ShelfView(player: player, store: store)
                    .tabItem { Label("书架", systemImage: "books.vertical") }.tag(1)
                MineView(player: player, store: store)
                    .tabItem { Label("我的", systemImage: "person.circle.fill") }.tag(2)
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: selectedTab)
            if store.sourceActive && player.hasContent {
                MiniPlayerBar(player: player) { withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { showPlayer = true } }
                    .padding(.bottom, 74)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .fullScreenCover(isPresented: $showPlayer) { PlayerView(player: player, store: store) }
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: player.hasContent)
        .onAppear {
            player.store = store
            if store.sourceActive { player.restoreFromStore() } // 未导入不自动恢复
        }
        .onChange(of: store.sourceActive) { _, active in
            if active {
                player.restoreFromStore()
            } else {
                // 清除/删除当前源立即失效：停播、关播放页、隐藏迷你条
                showPlayer = false
                player.stopAndClear()
            }
        }
        .onChange(of: store.sourceContent) { oldContent, newContent in
            // 多源切换（生效源换成另一个源）：正在播放先停播并隐藏迷你条，避免串源；
            // 首次导入时无播放内容不受影响，续播记录保留在书架/历史里。
            if !oldContent.isEmpty, oldContent != newContent, player.hasContent {
                showPlayer = false
                player.stopAndClear()
            }
        }
    }
}

// MARK: - Player page

struct PlayerView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @Environment(\.dismiss) var dismiss
    @State var dragValue: Double = 0
    @State var dragging = false
    @State var showChapters = false
    @State var sheetChapters: [Chapter] = []
    @State var dragOffset: CGFloat = 0
    @State var coverRGB = CoverRGB(r: 0.16, g: 0.16, b: 0.16)
    @State var appeared = false
    @State var sheetAppeared = false
    @State var outputName = "iPhone"
    /// 当前音频输出设备名（iPhone / AirPods 等），路由变化时刷新
    func refreshOutputName() {
        if let name = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName,
           !name.isEmpty {
            outputName = name
        }
    }
    func fmt(_ t: Double) -> String {
        let s = Int(max(0, t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    var sleepLabel: String {
        if player.sleepMinutes == 0 { return "定时" }
        if player.sleepMinutes == -1 { return "本集结束" }
        // 显示真实剩余分钟（向上取整），播放中随进度刷新、暂停时由 TimelineView 兜底刷新
        if let fire = player.sleepTimer?.fireDate {
            let remain = max(1, Int(ceil(fire.timeIntervalSinceNow / 60)))
            return "\(remain)分钟"
        }
        return "\(player.sleepMinutes)分钟"
    }
    /// 当前集是否已下载到本地（下载中/下载完成/切集时界面都会刷新重算）
    var currentDownloaded: Bool {
        guard let book = player.book, player.currentChapterId > 0 else { return false }
        return FileManager.default.fileExists(atPath: localFileURL(bookId: book.id, chapterId: player.currentChapterId).path)
    }
    var shownTime: Double { dragging ? dragValue * player.duration : player.current }
    /// 播放页右下角紧凑功能图标（Apple Music 式一排小图标）：
    /// 图标为主 + 极小状态字（倍速档位/定时剩余/已下载），active 变亮带小圆点，
    /// downloading 时图标换成转圈。触摸区 44×48。
    func bottomItem(_ icon: String, _ label: String, active: Bool = false, downloading: Bool = false) -> some View {
        VStack(spacing: 3) {
            ZStack {
                if downloading {
                    ProgressView().tint(.white).controlSize(.small)
                        .frame(height: 24)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 20, weight: .medium))
                        .frame(height: 24)
                }
                if active && !downloading {
                    Circle().fill(.white).frame(width: 5, height: 5)
                        .offset(x: 14, y: -13)
                }
            }
            Text(label)
                .font(.system(size: 9, weight: active ? .semibold : .medium))
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .foregroundStyle(.white.opacity(active ? 1 : 0.68))
        .frame(width: 44, height: 48)
        .contentShape(Rectangle())
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: active)
    }
    var body: some View {
        ZStack {
            // 封面主色渐变背景（取色一次缓存，不再全屏高斯模糊，省电不卡）
            LinearGradient(colors: [Color(red: coverRGB.r, green: coverRGB.g, blue: coverRGB.b),
                                    Color(red: coverRGB.r * 0.45, green: coverRGB.g * 0.45, blue: coverRGB.b * 0.45),
                                    Color.black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.6), value: coverRGB)
            LinearGradient(colors: [.black.opacity(0.18), .clear, .black.opacity(0.35)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                Capsule().fill(.white.opacity(0.45)).frame(width: 40, height: 5)
                    .padding(.top, 8)
                Spacer(minLength: 8)
                if let book = player.book {
                    CoverImage(url: book.cover, maxPixel: 700)
                        .frame(width: 292, height: 292)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .shadow(color: .black.opacity(0.5), radius: 28, y: 12)
                        .scaleEffect(player.playing ? 1.0 : 0.92)
                        .animation(.spring(response: 0.55, dampingFraction: 0.82), value: player.playing)
                    Spacer(minLength: 8)
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(player.title)
                                .font(.title3.weight(.semibold)).foregroundStyle(.white)
                                .lineLimit(1).truncationMode(.tail)
                            Text(book.title)
                                .font(.subheadline).foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1).truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                        Menu {
                            ShareLink(item: "\(book.title) \(book.id.hasPrefix("ytb:") ? "http://yuetingba.cn" : "https://tingyoufm.com")") {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                            Button { player.downloadCurrent() } label: {
                                Label(player.downloading ? "下载中…" : "下载本集", systemImage: "arrow.down.circle")
                            }
                            Button { store.toggleShelf(book) } label: {
                                Label(store.shelf.contains(where: { $0.id == book.id }) ? "移出书架" : "加入书架",
                                      systemImage: "books.vertical")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.title3.weight(.semibold)).foregroundStyle(.white)
                                .frame(width: 40, height: 40).contentShape(Rectangle())
                        }
                    }
                }
                // Apple Music 同款进度条：粗胶囊轨道、无滑块；拖动只更新显示，松手才跳转，点按可跳转
                VStack(spacing: 6) {
                    GeometryReader { geo in
                        let frac = min(max(dragging ? dragValue : player.progress, 0), 1)
                        let trackH: CGFloat = dragging ? 10 : 7.5
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.30)).frame(height: trackH)
                            Capsule().fill(.white)
                                .frame(width: max(trackH, geo.size.width * frac), height: trackH)
                        }
                        .frame(height: 32)
                        .contentShape(Rectangle())
                        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: dragging)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { v in
                                    dragging = true
                                    dragValue = min(max(v.location.x / max(geo.size.width, 1), 0), 1)
                                }
                                .onEnded { _ in
                                    player.seek(toFraction: dragValue)
                                    dragging = false
                                }
                        )
                    }
                    .frame(height: 32)
                    // 左已播放 / 右总时长（和截图一致，不显示剩余时间，中间不放任何胶囊）
                    HStack {
                        Text(fmt(shownTime))
                        Spacer()
                        Text(player.duration > 0 ? fmt(player.duration) : "--:--")
                    }
                    .font(.system(size: 13).monospacedDigit()).foregroundStyle(.white.opacity(0.55))
                }
                .padding(.top, 10)
                HStack {
                    Button { player.prev() } label: {
                        Image(systemName: "backward.fill").font(.system(size: 30)).foregroundStyle(.white)
                            .frame(width: 58, height: 64)
                    }
                    Spacer()
                    Button { player.skip(-15) } label: {
                        Image(systemName: "gobackward.15").font(.title2).foregroundStyle(.white.opacity(0.9))
                            .frame(width: 52, height: 64)
                    }
                    Spacer()
                    Button { player.toggle() } label: {
                        Image(systemName: player.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 54)).foregroundStyle(.white)
                            .frame(width: 84, height: 84)
                    }
                    Spacer()
                    Button { player.skip(15) } label: {
                        Image(systemName: "goforward.15").font(.title2).foregroundStyle(.white.opacity(0.9))
                            .frame(width: 52, height: 64)
                    }
                    Spacer()
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.system(size: 30)).foregroundStyle(.white)
                            .frame(width: 58, height: 64)
                    }
                }
                // Apple Music 同款音量条：小喇叭 + 粗胶囊轨道 + 大喇叭
                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill").font(.system(size: 12))
                    VolumeView().frame(height: 32)
                    Image(systemName: "speaker.wave.3.fill").font(.system(size: 15))
                }.foregroundStyle(.white.opacity(0.55))
                // 底部一行（Apple Music 式）：左下音频输出选择，右下倍速/定时/选集/下载紧凑图标
                HStack(alignment: .center, spacing: 8) {
                    // 左下：路由选择器 + 当前输出设备名，点按弹出系统输出选择
                    HStack(spacing: 6) {
                        RoutePickerView()
                            .frame(width: 30, height: 30)
                        Text(outputName)
                            .font(.system(size: 15, weight: .medium))
                            .lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: 104, alignment: .leading)
                    }
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(height: 48)
                    .accessibilityLabel("音频输出，当前 \(outputName)，点按切换")
                    Spacer(minLength: 8)
                    // 右下：四个紧凑小图标靠右对齐
                    HStack(alignment: .center, spacing: 2) {
                        Menu {
                            ForEach([Float(0.75), Float(1.0), Float(1.25), Float(1.5), Float(2.0)], id: \.self) { r in
                                Button { player.setRate(r) } label: {
                                    if player.rate == r {
                                        Label("\(r, specifier: "%.2g")×", systemImage: "checkmark")
                                    } else { Text("\(r, specifier: "%.2g")×") }
                                }
                            }
                        } label: {
                            bottomItem("speedometer", "\(String(format: "%.2g", player.rate))×",
                                       active: player.rate != 1.0)
                        }
                        .accessibilityLabel("倍速，当前 \(String(format: "%.2g", player.rate)) 倍")
                        // TimelineView 让暂停时定时剩余分钟也能自己刷新，不依赖播放进度
                        TimelineView(.periodic(from: .now, by: 20)) { _ in
                            Menu {
                                Button("关闭") { player.setSleep(0) }
                                Button("15 分钟") { player.setSleep(15) }
                                Button("30 分钟") { player.setSleep(30) }
                                Button("60 分钟") { player.setSleep(60) }
                                Button("本集结束") { player.setSleep(-1) }
                            } label: {
                                bottomItem(player.sleepMinutes != 0 ? "moon.zzz.fill" : "moon.zzz",
                                           sleepLabel, active: player.sleepMinutes != 0)
                            }
                            .accessibilityLabel("睡眠定时，\(sleepLabel)")
                        }
                        Button { withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { showChapters = true } } label: {
                            bottomItem("list.bullet", "选集")
                        }
                        .buttonStyle(PressScaleButtonStyle())
                        .accessibilityLabel("选集")
                        Button { player.downloadCurrent() } label: {
                            bottomItem(currentDownloaded ? "checkmark.circle.fill" : "arrow.down.circle",
                                       player.downloading ? "下载中" : (currentDownloaded ? "已下载" : "下载"),
                                       active: currentDownloaded || player.downloading,
                                       downloading: player.downloading)
                        }
                        .buttonStyle(PressScaleButtonStyle())
                        .accessibilityLabel(player.downloading ? "下载中" : (currentDownloaded ? "本集已下载" : "下载本集"))
                    }
                }
                .padding(.top, 14)
                // 固定高度占位：下载提示出现/消失时底部行不上下跳
                Text(player.downloadMsg.isEmpty ? " " : player.downloadMsg)
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                    .frame(height: 16)
                    .animation(.easeInOut(duration: 0.25), value: player.downloadMsg)
                Spacer(minLength: 10)
            }
            .padding(.horizontal, 28)
            .opacity(appeared ? 1 : 0)
            .scaleEffect(appeared ? 1 : 0.96)
            .offset(y: dragOffset + (appeared ? 0 : 30))
        }
        // 下滑关闭（竖直为主才触发，不抢进度条横拖）
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { v in
                    if v.translation.height > 0 && v.translation.height > abs(v.translation.width) * 1.4 {
                        dragOffset = v.translation.height
                    }
                }
                .onEnded { v in
                    if dragOffset > 120 || v.predictedEndTranslation.height > 260 {
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { dragOffset = 0 }
                    }
                }
        )
        .onAppear {
            refreshOutputName()
            dragValue = player.progress
            withAnimation(.spring(response: 0.55, dampingFraction: 0.85)) { appeared = true }
        }
        .task(id: player.book?.cover ?? "") {
            // 封面主色取色：用降采样缓存图算一次，换书才重算
            guard let cover = player.book?.cover, !cover.isEmpty,
                  let img = await CoverImageLoader.shared.image(cover, maxPixel: 200),
                  let rgb = extractDominantColor(from: img) else { return }
            coverRGB = rgb
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            refreshOutputName()
        }
        .onChange(of: player.progress) { _, newValue in
            if !dragging { dragValue = newValue }
        }
        .sheet(isPresented: $showChapters) {
            NavigationStack {
                ScrollView {
                    if let book = player.book {
                        ChapterPickerView(book: book,
                                          chapters: sheetChapters.isEmpty ? player.chapters : sheetChapters,
                                          player: player, store: store) { i in
                            if player.chapters.isEmpty { player.chapters = sheetChapters }
                            player.playChapter(at: i)
                            showChapters = false
                        }.padding()
                        .opacity(sheetAppeared ? 1 : 0)
                        .offset(y: sheetAppeared ? 0 : 20)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { sheetAppeared = true } }
                .onDisappear { sheetAppeared = false }
                .navigationTitle("选集")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") { showChapters = false }
                    }
                }
                .task {
                    if player.chapters.isEmpty, let book = player.book {
                        sheetChapters = await fetchChapters(book.id)
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}
