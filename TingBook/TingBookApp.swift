import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import UniformTypeIdentifiers
import ImageIO
import JavaScriptCore
import Network

// 版本号：打包时由 GitHub run_number 自动递增注入（1.0.<run_number>，build 号同值）。
// 读不到（旧包/异常）显示未知，不崩。主人靠它确认装的是不是新版。
enum AppVersion {
    static var short: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "未知"
    }
    static var build: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "未知"
    }
    static var text: String { "版本 \(short) (\(build))" }
}

@main struct TingBookApp: App {
    init() {
        // 全局黑白灰强调色：UIKit 控件（开关/弹窗按钮等）不再用系统蓝色，
        // 灵动岛/锁屏媒体按钮也随 App 强调色走黑白。
        UIView.appearance().tintColor = .label
        UISwitch.appearance().onTintColor = .label
    }
    var body: some Scene { WindowGroup { RootView().tint(.primary) } }
}

// MARK: - Models

struct Book: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let title: String
    let cover: String
    let author: String
    var count: Int = 0
    var intro: String = ""
    var sourceId: String? = nil
    var sourceName: String? = nil
    enum CodingKeys: String, CodingKey { case id, title, cover, author, count, intro, sourceId, sourceName }
    init(id: String, title: String, cover: String, author: String, count: Int = 0, intro: String = "", sourceId: String? = nil, sourceName: String? = nil) {
        self.id = id; self.title = title; self.cover = cover; self.author = author; self.count = count; self.intro = intro; self.sourceId = sourceId; self.sourceName = sourceName
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
        intro = try c.decodeIfPresent(String.self, forKey: .intro) ?? ""
        sourceId = try c.decodeIfPresent(String.self, forKey: .sourceId)
        sourceName = try c.decodeIfPresent(String.self, forKey: .sourceName)
    }
}
struct Chapter: Identifiable, Hashable, Codable, Sendable { let id: Int; let title: String; var duration: Double = 0; var url: String = "" }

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

// MARK: - 通用书源规则引擎（Legado 规则子集）
//
// App 不自带任何书源：所有站点地址、分类、接口和解析规则都来自用户导入的
// 书源 JSON，引擎只按源里写的规则发请求、取字段。删掉导入的源，App 就没有
// 任何可用的站点信息。支持的规则子集：
// - URL 模板 {{key}} / {{page}}，URL 后跟 ,{"method":"POST","body":"..."} 选项
// - JSON 规则 $.a.b[*] / $.field / 模板 https://…/{{$.id}}
// - HTML 规则 class.xxx / tag.xxx / tag.p.0 / 链式 class.a@tag.li /
//   @text @href @src @html / ##正则##替换
// - @js: 规则（JavaScriptCore，注入 result 与 baseUrl）

enum SourceTestStatus: String, Codable, Equatable, Sendable {
    case available
    case slow
    case suspectedInvalid
    case timeout
    case invalid

    var label: String {
        switch self {
        case .available: return "可用"
        case .slow: return "慢"
        case .suspectedInvalid: return "疑似失效"
        case .timeout: return "超时"
        case .invalid: return "不可用"
        }
    }
    var isFailure: Bool {
        self == .invalid || self == .timeout || self == .suspectedInvalid
    }
}

/// 书源列表条目：可导入多个源并存，所有合法源默认参与推荐与搜索。
struct SourceItem: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var content: String
    var importedAt: Date
    var enabled: Bool = true
    var alias: String? = nil
    var isPinned: Bool = false
    var lastTestStatus: SourceTestStatus? = nil
    var lastTestLatencyMs: Int? = nil
    var lastTestedAt: Date? = nil
    enum CodingKeys: String, CodingKey {
        case id, name, content, importedAt, enabled, alias, isPinned, lastTestStatus, lastTestLatencyMs, lastTestedAt
    }
    init(id: String, name: String, content: String, importedAt: Date,
         enabled: Bool = true, alias: String? = nil, isPinned: Bool = false,
         lastTestStatus: SourceTestStatus? = nil, lastTestLatencyMs: Int? = nil, lastTestedAt: Date? = nil) {
        self.id = id; self.name = name; self.content = content; self.importedAt = importedAt
        self.enabled = enabled; self.alias = alias; self.isPinned = isPinned
        self.lastTestStatus = lastTestStatus; self.lastTestLatencyMs = lastTestLatencyMs; self.lastTestedAt = lastTestedAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        content = try c.decode(String.self, forKey: .content)
        importedAt = try c.decodeIfPresent(Date.self, forKey: .importedAt) ?? Date()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        alias = try c.decodeIfPresent(String.self, forKey: .alias)
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        lastTestStatus = try c.decodeIfPresent(SourceTestStatus.self, forKey: .lastTestStatus)
        lastTestLatencyMs = try c.decodeIfPresent(Int.self, forKey: .lastTestLatencyMs)
        lastTestedAt = try c.decodeIfPresent(Date.self, forKey: .lastTestedAt)
    }
    /// 优先显示备注名
    var displayName: String {
        let a = (alias ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? name : a
    }
    /// 内容能否被规则引擎解析（格式合法的书源才可参与搜索和推荐）
    var isValid: Bool { LegadoSource.parse(content) != nil }
    var statusLabel: String { isValid ? "已启用" : "格式不支持" }
}

struct SearchBookGroup: Identifiable, Hashable, Sendable {
    var id: String
    var primary: Book
    var variants: [Book]
    var sourceNames: [String]
}

/// 解析后的书源：全部字段来自导入的源 JSON，代码里不写任何站点信息。
struct LegadoSource: Sendable {
    var name: String
    var baseUrl: String
    var headers: [String: String]
    var searchUrl: String
    var explore: [(String, String)] // (分类名, URL 模板)
    var ruleSearch: [String: String]
    var ruleExplore: [String: String]
    var ruleBookInfo: [String: String]
    var ruleToc: [String: String]
    var ruleContent: [String: String]

    /// 解析源内容（JSON 对象或数组取第一个）。缺 searchUrl / ruleSearch.bookList
    /// 等关键字段时返回 nil，表示源格式不支持。
    // 解析缓存：isValid/sourceActive 在界面刷新时被反复调用，避免每次重解析源 JSON
    private static var parseCache: [String: LegadoSource] = [:]
    private static var parseInvalid: Set<String> = []
    private static let parseLock = NSLock()
    static func parse(_ content: String) -> LegadoSource? {
        parseLock.lock()
        if let hit = parseCache[content] { parseLock.unlock(); return hit }
        if parseInvalid.contains(content) { parseLock.unlock(); return nil }
        parseLock.unlock()
        let result = parseUncached(content)
        parseLock.lock()
        if parseCache.count + parseInvalid.count > 16 { parseCache.removeAll(); parseInvalid.removeAll() }
        if let result { parseCache[content] = result } else { parseInvalid.insert(content) }
        parseLock.unlock()
        return result
    }
    private static func parseUncached(_ content: String) -> LegadoSource? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(content.utf8)) else { return nil }
        let dict: [String: Any]?
        if let arr = obj as? [[String: Any]] { dict = arr.first }
        else { dict = obj as? [String: Any] }
        guard let d = dict else { return nil }
        func str(_ key: String) -> String { (d[key] as? String) ?? "" }
        func rules(_ key: String) -> [String: String] {
            guard let r = d[key] as? [String: Any] else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in r {
                if let s = v as? String { out[k] = s }
                else if let n = v as? NSNumber { out[k] = n.stringValue }
            }
            return out
        }
        let searchUrl = str("searchUrl").trimmingCharacters(in: .whitespacesAndNewlines)
        let ruleSearch = rules("ruleSearch")
        guard !searchUrl.isEmpty, !(ruleSearch["bookList"] ?? "").isEmpty else { return nil }
        // header 可能是 JSON 字符串，也可能是对象
        var headers: [String: String] = [:]
        if let hs = d["header"] as? String,
           let hd = try? JSONSerialization.jsonObject(with: Data(hs.utf8)) as? [String: Any] {
            for (k, v) in hd { if let s = v as? String { headers[k] = s } }
        } else if let hd = d["header"] as? [String: Any] {
            for (k, v) in hd { if let s = v as? String { headers[k] = s } }
        }
        // exploreUrl：每行「分类名::URL」，也兼容 JSON 数组字符串
        var explore: [(String, String)] = []
        let exploreRaw = str("exploreUrl").trimmingCharacters(in: .whitespacesAndNewlines)
        if exploreRaw.hasPrefix("["),
           let arr = try? JSONSerialization.jsonObject(with: Data(exploreRaw.utf8)) as? [[String: Any]] {
            for item in arr {
                let title = (item["title"] as? String) ?? "推荐"
                let url = (item["url"] as? String) ?? ""
                if !url.isEmpty { explore.append((title, url)) }
            }
        } else if !exploreRaw.isEmpty {
            for line in exploreRaw.components(separatedBy: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { continue }
                if let r = t.range(of: "::") {
                    explore.append((String(t[..<r.lowerBound]), String(t[r.upperBound...])))
                } else {
                    explore.append(("推荐", t))
                }
            }
        }
        return LegadoSource(name: str("bookSourceName"),
                            baseUrl: str("bookSourceUrl"),
                            headers: headers,
                            searchUrl: searchUrl,
                            explore: explore,
                            ruleSearch: ruleSearch,
                            ruleExplore: rules("ruleExplore"),
                            ruleBookInfo: rules("ruleBookInfo"),
                            ruleToc: rules("ruleToc"),
                            ruleContent: rules("ruleContent"))
    }
}

/// 按书所属书源解析出 LegadoSource（兼容旧数据无 sourceId 时按 baseUrl 匹配或取首个启用源）
func resolveSourceItem(for book: Book?) -> SourceItem? {
    let sources = Store.shared.sources
    if let sid = book?.sourceId, !sid.isEmpty,
       let hit = sources.first(where: { $0.id == sid && $0.isValid }) {
        return hit
    }
    if let bid = book?.id, !bid.isEmpty {
        if let hit = sources.first(where: { item in
            guard item.isValid, let base = LegadoSource.parse(item.content)?.baseUrl, !base.isEmpty else { return false }
            return bid.hasPrefix(base)
        }) {
            return hit
        }
    }
    return Store.shared.enabledSources.first ?? sources.first(where: { $0.isValid })
}

func legadoSource(for book: Book?) -> LegadoSource? {
    guard let item = resolveSourceItem(for: book) else { return nil }
    return LegadoSource.parse(item.content)
}

func decodeHTMLEntities(_ text: String) -> String {
    if !text.contains("&") { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var s = text
    let pairs = [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
                 ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")]
    for (a, b) in pairs { s = s.replacingOccurrences(of: a, with: b) }
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 正则编译缓存：同一规则反复求值时不重复编译
private var regexCache: [String: NSRegularExpression] = [:]
private let regexLock = NSLock()
func cachedRegex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
    let key = pattern + "\u{1}" + String(options.rawValue)
    regexLock.lock(); defer { regexLock.unlock() }
    if let hit = regexCache[key] { return hit }
    guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
    if regexCache.count > 64 { regexCache.removeAll() }
    regexCache[key] = re
    return re
}

/// 返回每条匹配的捕获组数组（第 0 组为整段匹配）
func regexGroups(_ pattern: String, _ text: String) -> [[String]] {
    guard let re = cachedRegex(pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
        (0..<m.numberOfRanges).map { i in
            m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i))
        }
    }
}

// MARK: 轻量 HTML DOM（够用即可，不引第三方库）

final class HTMLElement {
    var tag: String
    var attrs: [String: String] = [:]
    var children: [HTMLElement] = []
    var text: String = ""       // #text 节点的原文
    var outerHTML: String = ""  // 元素在原文中的完整片段
    var innerHTML: String = ""
    init(tag: String) { self.tag = tag }

    private var cachedClassList: [String]?
    var classList: [String] {
        if let cachedClassList { return cachedClassList }
        let list = (attrs["class"] ?? "").split(separator: " ").map(String.init)
        cachedClassList = list
        return list
    }
    private var cachedTextContent: String?
    /// 全部后代文本（去标签、解实体、合并空白，结果缓存）
    var textContent: String {
        if tag == "#text" { return text }
        if let cachedTextContent { return cachedTextContent }
        let joined = children.map { $0.textContent }.joined(separator: " ")
        let collapsed = cachedRegex("\\s+").map {
            $0.stringByReplacingMatches(in: joined, range: NSRange(location: 0, length: (joined as NSString).length), withTemplate: " ")
        } ?? joined
        let result = decodeHTMLEntities(collapsed)
        cachedTextContent = result
        return result
    }
    func descendants(matching step: HTMLSelectorStep) -> [HTMLElement] {
        var out: [HTMLElement] = []
        for child in children {
            if child.tag != "#text" {
                if step.matches(child) { out.append(child) }
                out.append(contentsOf: child.descendants(matching: step))
            }
        }
        return out
    }
}

struct HTMLSelectorStep {
    var kind: String // class / tag / id
    var value: String
    var index: Int? = nil
    var parts: [String] = [] // class 选择器预拆分，匹配时不重复 split
    func matches(_ el: HTMLElement) -> Bool {
        switch kind {
        case "class": return parts.allSatisfy { el.classList.contains($0) }
        case "id": return el.attrs["id"] == value
        default: return el.tag == value.lowercased()
        }
    }
    /// 解析一步选择器：class.xxx / tag.p.0（第 N 个）/ id.xxx / .xxx / #xxx / 纯标签名
    static func parse(_ raw: String) -> HTMLSelectorStep? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return nil }
        if s.hasPrefix(".") { let v = String(s.dropFirst()); return HTMLSelectorStep(kind: "class", value: v, parts: v.split(separator: ".").map(String.init)) }
        if s.hasPrefix("#") { return HTMLSelectorStep(kind: "id", value: String(s.dropFirst())) }
        let parts = s.split(separator: ".").map(String.init)
        guard let head = parts.first else { return nil }
        if ["class", "tag", "id"].contains(head), parts.count >= 2 {
            var rest = Array(parts.dropFirst())
            var index: Int? = nil
            if rest.count >= 2, let n = Int(rest.last ?? "") {
                index = n
                rest = Array(rest.dropLast())
            }
            return HTMLSelectorStep(kind: head, value: rest.joined(separator: "."), index: index, parts: head == "class" ? rest : [])
        }
        return HTMLSelectorStep(kind: "tag", value: head)
    }
}

/// 把 HTML 片段解析成 DOM 树（容错：标签不闭合/错位不崩溃）
func parseHTML(_ html: String) -> HTMLElement {
    let root = HTMLElement(tag: "#root")
    root.outerHTML = html
    root.innerHTML = html
    let voidTags: Set<String> = ["img", "br", "hr", "input", "meta", "link", "source", "area", "base", "col", "embed", "track", "wbr"]
    let ns = html as NSString
    var stack: [(el: HTMLElement, outerStart: Int, innerStart: Int)] = [(root, 0, 0)]
    var pos = 0
    func appendText(_ from: Int, to: Int) {
        guard to > from else { return }
        let node = HTMLElement(tag: "#text")
        node.text = ns.substring(with: NSRange(location: from, length: to - from))
        node.outerHTML = node.text
        stack.last?.el.children.append(node)
    }
    while pos < ns.length {
        let lt = ns.range(of: "<", options: [], range: NSRange(location: pos, length: ns.length - pos))
        if lt.location == NSNotFound {
            appendText(pos, to: ns.length)
            break
        }
        appendText(pos, to: lt.location)
        // 找标签结束的 >（跳过引号内的 >）
        var i = lt.location + 1
        var quote: unichar = 0
        while i < ns.length {
            let c = ns.character(at: i)
            if quote != 0 {
                if c == quote { quote = 0 }
            } else if c == 34 || c == 39 { // " 或 '
                quote = c
            } else if c == 62 { // >
                break
            }
            i += 1
        }
        if i >= ns.length { break }
        let tagEnd = i + 1
        let inside = ns.substring(with: NSRange(location: lt.location + 1, length: i - lt.location - 1))
            .trimmingCharacters(in: .whitespaces)
        pos = tagEnd
        if inside.hasPrefix("!") || inside.hasPrefix("?") { continue } // 注释/声明
        if inside.hasPrefix("/") {
            // 闭合标签：弹栈到匹配的开标签（容错错位）
            let name = inside.dropFirst().split(separator: " ").first.map(String.init)?.lowercased() ?? ""
            if let idx = stack.lastIndex(where: { $0.el.tag == name }), idx > 0 {
                while stack.count > idx {
                    let frame = stack.removeLast()
                    frame.el.innerHTML = ns.substring(with: NSRange(location: frame.innerStart,
                                                                     length: max(0, lt.location - frame.innerStart)))
                    frame.el.outerHTML = ns.substring(with: NSRange(location: frame.outerStart,
                                                                     length: tagEnd - frame.outerStart))
                }
            }
            continue
        }
        let selfClosing = inside.hasSuffix("/")
        let body = selfClosing ? String(inside.dropLast()) : inside
        let name = body.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
        if name.isEmpty { continue }
        let el = HTMLElement(tag: name)
        for m in regexGroups(#"([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#, body) where m.count >= 5 {
            el.attrs[m[1].lowercased()] = decodeHTMLEntities(m[2].isEmpty ? (m[3].isEmpty ? m[4] : m[3]) : m[2])
        }
        stack.last?.el.children.append(el)
        if voidTags.contains(name) || selfClosing {
            el.outerHTML = ns.substring(with: NSRange(location: lt.location, length: tagEnd - lt.location))
            el.innerHTML = ""
        } else {
            stack.append((el, lt.location, tagEnd))
        }
    }
    // 未闭合的标签：补齐片段
    while stack.count > 1 {
        let frame = stack.removeLast()
        frame.el.innerHTML = ns.substring(with: NSRange(location: frame.innerStart,
                                                         length: max(0, ns.length - frame.innerStart)))
        frame.el.outerHTML = ns.substring(with: NSRange(location: frame.outerStart,
                                                         length: ns.length - frame.outerStart))
    }
    return root
}

// MARK: 规则求值

enum RuleContext {
    case json(Any)
    case html(String)
    /// @js: 里 result 的初始值：JSON 转字符串，HTML/纯文本用原文
    var rawString: String {
        switch self {
        case .json(let v): return RuleEngine.stringify(v)
        case .html(let s): return s
        }
    }
}

struct RuleEngine {
    let source: LegadoSource

    static func stringify(_ v: Any) -> String {
        if let s = v as? String { return s }
        if v is NSNull { return "" }
        if let n = v as? NSNumber {
            let d = n.doubleValue
            if d == d.rounded() && abs(d) < 1e15 { return String(Int(d)) }
            return n.stringValue
        }
        if let data = try? JSONSerialization.data(withJSONObject: v),
           let s = String(data: data, encoding: .utf8) { return s }
        return "\(v)"
    }

    /// 响应文本 -> 上下文：能解析成 JSON 对象/数组就按 JSON，否则按 HTML/纯文本
    func context(from text: String) -> RuleContext {
        if let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
           obj is [String: Any] || obj is [Any] {
            return .json(obj)
        }
        return .html(text)
    }

    // JSON 路径 $.a.b[*] / $.a[0] / $.field
    func jsonValues(_ path: String, in root: Any) -> [Any] {
        var values: [Any] = [root]
        let tokens = regexGroups(#"([A-Za-z0-9_]+)|\[(\*|\d+)\]"#, String(path.dropFirst()))
        for tok in tokens where tok.count >= 3 {
            var next: [Any] = []
            if !tok[1].isEmpty {
                for v in values {
                    if let d = v as? [String: Any], let hit = d[tok[1]] { next.append(hit) }
                }
            } else if tok[2] == "*" {
                for v in values {
                    if let a = v as? [Any] { next.append(contentsOf: a) }
                    else if let d = v as? [String: Any] { next.append(contentsOf: d.values) }
                }
            } else if let idx = Int(tok[2]) {
                for v in values {
                    if let a = v as? [Any], a.indices.contains(idx) { next.append(a[idx]) }
                }
            }
            values = next
            if values.isEmpty { break }
        }
        return values
    }

    /// 模板字符串里的 {{$.field}} 用当前 JSON 对象填充
    func fillTemplate(_ template: String, ctx: RuleContext, base: String = "") -> String {
        var out = template
        for m in regexGroups(#"\{\{(\$\.[^}]+)\}\}"#, template) where m.count >= 2 {
            var value = ""
            if case .json(let root) = ctx {
                value = jsonValues(m[1], in: root).first.map(RuleEngine.stringify) ?? ""
            }
            if value.isEmpty {
                // 详情 JSON 没带 id 等字段时，用详情页地址最后一段兜底填充
                let path = base.split(separator: ",").first.map(String.init) ?? base
                value = path.split(separator: "/").last.map(String.init) ?? ""
            }
            out = out.replacingOccurrences(of: m[0], with: value)
        }
        return out
    }

    /// HTML 选择器链求值：返回命中的元素列表
    func selectElements(_ steps: [HTMLSelectorStep], in html: String) -> [HTMLElement] {
        var current = [parseHTML(html)]
        for step in steps {
            var next: [HTMLElement] = []
            for el in current {
                let matches = el.descendants(matching: step)
                if let idx = step.index {
                    if matches.indices.contains(idx) { next.append(matches[idx]) }
                } else {
                    next.append(contentsOf: matches)
                }
            }
            current = next
            if current.isEmpty { break }
        }
        return current
    }

    /// 相对地址补全为绝对地址（保留 ,{...} 请求选项后缀不动）
    func resolveURL(_ raw: String, base: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "" }
        var urlPart = t
        var suffix = ""
        if let r = t.range(of: ",{") {
            urlPart = String(t[..<r.lowerBound])
            suffix = String(t[r.lowerBound...])
        }
        if urlPart.hasPrefix("http://") || urlPart.hasPrefix("https://") { return t }
        let baseString = base.isEmpty ? source.baseUrl : base
        if urlPart.hasPrefix("//") {
            let scheme = baseString.hasPrefix("https") ? "https:" : "http:"
            return scheme + urlPart + suffix
        }
        if let baseURL = URL(string: baseString),
           let resolved = URL(string: urlPart.replacingOccurrences(of: " ", with: "%20"), relativeTo: baseURL) {
            return resolved.absoluteString + suffix
        }
        return t
    }

    /// 单条规则求值为字符串（支持 ##替换、@js:、模板、JSON、HTML 选择器链）
    func eval(_ rule: String, ctx: RuleContext, base: String) -> String {
        let r = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.isEmpty { return "" }
        if let jsRange = r.range(of: "@js:") {
            let head = String(r[..<jsRange.lowerBound])
            let code = String(r[jsRange.upperBound...])
            let result = head.isEmpty ? ctx.rawString : eval(head, ctx: ctx, base: base)
            return runJS(code, result: result, baseUrl: base)
        }
        if r.contains("##") {
            let parts = r.components(separatedBy: "##")
            var value = eval(parts[0], ctx: ctx, base: base)
            var i = 1
            while i < parts.count {
                let pattern = parts[i]
                let replacement = i + 1 < parts.count ? parts[i + 1] : ""
                if !pattern.isEmpty,
                   let re = cachedRegex(pattern) {
                    value = re.stringByReplacingMatches(
                        in: value, range: NSRange(location: 0, length: (value as NSString).length),
                        withTemplate: replacement)
                }
                i += 2
            }
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if r.contains("{{$.") { return fillTemplate(r, ctx: ctx, base: base) }
        if r.hasPrefix("$") {
            guard case .json(let root) = ctx else { return "" }
            return jsonValues(r, in: root).first.map(RuleEngine.stringify) ?? ""
        }
        // HTML 选择器链：class.a@tag.li@text
        guard case .html(let html) = ctx else { return "" }
        let (steps, attr) = selectorChain(r)
        guard let el = selectElements(steps, in: html).first else { return "" }
        return attributeValue(el, attr: attr, base: base)
    }

    /// 解析 HTML 选择器链为步骤 + 末尾属性名（eval/evalAll 共用）
    func selectorChain(_ r: String) -> (steps: [HTMLSelectorStep], attr: String) {
        let segments = r.split(separator: "@").map(String.init)
        var steps: [HTMLSelectorStep] = []
        var attr = "text"
        for (i, seg) in segments.enumerated() {
            let isSelector = seg.hasPrefix("class.") || seg.hasPrefix("tag.") || seg.hasPrefix("id.")
                || seg.hasPrefix(".") || seg.hasPrefix("#")
            if i == segments.count - 1 && !isSelector && !steps.isEmpty {
                attr = seg.lowercased()
            } else if let step = HTMLSelectorStep.parse(seg) {
                steps.append(step)
            }
        }
        return (steps, attr)
    }

    func attributeValue(_ el: HTMLElement, attr: String, base: String) -> String {
        switch attr {
        case "text", "owntext": return el.textContent
        case "html": return el.innerHTML
        case "href", "src": return resolveURL(el.attrs[attr] ?? "", base: base)
        default:
            let v = el.attrs[attr] ?? ""
            return (attr.hasSuffix("src") || attr.hasSuffix("href")) ? resolveURL(v, base: base) : v
        }
    }

    /// 列表规则求值（bookList / chapterList）：切分成逐项上下文
    func evalList(_ rule: String, ctx: RuleContext, base: String) -> [RuleContext] {
        let r = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.isEmpty { return [] }
        if r.hasPrefix("$") {
            guard case .json(let root) = ctx else { return [] }
            return jsonValues(r, in: root).map { .json($0) }
        }
        guard case .html(let html) = ctx else { return [] }
        let steps = r.split(separator: "@").compactMap { HTMLSelectorStep.parse(String($0)) }
        return selectElements(steps, in: html).map { .html($0.outerHTML) }
    }

    /// 同一规则的全部命中值（nextTocUrl 分页候选等场景）
    func evalAll(_ rule: String, ctx: RuleContext, base: String) -> [String] {
        let r = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.isEmpty { return [] }
        if r.hasPrefix("$") {
            guard case .json(let root) = ctx else { return [] }
            return jsonValues(r, in: root).map(RuleEngine.stringify)
        }
        guard case .html(let html) = ctx else { return [] }
        let (steps, attr) = selectorChain(r)
        return selectElements(steps, in: html).map { attributeValue($0, attr: attr, base: base) }
    }

    /// @js: 规则：注入 result / baseUrl，返回值转字符串；失败返回原 result 兜底
    func runJS(_ code: String, result: String, baseUrl: String) -> String {
        guard let js = JSContext() else { return result }
        js.setObject(result, forKeyedSubscript: "result" as NSString)
        js.setObject(baseUrl, forKeyedSubscript: "baseUrl" as NSString)
        guard let value = js.evaluateScript(code),
              !value.isUndefined, !value.isNull,
              let s = value.toString() else { return result }
        return s
    }

    // MARK: 请求

    /// URL 模板 + 选项拼请求：{{key}}（URL 里编码、body 里原文）、{{page}}；
    /// 模板可跟 ,{"method":"POST","body":"...","headers":{...}} 选项
    func makeRequest(template: String, key: String = "", page: Int = 1, base: String = "") -> URLRequest? {
        var urlPart = template
        var options: [String: Any] = [:]
        if let r = template.range(of: ",{") {
            urlPart = String(template[..<r.lowerBound])
            var optJSON = "{" + String(template[r.upperBound...])
            let keyEscaped = key.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            optJSON = optJSON.replacingOccurrences(of: "{{key}}", with: keyEscaped)
                .replacingOccurrences(of: "{{page}}", with: String(page))
            if let parsed = try? JSONSerialization.jsonObject(with: Data(optJSON.utf8)) as? [String: Any] {
                options = parsed
            }
        }
        let keyEncoded = key.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? key
        urlPart = urlPart.replacingOccurrences(of: "{{key}}", with: keyEncoded)
            .replacingOccurrences(of: "{{page}}", with: String(page))
        let absolute = resolveURL(urlPart, base: base)
        guard let url = URL(string: absolute.replacingOccurrences(of: " ", with: "%20")) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        for (k, v) in source.headers { req.setValue(v, forHTTPHeaderField: k) }
        if let extra = options["headers"] as? [String: Any] {
            for (k, v) in extra { if let s = v as? String { req.setValue(s, forHTTPHeaderField: k) } }
        }
        if let method = options["method"] as? String, !method.isEmpty {
            req.httpMethod = method.uppercased()
        }
        if let body = options["body"] as? String, !body.isEmpty {
            if req.httpMethod == nil || req.httpMethod == "GET" { req.httpMethod = "POST" }
            req.httpBody = Data(body.utf8)
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                let trimmed = body.trimmingCharacters(in: .whitespaces)
                req.setValue(trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
                             ? "application/json" : "application/x-www-form-urlencoded",
                             forHTTPHeaderField: "Content-Type")
            }
        }
        return req
    }

    private static let searchSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 5
        return URLSession(configuration: cfg)
    }()
    private static let testSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 5
        return URLSession(configuration: cfg)
    }()

    func decodeResponseText(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gb) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    /// 带状态码与超时标记的请求（供测源与限时搜索使用）
    func fetchTextDetailed(template: String, key: String = "", page: Int = 1, base: String = "",
                           timeout: TimeInterval? = nil, useTestSession: Bool = false) async -> (text: String, finalUrl: String, statusCode: Int, timedOut: Bool)? {
        guard var req = makeRequest(template: template, key: key, page: page, base: base) else { return nil }
        if let timeout { req.timeoutInterval = timeout }
        let session: URLSession = useTestSession ? Self.testSession : (timeout != nil ? Self.searchSession : URLSession.shared)
        do {
            let (data, response) = try await session.data(for: req)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
            let finalUrl = response.url?.absoluteString ?? req.url?.absoluteString ?? base
            return (decodeResponseText(data), finalUrl, statusCode, false)
        } catch let err as URLError where err.code == .timedOut {
            return ("", req.url?.absoluteString ?? base, 0, true)
        } catch {
            return nil
        }
    }

    /// 按模板发请求，返回 (响应文本, 最终 URL)
    func fetchText(template: String, key: String = "", page: Int = 1, base: String = "") async -> (String, String)? {
        guard let res = await fetchTextDetailed(template: template, key: key, page: page, base: base),
              !res.timedOut else { return nil }
        return (res.text, res.finalUrl)
    }

    // MARK: 书单 / 章节 / 播放地址

    func parseBooks(text: String, finalUrl: String, rules: [String: String]) -> [Book] {
        let ctx = context(from: text)
        var seen = Set<String>()
        var books: [Book] = []
        for item in evalList(rules["bookList"] ?? "", ctx: ctx, base: finalUrl) {
            let name = decodeHTMLEntities(eval(rules["name"] ?? "", ctx: item, base: finalUrl))
            let bookUrl = resolveURL(eval(rules["bookUrl"] ?? "", ctx: item, base: finalUrl), base: finalUrl)
            guard !name.isEmpty, !bookUrl.isEmpty, !seen.contains(bookUrl) else { continue }
            seen.insert(bookUrl)
            var author = decodeHTMLEntities(eval(rules["author"] ?? "", ctx: item, base: finalUrl))
            if author.isEmpty {
                author = decodeHTMLEntities(eval(rules["kind"] ?? "", ctx: item, base: finalUrl))
            }
            let cover = resolveURL(eval(rules["coverUrl"] ?? "", ctx: item, base: finalUrl), base: finalUrl)
            let intro = decodeHTMLEntities(eval(rules["intro"] ?? "", ctx: item, base: finalUrl))
            // 集数：lastChapter 是纯数字或含「集」时取其中数字
            var count = 0
            let last = eval(rules["lastChapter"] ?? "", ctx: item, base: finalUrl)
            if last.allSatisfy({ $0.isNumber }) || last.contains("集") {
                count = Int(regexGroups(#"(\d+)"#, last).first?.last ?? "") ?? 0
            }
            books.append(Book(id: bookUrl, title: name, cover: cover, author: author, count: count, intro: intro))
        }
        return books
    }

    func fetchExplore(template: String, sourceId: String? = nil, sourceName: String? = nil) async -> [Book]? {
        guard let (text, finalUrl) = await fetchText(template: template) else { return nil }
        let rules = (source.ruleExplore["bookList"] ?? "").isEmpty ? source.ruleSearch : source.ruleExplore
        return parseBooks(text: text, finalUrl: finalUrl, rules: rules).map { b in
            var copy = b; copy.sourceId = sourceId; copy.sourceName = sourceName; return copy
        }
    }

    func fetchSearch(keyword: String, sourceId: String? = nil, sourceName: String? = nil, timeout: TimeInterval? = nil) async -> [Book]? {
        let res: (text: String, finalUrl: String, statusCode: Int, timedOut: Bool)?
        if let timeout {
            res = await fetchTextDetailed(template: source.searchUrl, key: keyword, timeout: timeout)
        } else {
            res = await fetchTextDetailed(template: source.searchUrl, key: keyword)
        }
        guard let res, !res.timedOut, (200...299).contains(res.statusCode) else { return nil }
        return parseBooks(text: res.text, finalUrl: res.finalUrl, rules: source.ruleSearch).map { b in
            var copy = b; copy.sourceId = sourceId; copy.sourceName = sourceName; return copy
        }
    }

    /// 测源：真实发一次搜索（关键词 "三体"，5秒超时），校验拦截关键字与非空书籍结果
    func testSearch() async -> (status: SourceTestStatus, latencyMs: Int) {
        let start = Date()
        let timeout = SearchConfig.singleSourceTimeoutSeconds
        let res: (text: String, finalUrl: String, statusCode: Int, timedOut: Bool)? = await withTaskGroup(
            of: (text: String, finalUrl: String, statusCode: Int, timedOut: Bool)?.self
        ) { group in
            group.addTask {
                await self.fetchTextDetailed(template: self.source.searchUrl,
                                             key: SearchConfig.testKeyword,
                                             timeout: timeout,
                                             useTestSession: true)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return ("", "", 0, true)
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
        guard let res else { return (.invalid, ms) }
        if res.timedOut { return (.timeout, ms) }
        let blockKeywords = ["验证码", "请输入验证码", "内容已被屏蔽", "访问受限", "人机验证", "安全验证", "请完成验证"]
        if blockKeywords.contains(where: { res.text.contains($0) }) {
            return (.suspectedInvalid, ms)
        }
        guard (200...299).contains(res.statusCode) else { return (.invalid, ms) }
        let parsed = parseBooks(text: res.text, finalUrl: res.finalUrl, rules: source.ruleSearch)
        if parsed.isEmpty {
            return (.suspectedInvalid, ms)
        }
        return (ms > 2500 ? .slow : .available, ms)
    }

    /// 章节时长：优先源里写的 duration 规则，其次 JSON 通用字段（duration 等）
    func chapterDuration(item: RuleContext, base: String) -> Double {
        let ruled = eval(source.ruleToc["duration"] ?? "", ctx: item, base: base)
        if let d = parseDuration(ruled), d > 0 { return d }
        if case .json(let v) = item, let d = v as? [String: Any] {
            for key in ["duration", "durationSeconds", "timeLength", "length"] {
                if let n = d[key] as? NSNumber, n.doubleValue > 0 { return n.doubleValue }
                if let s = d[key] as? String, let parsed = parseDuration(s), parsed > 0 { return parsed }
            }
        }
        return 0
    }

    func parseDuration(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        if let d = Double(t) { return d }
        let parts = t.split(separator: ":").compactMap { Double($0) }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        return nil
    }

    /// 目录：先请求 bookUrl 详情页，ruleBookInfo.tocUrl 有值则去目录页，
    /// 无值则详情页本身就是目录页；nextTocUrl 自动翻全（上限 50 页、去重防循环）
    func fetchChapters(book: Book) async -> [Chapter] {
        await fetchChaptersWithIntro(book: book).chapters
    }

    /// 目录 + 简介：详情页用 ruleBookInfo.intro 解析简介（通用规则，不硬编码站点），
    /// 详情没取到时回退到列表带来的 intro
    func fetchChaptersWithIntro(book: Book) async -> (chapters: [Chapter], intro: String) {
        guard let (detailText, detailUrl) = await fetchText(template: book.id) else { return ([], book.intro) }
        var intro = decodeHTMLEntities(eval(source.ruleBookInfo["intro"] ?? "",
                                            ctx: context(from: detailText), base: detailUrl))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if intro.isEmpty { intro = book.intro }
        var tocText = detailText
        var tocUrl = detailUrl
        let tocRule = source.ruleBookInfo["tocUrl"] ?? ""
        if !tocRule.isEmpty {
            let target = resolveURL(eval(tocRule, ctx: context(from: detailText), base: detailUrl), base: detailUrl)
            if !target.isEmpty, target != detailUrl {
                guard let fetched = await fetchText(template: target, base: detailUrl) else { return ([], intro) }
                tocText = fetched.0
                tocUrl = fetched.1
            }
        }
        var chapters: [Chapter] = []
        var seenUrls = Set<String>()
        var visitedPages: Set<String> = [tocUrl]
        var pageText = tocText
        var pageUrl = tocUrl
        for _ in 0..<50 {
            let ctx = context(from: pageText)
            var added = 0
            for item in evalList(source.ruleToc["chapterList"] ?? "", ctx: ctx, base: pageUrl) {
                let name = decodeHTMLEntities(eval(source.ruleToc["chapterName"] ?? "", ctx: item, base: pageUrl))
                let url = resolveURL(eval(source.ruleToc["chapterUrl"] ?? "", ctx: item, base: pageUrl), base: pageUrl)
                guard !url.isEmpty, !seenUrls.contains(url) else { continue }
                seenUrls.insert(url)
                chapters.append(Chapter(id: chapters.count + 1,
                                        title: name.isEmpty ? "第 \(chapters.count + 1) 集" : name,
                                        duration: chapterDuration(item: item, base: pageUrl),
                                        url: url))
                added += 1
            }
            if added == 0 { break }
            // 下一页：nextTocUrl 的全部候选里挑第一个没访问过的
            let candidates = evalAll(source.ruleToc["nextTocUrl"] ?? "", ctx: ctx, base: pageUrl)
                .map { resolveURL($0, base: pageUrl) }
                .filter { !$0.isEmpty && !visitedPages.contains($0) }
            // 分页候选里优先选页码/偏移量刚好大于当前页的，避免跳到末页漏集
            func trailingNumber(_ u: String) -> Int? {
                regexGroups(#"(\d+)(?:\.\w+)?(?:\?.*)?$"#, u).first?.last.flatMap(Int.init)
            }
            let currentNumber = trailingNumber(pageUrl)
            let next = candidates
                .filter { c in
                    guard let cn = currentNumber, let n = trailingNumber(c) else { return true }
                    return n > cn
                }
                .min { (trailingNumber($0) ?? Int.max) < (trailingNumber($1) ?? Int.max) }
                ?? candidates.first
            guard let next else { break }
            visitedPages.insert(next)
            guard let fetched = await fetchText(template: next, base: pageUrl) else { break }
            pageText = fetched.0
            pageUrl = fetched.1
            visitedPages.insert(pageUrl)
        }
        return (chapters, intro)
    }

    /// 播放地址：请求 chapterUrl，ruleContent.content 提取最终音频直链
    /// （结果可能是 JSON 字段、纯文本直链或 <audio src> 包裹，统一抽 http(s) 地址）
    func fetchPlayURL(chapter: Chapter) async -> String? {
        guard !chapter.url.isEmpty,
              let (text, finalUrl) = await fetchText(template: chapter.url) else { return nil }
        let rule = source.ruleContent["content"] ?? ""
        let result = rule.isEmpty ? text : eval(rule, ctx: context(from: text), base: finalUrl)
        return extractAudioURL(result, base: finalUrl)
    }

    func extractAudioURL(_ result: String, base: String) -> String? {
        let t = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hit = regexGroups(#"(https?://[^\s"'<>]+)"#, t).first?.last {
            let cleaned = hit.trimmingCharacters(in: CharacterSet(charactersIn: ")]},.;"))
            if !cleaned.isEmpty { return cleaned }
        }
        // 相对路径直链
        if t.hasPrefix("/") || t.contains(".mp3") || t.contains(".m4a") || t.contains(".aac") {
            let resolved = resolveURL(t, base: base)
            if resolved.hasPrefix("http") { return resolved }
        }
        return nil
    }
}

// MARK: - 引擎入口（未导入源一律不发请求）

enum SearchConfig {
    static let maxConcurrentSourceRequests = 10
    static let singleSourceTimeoutSeconds: TimeInterval = 5.0
    static let testKeyword = "三体"
}

func resolveSourceItem(for book: Book?) -> SourceItem? {
    guard let book else { return nil }
    return Store.shared.source(for: book)
}

func legadoSource(for book: Book?) -> LegadoSource? {
    guard let item = resolveSourceItem(for: book) else { return nil }
    return LegadoSource.parse(item.content)
}

func fetchExploreBooks(template: String, sourceItem: SourceItem, timeout: TimeInterval = SearchConfig.singleSourceTimeoutSeconds) async -> [Book]? {
    guard let source = LegadoSource.parse(sourceItem.content) else { return nil }
    let engine = RuleEngine(source: source)
    return await withTaskGroup(of: [Book]?.self) { group in
        group.addTask {
            await engine.fetchExplore(template: template, sourceId: sourceItem.id, sourceName: sourceItem.displayName)
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
func fetchSearchBooks(keyword: String, sourceItem: SourceItem, timeout: TimeInterval = SearchConfig.singleSourceTimeoutSeconds) async -> [Book]? {
    guard let source = LegadoSource.parse(sourceItem.content) else { return nil }
    let engine = RuleEngine(source: source)
    return await withTaskGroup(of: [Book]?.self) { group in
        group.addTask {
            await engine.fetchSearch(keyword: keyword, sourceId: sourceItem.id, sourceName: sourceItem.displayName, timeout: timeout)
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
/// 章节列表缓存：按源（id+内容哈希）+ 书 id 隔离，内存 + 磁盘双层。
/// 打开选集先立即显示缓存，后台静默刷新新章，不闪骨架；刷新失败保留缓存。
enum ChapterCache {
    struct Entry: Codable {
        var chapters: [Chapter]
        var intro: String
        var savedAt: Date
    }
    private static var memory: [String: Entry] = [:]
    private static let lock = NSLock()
    private static func key(_ book: Book) -> String {
        let item = resolveSourceItem(for: book)
        let sourceId = item?.id ?? (book.sourceId ?? "")
        let content = item?.content ?? ""
        var hash: UInt64 = 1469598103934665603
        for b in (sourceId + "\u{1}" + content + "\u{1}" + book.id).utf8 {
            hash = (hash ^ UInt64(b)) &* 1099511628211
        }
        return String(hash, radix: 16)
    }
    private static var dir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let d = base.appendingPathComponent("ChapterCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    /// 同步读缓存（内存优先，其次磁盘）：选集页首帧就能显示，不等网络
    static func cached(_ book: Book) -> Entry? {
        let k = key(book)
        lock.lock()
        if let hit = memory[k] { lock.unlock(); return hit }
        lock.unlock()
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(k + ".json")),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              !entry.chapters.isEmpty else { return nil }
        lock.lock(); memory[k] = entry; lock.unlock()
        return entry
    }
    static func save(_ book: Book, chapters: [Chapter], intro: String) {
        guard !chapters.isEmpty else { return }
        let k = key(book)
        let entry = Entry(chapters: chapters, intro: intro, savedAt: Date())
        lock.lock()
        if memory.count > 30 { memory.removeAll() }
        memory[k] = entry
        lock.unlock()
        // 落盘放后台，不卡界面（几千集 JSON 编码也不占主线程）
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(entry) {
                try? data.write(to: dir.appendingPathComponent(k + ".json"), options: .atomic)
            }
        }
    }
    static var cacheBytes: Int {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).reduce(0) { sum, name in
            sum + (((try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path))?[.size] as? NSNumber)?.intValue ?? 0)
        }
    }
    static func clear() {
        lock.lock(); memory.removeAll(); lock.unlock()
        try? FileManager.default.removeItem(at: dir)
    }
}
func fetchChapters(_ book: Book) async -> [Chapter] {
    await fetchChaptersWithIntro(book).chapters
}
func fetchChaptersWithIntro(_ book: Book) async -> (chapters: [Chapter], intro: String) {
    guard let source = legadoSource(for: book) else { return ([], book.intro) }
    // 大书几千集的目录解析（HTML/JSON 规则求值）移后台线程，不卡选集页打开动画
    let result = await Task.detached(priority: .userInitiated) {
        await RuleEngine(source: source).fetchChaptersWithIntro(book: book)
    }.value
    if !result.chapters.isEmpty {
        ChapterCache.save(book, chapters: result.chapters, intro: result.intro)
    }
    return result
}
func fetchPlayURL(book: Book?, chapter: Chapter) async -> String? {
    guard let source = legadoSource(for: book) else { return nil }
    return await RuleEngine(source: source).fetchPlayURL(chapter: chapter)
}
/// 只有集号时（续播/下载兜底）：先拉目录找到对应集再取播放地址
func fetchPlayURL(book: Book, chapterId: Int) async -> String? {
    let list = await fetchChapters(book)
    guard let ch = list.first(where: { $0.id == chapterId }) else { return nil }
    return await fetchPlayURL(book: book, chapter: ch)
}

func documentsDir() -> URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
}
func localFileURL(bookId: String, chapterId: Int) -> URL {
    // bookId 现在是 bookUrl（可能很长），用稳定哈希做下载文件名
    var hash: UInt64 = 1469598103934665603
    for b in bookId.utf8 { hash = (hash ^ UInt64(b)) &* 1099511628211 }
    return documentsDir().appendingPathComponent("\(String(hash, radix: 16))-\(chapterId).m4a")
}
/// 集数缓存专用子目录（当前集边播边缓存 + 提前缓存下一集共用，统一管理）：
/// 与用户主动下载（Documents 根目录 .m4a）分开，不出现在「我的下载」列表；
/// 只保留当前集 + 提前缓存的下一集：听完/切走的集立即删，正在播的不删。
/// 用户手动下载在 Documents 根目录，不受这里清理影响。
func precacheDir() -> URL {
    let dir = documentsDir().appendingPathComponent("Precache", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
func precacheFileURL(bookId: String, chapterId: Int) -> URL {
    precacheDir().appendingPathComponent(localFileURL(bookId: bookId, chapterId: chapterId).lastPathComponent)
}
/// 清理集数缓存，只保留 keep 指定的文件（nil=全清；设置清缓存/清源时用）
func cleanupPrecache(keeping keep: URL? = nil) {
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(atPath: precacheDir().path)) ?? []
    for name in files {
        let url = precacheDir().appendingPathComponent(name)
        if let keep, url.path == keep.path { continue }
        try? fm.removeItem(at: url)
    }
}
/// 集数缓存占用字节数（设置「下载占用」包含它）
func precacheBytes() -> Int {
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(atPath: precacheDir().path)) ?? []
    return files.reduce(0) { sum, name in
        let attrs = try? fm.attributesOfItem(atPath: precacheDir().appendingPathComponent(name).path)
        return sum + ((attrs?[.size] as? NSNumber)?.intValue ?? 0)
    }
}
/// 集数缓存清理：只保留 protected 指定的文件（当前集 + 提前缓存的下一集），
/// 其余（听完/切走的集、旧书的缓存）立即删除，不再按最近几集保留。
func prunePrecache(protected: [URL] = []) {
    let fm = FileManager.default
    let keepPaths = Set(protected.map(\.path))
    let files = (try? fm.contentsOfDirectory(atPath: precacheDir().path)) ?? []
    for name in files {
        let url = precacheDir().appendingPathComponent(name)
        if keepPaths.contains(url.path) { continue }
        try? fm.removeItem(at: url)
    }
}
/// 删除某一集的缓存文件（播完停播时删刚听完的这集；手动下载不在此目录，不受影响）
func deletePrecache(bookId: String, chapterId: Int) {
    try? FileManager.default.removeItem(at: precacheFileURL(bookId: bookId, chapterId: chapterId))
}

// MARK: - 存储空间统计（真实文件大小，不估算造假）

func cachesDir() -> URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory
}
/// 递归统计目录真实占用字节
func directoryBytes(_ dir: URL) -> Int {
    let fm = FileManager.default
    guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
    var total = 0
    for case let url as URL in en {
        let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        if v?.isRegularFile == true { total += v?.fileSize ?? 0 }
    }
    return total
}
/// 听书占用：Documents + Caches 真实统计
func appStorageBytes() -> Int { directoryBytes(documentsDir()) + directoryBytes(cachesDir()) }
/// 手动下载占用：Documents 根目录 .m4a（不含集数缓存子目录）
func manualDownloadBytes() -> Int {
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(atPath: documentsDir().path)) ?? []
    return files.filter { $0.hasSuffix(".m4a") }.reduce(0) { sum, name in
        let attrs = try? fm.attributesOfItem(atPath: documentsDir().appendingPathComponent(name).path)
        return sum + ((attrs?[.size] as? NSNumber)?.intValue ?? 0)
    }
}
/// 音频缓存开关（默认开）：关=不缓存当前集/下一集
func audioCacheEnabled() -> Bool {
    UserDefaults.standard.object(forKey: "audioCacheEnabled") as? Bool ?? true
}
/// 音频缓存上限字节（设置可选 200MB/500MB/1GB/2GB，默认 500MB）
func audioCacheLimitBytes() -> Int {
    let mb = UserDefaults.standard.object(forKey: "audioCacheLimitMB") as? Int ?? 500
    return max(mb, 1) * 1024 * 1024
}
/// 音频缓存超上限时删最旧的（听过的优先被清）；keep 指定的正在播文件不删，
/// 即使它本身超过上限也保留（正在使用，不打断播放）。
func prunePrecacheToLimit(keeping keep: URL? = nil) {
    let limit = audioCacheLimitBytes()
    var total = precacheBytes()
    guard total > limit else { return }
    let fm = FileManager.default
    let files = ((try? fm.contentsOfDirectory(atPath: precacheDir().path)) ?? []).map { name -> (url: URL, size: Int, modified: Date) in
        let url = precacheDir().appendingPathComponent(name)
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        return (url, (attrs?[.size] as? NSNumber)?.intValue ?? 0,
                (attrs?[.modificationDate] as? Date) ?? .distantPast)
    }.sorted { $0.modified < $1.modified } // 最旧在前
    for f in files {
        if total <= limit { break }
        if let keep, f.url.path == keep.path { continue }
        if (try? fm.removeItem(at: f.url)) != nil { total -= f.size }
    }
}

// MARK: - Cover image cache / downsampling / dominant color

/// 封面图缓存 + 降采样：列表小图只解码小尺寸，避免大图反复解码卡顿
final class CoverImageLoader: @unchecked Sendable { // NSCache+锁保护，可跨任务预下载封面
    static let shared = CoverImageLoader()
    private let cache = NSCache<NSString, UIImage>()
    /// 封面磁盘缓存目录（Caches 下，系统可清理）：冷启动先读本地封面立即显示，
    /// 不等网络，避免迷你播放条/书单封面先灰后出图闪烁。
    private var diskDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("CoverCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func diskURL(_ urlString: String) -> URL {
        var hash: UInt64 = 1469598103934665603
        for b in urlString.utf8 { hash = (hash ^ UInt64(b)) &* 1099511628211 }
        return diskDir.appendingPathComponent(String(hash, radix: 16))
    }
    private var trackedBytes: [String: Int] = [:]
    private let lock = NSLock()
    /// 封面缓存占用（内存缓存估算 + URLCache 磁盘缓存）
    var cacheBytes: Int {
        lock.lock(); let mem = trackedBytes.values.reduce(0, +); lock.unlock()
        var disk = 0
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: diskDir.path)) ?? [] {
            let path = diskDir.appendingPathComponent(name).path
            disk += ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        }
        return mem + disk + URLCache.shared.currentDiskUsage
    }
    /// 图片缓存真实磁盘占用（封面磁盘缓存 + URLCache 磁盘缓存，不含内存估算）
    var diskCacheBytes: Int {
        var disk = 0
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: diskDir.path)) ?? [] {
            let path = diskDir.appendingPathComponent(name).path
            disk += ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        }
        return disk + URLCache.shared.currentDiskUsage
    }
    func clearCache() {
        cache.removeAllObjects()
        lock.lock(); trackedBytes = [:]; lock.unlock()
        URLCache.shared.removeAllCachedResponses()
        try? FileManager.default.removeItem(at: diskDir)
    }
    func cached(_ urlString: String, maxPixel: Int) -> UIImage? {
        if let hit = cache.object(forKey: "\(urlString)#\(maxPixel)" as NSString) { return hit }
        // 冷启动内存缓存为空：同步读磁盘封面（小图降采样很快），首帧就有图
        guard !urlString.isEmpty, maxPixel <= 200,
              let data = try? Data(contentsOf: diskURL(urlString)),
              let img = Self.downsample(data, maxPixel: maxPixel) else { return nil }
        cache.setObject(img, forKey: "\(urlString)#\(maxPixel)" as NSString)
        return img
    }
    func image(_ urlString: String, maxPixel: Int) async -> UIImage? {
        if let hit = cached(urlString, maxPixel: maxPixel) { return hit }
        guard !urlString.isEmpty else { return nil }
        // 先查磁盘缓存（大图也走这里，异步读不卡主线程），有就直接用不发网络请求
        if let data = try? Data(contentsOf: diskURL(urlString)),
           let img = await Task.detached(priority: .userInitiated, operation: { Self.downsample(data, maxPixel: maxPixel) }).value {
            cache.setObject(img, forKey: "\(urlString)#\(maxPixel)" as NSString)
            return img
        }
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let img = await Task.detached(priority: .userInitiated, operation: { Self.downsample(data, maxPixel: maxPixel) }).value else { return nil }
        try? data.write(to: diskURL(urlString), options: .atomic) // 落盘供下次冷启动立即显示
        let key = "\(urlString)#\(maxPixel)"
        cache.setObject(img, forKey: key as NSString)
        if let cg = img.cgImage {
            lock.lock(); trackedBytes[key] = cg.width * cg.height * 4; lock.unlock()
        }
        return img
    }
    /// 预下载封面到磁盘缓存（书架封面）：已有内存/磁盘缓存的跳过，
    /// 最多 4 路并发，失败静默；下次打开书架封面首帧直接显示不重新加载。
    func prefetch(_ urlStrings: [String], maxPixel: Int = 160) {
        var seen = Set<String>()
        let todo = urlStrings.filter { u in
            guard !u.isEmpty, seen.insert(u).inserted else { return false }
            if cache.object(forKey: "\(u)#\(maxPixel)" as NSString) != nil { return false }
            return !FileManager.default.fileExists(atPath: diskURL(u).path)
        }
        guard !todo.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                var next = 0
                func addNext() {
                    guard next < todo.count else { return }
                    let u = todo[next]; next += 1
                    group.addTask { _ = await self.image(u, maxPixel: maxPixel) }
                }
                for _ in 0..<min(4, todo.count) { addNext() }
                for await _ in group { addNext() }
            }
        }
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
    init(url: String, maxPixel: Int = 200) {
        self.url = url
        self.maxPixel = maxPixel
        // 首帧直接用内存/磁盘缓存封面，不先灰一块再出图
        _image = State(initialValue: CoverImageLoader.shared.cached(url, maxPixel: maxPixel))
    }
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
    static let shared = Store()
    @Published var shelf: [Book] = [] { didSet { save(shelf, "shelf") } }
    @Published var history: [HistoryItem] = [] { didSet { save(history, "history") } }
    /// 多源管理：已导入且启用的源都参与推荐与搜索；置顶源排在前面。
    @Published var sources: [SourceItem] = [] { didSet { save(sources, "sources") } }
    @Published var testingSourceIds: Set<String> = []
    /// 推荐页选中的书源 id（"" 表示「全部」）
    @Published var recommendSourceId: String = UserDefaults.standard.string(forKey: "recommendSourceId") ?? "" {
        didSet { UserDefaults.standard.set(recommendSourceId, forKey: "recommendSourceId") }
    }
    var sortedSources: [SourceItem] {
        sources.enumerated().sorted { a, b in
            if a.element.isPinned != b.element.isPinned { return a.element.isPinned }
            return a.offset < b.offset
        }.map { $0.element }
    }
    var enabledSources: [SourceItem] { sortedSources.filter { $0.enabled && $0.isValid } }
    /// 是否有至少一个已启用且合法的书源
    var sourceActive: Bool { !enabledSources.isEmpty }
    func exploreCategories(for sourceId: String) -> [(String, String)] {
        if sourceId.isEmpty {
            // 「全部」模式：聚合启用源的第一个分类或同名分类；只要有任意启用源含 explore 即可展示推荐
            var seen = Set<String>()
            var out: [(String, String)] = []
            for s in enabledSources {
                let cats = LegadoSource.parse(s.content)?.explore ?? []
                for c in cats where seen.insert(c.0).inserted {
                    out.append((c.0, c.0))
                }
            }
            return out
        }
        guard let item = enabledSources.first(where: { $0.id == sourceId }) else { return [] }
        return LegadoSource.parse(item.content)?.explore ?? []
    }
    /// 首页推荐缓存：按所选源（或 "__ALL__"）隔离持久化上次书单+分类，
    /// 切换书源/冷启动立即显示缓存、后台静默刷新。
    struct RecommendCacheEntry: Codable {
        var sourceId: String
        var sourceHash: String
        var category: String
        var template: String
        var books: [Book]
    }
    private func hashForRecommendSource(_ sourceId: String) -> String {
        let raw: String
        if sourceId.isEmpty {
            raw = enabledSources.map { "\($0.id):\($0.content)" }.joined(separator: "|")
        } else {
            raw = enabledSources.first(where: { $0.id == sourceId })?.content ?? ""
        }
        var hash: UInt64 = 1469598103934665603
        for b in raw.utf8 { hash = (hash ^ UInt64(b)) &* 1099511628211 }
        return String(hash, radix: 16)
    }
    func cachedRecommend(for sourceId: String) -> RecommendCacheEntry? {
        guard sourceActive else { return nil }
        let key = sourceId.isEmpty ? "__ALL__" : sourceId
        let expectedHash = hashForRecommendSource(sourceId)
        guard let d = UserDefaults.standard.data(forKey: "recommendCache"),
              let map = try? JSONDecoder().decode([String: RecommendCacheEntry].self, from: d),
              let entry = map[key],
              entry.sourceHash == expectedHash,
              !entry.books.isEmpty
        else { return nil }
        return entry
    }
    func saveRecommendCache(for sourceId: String, category: String, template: String, books: [Book]) {
        guard sourceActive, !books.isEmpty else { return }
        let key = sourceId.isEmpty ? "__ALL__" : sourceId
        let expectedHash = hashForRecommendSource(sourceId)
        var map: [String: RecommendCacheEntry] = [:]
        if let d = UserDefaults.standard.data(forKey: "recommendCache"),
           let old = try? JSONDecoder().decode([String: RecommendCacheEntry].self, from: d) { map = old }
        map[key] = RecommendCacheEntry(
            sourceId: key, sourceHash: expectedHash,
            category: category, template: template, books: Array(books.prefix(60)))
        if let d = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(d, forKey: "recommendCache")
        }
    }
    /// 导入新源：按源 URL / 名称 / 内容判重，重复跳过不堆积；返回 (提示, 新增源id, 是否重复)
    func addSource(name: String, content: String) -> (message: String, addedId: String?, skippedDuplicate: Bool) {
        let newBaseUrl = LegadoSource.parse(content)?.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isDup = sources.contains { existing in
            if existing.content == content || existing.name == name { return true }
            if !newBaseUrl.isEmpty,
               let oldBase = LegadoSource.parse(existing.content)?.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
               !oldBase.isEmpty, oldBase == newBaseUrl {
                return true
            }
            return false
        }
        if isDup {
            return ("「\(name)」已存在，已跳过", nil, true)
        }
        let item = SourceItem(id: UUID().uuidString, name: name, content: content, importedAt: Date(), enabled: true)
        sources.insert(item, at: 0)
        return ("导入成功：\(name)（共 \(sources.count) 个源）", item.id, false)
    }
    func toggleSourceEnabled(id: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[i].enabled.toggle()
        if recommendSourceId == id && !sources[i].enabled {
            recommendSourceId = ""
        }
    }
    func toggleSourcePin(id: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[i].isPinned.toggle()
    }
    func renameSource(id: String, alias: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        sources[i].alias = trimmed.isEmpty ? nil : trimmed
    }
    /// 一键禁用失效源（仅禁用不删除）
    @discardableResult
    func disableInvalidSources() -> Int {
        var count = 0
        for i in sources.indices {
            if sources[i].enabled && (!sources[i].isValid || (sources[i].lastTestStatus?.isFailure == true)) {
                sources[i].enabled = false
                if recommendSourceId == sources[i].id { recommendSourceId = "" }
                count += 1
            }
        }
        return count
    }
    /// 删除单个源
    func deleteSource(id: String) {
        sources.removeAll { $0.id == id }
        if recommendSourceId == id { recommendSourceId = "" }
    }
    /// 清除全部书源
    func clearSource() {
        sources = []
        recommendSourceId = ""
    }
    /// 删源或无匹配时：新书（有 sourceId）严格按自身源，不串源；旧书（无 sourceId）回退到旧 currentSourceId / 第一个可用源
    func source(for book: Book) -> SourceItem? {
        if let sid = book.sourceId, !sid.isEmpty {
            return enabledSources.first(where: { $0.id == sid })
        }
        let legacyId = UserDefaults.standard.string(forKey: "currentSourceId") ?? ""
        if !legacyId.isEmpty, let hit = enabledSources.first(where: { $0.id == legacyId }) {
            return hit
        }
        return enabledSources.first
    }
    /// 批量测源（并发上限 10，单源 5 秒超时，结果持久化到 SourceItem）
    func testSources(ids: [String]) async {
        let targets = await MainActor.run {
            let idSet = Set(ids)
            let list = sources.filter { idSet.contains($0.id) }
            testingSourceIds.formUnion(list.map(\.id))
            return list
        }
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: (String, SourceTestStatus, Int).self) { group in
            var iter = targets.makeIterator()
            for _ in 0..<SearchConfig.maxConcurrentSourceRequests {
                guard let item = iter.next() else { break }
                group.addTask {
                    guard let parsed = LegadoSource.parse(item.content) else {
                        return (item.id, .invalid, 0)
                    }
                    let res = await RuleEngine(source: parsed).testSearch()
                    return (item.id, res.status, res.latencyMs)
                }
            }
            while let (id, status, ms) = await group.next() {
                await MainActor.run {
                    if let idx = self.sources.firstIndex(where: { $0.id == id }) {
                        self.sources[idx].lastTestStatus = status
                        self.sources[idx].lastTestLatencyMs = ms
                        self.sources[idx].lastTestedAt = Date()
                    }
                    self.testingSourceIds.remove(id)
                }
                if let next = iter.next() {
                    group.addTask {
                        guard let parsed = LegadoSource.parse(next.content) else {
                            return (next.id, .invalid, 0)
                        }
                        let res = await RuleEngine(source: parsed).testSearch()
                        return (next.id, res.status, res.latencyMs)
                    }
                }
            }
        }
    }
    /// 全源并发搜索（最多 10 并发，单源 5 秒超时，先到先回调上屏）
    func searchAllEnabledSources(keyword: String,
                                 onBatch: @escaping @MainActor (SourceItem, [Book]?) -> Void) async {
        let targets = await MainActor.run { enabledSources }
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: (SourceItem, [Book]?).self) { group in
            var iter = targets.makeIterator()
            for _ in 0..<SearchConfig.maxConcurrentSourceRequests {
                guard let item = iter.next() else { break }
                group.addTask {
                    let list = await fetchSearchBooks(keyword: keyword, sourceItem: item, timeout: SearchConfig.singleSourceTimeoutSeconds)
                    return (item, list)
                }
            }
            while let (item, list) = await group.next() {
                await onBatch(item, list)
                if let next = iter.next() {
                    group.addTask {
                        let list = await fetchSearchBooks(keyword: keyword, sourceItem: next, timeout: SearchConfig.singleSourceTimeoutSeconds)
                        return (next, list)
                    }
                }
            }
        }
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
    // MARK: 设置（全部持久化 UserDefaults）
    /// 自动跳过片尾秒数（0=关）
    @Published var skipOutro: Int = UserDefaults.standard.integer(forKey: "skipOutro") {
        didSet { UserDefaults.standard.set(skipOutro, forKey: "skipOutro") }
    }
    /// 默认播放倍速（启动/新播放时套用；播放页临时改倍速不回写）
    @Published var defaultRate: Double = {
        let v = UserDefaults.standard.double(forKey: "defaultRate"); return v > 0 ? v : 1.0
    }() { didSet { UserDefaults.standard.set(defaultRate, forKey: "defaultRate") } }
    /// 耳机断开自动暂停（默认开）
    @Published var pauseOnHeadphoneDisconnect: Bool =
        UserDefaults.standard.object(forKey: "pauseOnHeadphoneDisconnect") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pauseOnHeadphoneDisconnect, forKey: "pauseOnHeadphoneDisconnect") }
    }
    /// 锁屏/灵动岛标题带集数（默认开）
    @Published var showEpisodeInNowPlaying: Bool =
        UserDefaults.standard.object(forKey: "showEpisodeInNowPlaying") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showEpisodeInNowPlaying, forKey: "showEpisodeInNowPlaying") }
    }
    /// 下载只用 Wi-Fi（默认关）
    @Published var downloadWiFiOnly: Bool = UserDefaults.standard.bool(forKey: "downloadWiFiOnly") {
        didSet { UserDefaults.standard.set(downloadWiFiOnly, forKey: "downloadWiFiOnly") }
    }
    /// 外观模式：0=跟随系统，1=浅色，2=深色
    @Published var appearanceMode: Int = UserDefaults.standard.integer(forKey: "appearanceMode") {
        didSet { UserDefaults.standard.set(appearanceMode, forKey: "appearanceMode") }
    }
    var colorScheme: ColorScheme? {
        appearanceMode == 1 ? .light : (appearanceMode == 2 ? .dark : nil)
    }
    /// 字体大小：0=小，1=标准，2=大（书单/选集列表读同一 key 实时生效）
    @Published var fontSizeLevel: Int = {
        UserDefaults.standard.object(forKey: "fontSizeLevel") as? Int ?? 1
    }() { didSet { UserDefaults.standard.set(fontSizeLevel, forKey: "fontSizeLevel") } }
    /// 启动自动续播（默认关）
    @Published var autoResumeOnLaunch: Bool = UserDefaults.standard.bool(forKey: "autoResumeOnLaunch") {
        didSet { UserDefaults.standard.set(autoResumeOnLaunch, forKey: "autoResumeOnLaunch") }
    }
    /// 音频缓存总开关（默认开）：关=不缓存当前集/下一集并清已有缓存（正在播保留）
    @Published var audioCacheEnabled: Bool =
        UserDefaults.standard.object(forKey: "audioCacheEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(audioCacheEnabled, forKey: "audioCacheEnabled") }
    }
    /// 音频缓存上限 MB：200/500/1024/2048，默认 500，超限删最旧缓存
    @Published var audioCacheLimitMB: Int =
        UserDefaults.standard.object(forKey: "audioCacheLimitMB") as? Int ?? 500 {
        didSet { UserDefaults.standard.set(audioCacheLimitMB, forKey: "audioCacheLimitMB") }
    }
    /// 本集快结束时提前缓存下一集（默认开）：剩余约 60 秒且进度过 90% 时
    /// 后台下载下一集到预缓存，切集直接播本地文件，弱网不断播。
    @Published var preloadNextEnabled: Bool =
        UserDefaults.standard.object(forKey: "preloadNextEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(preloadNextEnabled, forKey: "preloadNextEnabled") }
    }
    @Published var todaySeconds: Double = 0
    @Published var totalSeconds: Double = UserDefaults.standard.double(forKey: "totalSeconds")

    init() {
        UserDefaults.standard.removeObject(forKey: "defaultSleep")
        // 多源迁移：旧版单源（sourceContent/sourceName）自动变成列表第一条并启用，
        // 老用户升级不丢源、不需重新导入。
        sources = load("sources")
        if sources.isEmpty {
            let legacyContent = UserDefaults.standard.string(forKey: "sourceContent") ?? ""
            if !legacyContent.isEmpty {
                let legacyName = UserDefaults.standard.string(forKey: "sourceName") ?? ""
                let parsedName = LegadoSource.parse(legacyContent)?.name ?? ""
                let item = SourceItem(id: UUID().uuidString,
                                      name: (legacyName.isEmpty || legacyName == "未导入源")
                                          ? (parsedName.isEmpty ? "已导入源" : parsedName) : legacyName,
                                      content: legacyContent, importedAt: Date(), enabled: true)
                sources = [item]
            }
        }
        save(sources, "sources")
        if !recommendSourceId.isEmpty && !enabledSources.contains(where: { $0.id == recommendSourceId }) {
            recommendSourceId = ""
        }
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
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    static func dayString() -> String { dayFormatter.string(from: Date()) }
    func save<T: Encodable>(_ v: T, _ k: String) {
        if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: k) }
    }
    func load<T: Decodable>(_ k: String) -> [T] {
        guard let d = UserDefaults.standard.data(forKey: k),
              let v = try? JSONDecoder().decode([T].self, from: d) else { return [] }
        return v
    }
    /// 书名+作者匹配键（换源/重导后同书进度与收藏自动继承）
    func bookKey(_ b: Book) -> String {
        let t = b.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = b.author.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(t)|\(a)"
    }
    func isSameBook(_ a: Book, _ b: Book) -> Bool {
        if a.id == b.id { return true }
        let ta = a.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let tb = b.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ta.isEmpty, ta == tb else { return false }
        return bookKey(a) == bookKey(b)
    }
    func isOnShelf(_ b: Book) -> Bool {
        shelf.contains { isSameBook($0, b) }
    }
    func toggleShelf(_ b: Book) {
        if shelf.contains(where: { isSameBook($0, b) }) {
            shelf.removeAll { isSameBook($0, b) }
        } else {
            shelf.insert(b, at: 0)
        }
    }
    func record(_ b: Book, _ ch: Chapter) {
        var h = history
        h.removeAll { isSameBook($0.book, b) }
        h.insert(HistoryItem(book: b, chapterId: ch.id, chapterTitle: ch.title, date: Date()), at: 0)
        history = h // 一次赋值只触发一次持久化
        if !listened.contains("\(b.id)-\(ch.id)") { listened.insert("\(b.id)-\(ch.id)") }
        // 书架排序：最近听的排前面（播放时把这本书挪到书架顶部）
        if let i = shelf.firstIndex(where: { isSameBook($0, b) }), i > 0 {
            var book = shelf.remove(at: i)
            if b.count > book.count { book.count = b.count }
            shelf.insert(book, at: 0)
        }
    }
    func lastChapter(_ b: Book) -> HistoryItem? {
        history.first { $0.book.id == b.id } ?? history.first { isSameBook($0.book, b) }
    }
    func addSearch(_ kw: String) {
        let k = kw.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return }
        var h = searchHistory
        h.removeAll { $0 == k }
        h.insert(k, at: 0)
        searchHistory = Array(h.prefix(12))
    }
    func updateKnown(bookId: String, count: Int) {
        guard count > 0, knownCount[bookId] != count else { return }
        knownCount[bookId] = count
        if let i = shelf.firstIndex(where: { $0.id == bookId }), shelf[i].count != count {
            var b = shelf[i]; b.count = count; shelf[i] = b
        }
    }
    // MARK: 数据备份 / 恢复
    /// 备份文件结构：带版本号，全部字段可选，旧备份缺字段也能导入（缺的保留当前值）。
    /// 不含下载音频本体。
    struct BackupSettings: Codable {
        var skipIntro: Int?
        var skipOutro: Int?
        var volumeBalance: Bool?
        var defaultRate: Double?
        var defaultSleep: Int?
        var pauseOnHeadphoneDisconnect: Bool?
        var showEpisodeInNowPlaying: Bool?
        var downloadWiFiOnly: Bool?
        var appearanceMode: Int?
        var fontSizeLevel: Int?
        var autoResumeOnLaunch: Bool?
        var preloadNextEnabled: Bool?
        var audioCacheEnabled: Bool?
        var audioCacheLimitMB: Int?
    }
    struct BackupResume: Codable {
        var book: Book?
        var chapterId: Int?
        var chapterTitle: String?
        var position: Double?
    }
    struct BackupStats: Codable {
        var statsDay: String?
        var todaySeconds: Double?
        var totalSeconds: Double?
    }
    struct TingBookBackup: Codable {
        var app: String?
        var version: Int?
        var exportedAt: Date?
        var shelf: [Book]?
        var history: [HistoryItem]?
        var sources: [SourceItem]?
        var currentSourceId: String?
        var searchHistory: [String]?
        var listened: [String]?
        var knownCount: [String: Int]?
        var settings: BackupSettings?
        var resume: BackupResume?
        var stats: BackupStats?
    }

    /// 生成备份 JSON 数据（书架/历史/书源/设置/续播/统计，不含下载音频）
    func makeBackupData() -> Data? {
        let defaults = UserDefaults.standard
        let resumeBook = defaults.data(forKey: "lastBook")
            .flatMap { try? JSONDecoder().decode(Book.self, from: $0) }
        let backup = TingBookBackup(
            app: "TingBook",
            version: 1,
            exportedAt: Date(),
            shelf: shelf,
            history: history,
            sources: sources,
            currentSourceId: nil,
            searchHistory: searchHistory,
            listened: Array(listened),
            knownCount: knownCount,
            settings: BackupSettings(
                skipIntro: skipIntro, skipOutro: skipOutro, volumeBalance: volumeBalance,
                defaultRate: defaultRate, defaultSleep: nil,
                pauseOnHeadphoneDisconnect: pauseOnHeadphoneDisconnect,
                showEpisodeInNowPlaying: showEpisodeInNowPlaying,
                downloadWiFiOnly: downloadWiFiOnly, appearanceMode: appearanceMode,
                fontSizeLevel: fontSizeLevel, autoResumeOnLaunch: autoResumeOnLaunch,
                preloadNextEnabled: preloadNextEnabled,
                audioCacheEnabled: audioCacheEnabled, audioCacheLimitMB: audioCacheLimitMB),
            resume: BackupResume(
                book: resumeBook,
                chapterId: defaults.object(forKey: "lastChapterId") as? Int,
                chapterTitle: defaults.string(forKey: "lastChapterTitle"),
                position: defaults.object(forKey: "lastPosition") as? Double),
            stats: BackupStats(
                statsDay: defaults.string(forKey: "statsDay"),
                todaySeconds: todaySeconds, totalSeconds: totalSeconds))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(backup)
    }

    /// 解析并校验备份；格式不对/版本过新返回中文原因，成功返回备份对象
    static func parseBackup(_ data: Data) -> (backup: TingBookBackup?, error: String?) {
        guard let backup = try? JSONDecoder().decode(TingBookBackup.self, from: data) else {
            return (nil, "导入失败：这不是听书备份文件（JSON 格式不对）")
        }
        guard backup.app == "TingBook" || backup.version != nil else {
            return (nil, "导入失败：这不是听书备份文件")
        }
        if let v = backup.version, v > 1 {
            return (nil, "导入失败：备份版本较新（v\(v)），请先更新听书再导入")
        }
        return (backup, nil)
    }

    /// 覆盖恢复备份（缺字段保留当前值）；恢复后当前源镜像同步，界面随 @Published 刷新。
    /// 调用方需先停播，恢复后再按续播记录 restoreFromStore。
    func applyBackup(_ backup: TingBookBackup) {
        if let v = backup.shelf {
            var seen = Set<String>()
            shelf = v.filter { seen.insert($0.id).inserted }
        }
        if let v = backup.history {
            var seen = Set<String>()
            history = v.filter { seen.insert($0.book.id).inserted }
        }
        if let v = backup.sources {
            var seen = Set<String>()
            sources = v.map { item in
                var item = item
                if item.id.isEmpty || seen.contains(item.id) { item.id = UUID().uuidString }
                seen.insert(item.id)
                return item
            }
            if !recommendSourceId.isEmpty && !enabledSources.contains(where: { $0.id == recommendSourceId }) {
                recommendSourceId = ""
            }
        }
        if let v = backup.searchHistory {
            var seen = Set<String>()
            searchHistory = v.filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        if let v = backup.listened { listened = Set(v) }
        if let v = backup.knownCount { knownCount = v }
        if let s = backup.settings {
            if let v = s.skipIntro { skipIntro = min(max(v, 0), 120) }
            if let v = s.skipOutro { skipOutro = min(max(v, 0), 120) }
            if let v = s.volumeBalance { volumeBalance = v }
            if let v = s.defaultRate { defaultRate = [0.75, 1.0, 1.25, 1.5, 2.0].contains(v) ? v : 1.0 }
            // 旧备份 defaultSleep 字段保留解码兼容，但不再应用生效
            if let v = s.pauseOnHeadphoneDisconnect { pauseOnHeadphoneDisconnect = v }
            if let v = s.showEpisodeInNowPlaying { showEpisodeInNowPlaying = v }
            if let v = s.downloadWiFiOnly { downloadWiFiOnly = v }
            if let v = s.appearanceMode { appearanceMode = min(max(v, 0), 2) }
            if let v = s.fontSizeLevel { fontSizeLevel = min(max(v, 0), 2) }
            if let v = s.autoResumeOnLaunch { autoResumeOnLaunch = v }
            if let v = s.preloadNextEnabled { preloadNextEnabled = v }
            if let v = s.audioCacheEnabled { audioCacheEnabled = v }
            if let v = s.audioCacheLimitMB { audioCacheLimitMB = [200, 500, 1024, 2048].contains(v) ? v : 500 }
        }
        if let r = backup.resume {
            let defaults = UserDefaults.standard
            if let book = r.book, let d = try? JSONEncoder().encode(book) {
                defaults.set(d, forKey: "lastBook")
                defaults.set(r.chapterId ?? 0, forKey: "lastChapterId")
                defaults.set(r.chapterTitle ?? "", forKey: "lastChapterTitle")
                defaults.set(max(r.position ?? 0, 0), forKey: "lastPosition")
            } else {
                defaults.removeObject(forKey: "lastBook")
                defaults.removeObject(forKey: "lastChapterId")
                defaults.removeObject(forKey: "lastChapterTitle")
                defaults.removeObject(forKey: "lastPosition")
            }
        }
        if let st = backup.stats {
            if let v = st.totalSeconds { totalSeconds = max(v, 0) }
            // 今日时长只在备份日期就是今天时恢复，跨天归零，避免显示旧数据
            if st.statsDay == Self.dayString(), let v = st.todaySeconds {
                todaySeconds = max(v, 0)
            } else {
                todaySeconds = 0
            }
            UserDefaults.standard.set(Self.dayString(), forKey: "statsDay")
            UserDefaults.standard.set(todaySeconds, forKey: "todaySeconds")
            UserDefaults.standard.set(totalSeconds, forKey: "totalSeconds")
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
    static let shared = Player()
    @Published var title = ""
    @Published var playing = false
    @Published var progress: Double = 0
    @Published var duration: Double = 0
    @Published var current: Double = 0
    @Published var book: Book?
    @Published var rate: Float = 1.0
    @Published var sleepMinutes: Int = 0 // 0=关闭, -1=本集结束, >0=分钟
    @Published var sleepRemainingSeconds: Int = 0
    @Published var sleepHint = ""
    @Published var playError = ""
    @Published var downloading = false
    @Published var downloadMsg = ""
    var timer: Timer?
    var sleepTickTimer: Timer?
    var sleepEndDate: Date?
    var sleepPausedRemaining: TimeInterval?
    var itemRetryCount = 0
    var activePlayURLIsPrecache = false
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
    var outroTriggered = false // 本集片尾跳过只触发一次；手动拖进片尾区时置 true 表示抑制
    var preloadTask: Task<Void, Never>? // 提前缓存下一集的后台任务
    var preloadKey = "" // 正在/已预缓存的目标（bookId|chapterId），同一集只触发一次
    var currentCacheTask: Task<Void, Never>? // 当前集边播边缓存的后台任务
    var currentCacheKey = "" // 正在/已缓存的当前集（bookId|chapterId），同一集只触发一次
    var applyDefaultRateOnLoad = false // 新播放时套用设置里的默认倍速（切下一集不重置临时倍速）
    let pathMonitor = NWPathMonitor()
    var isOnWiFi = true // 下载只用 Wi-Fi 判断（Wi-Fi/有线为 true，蜂窝为 false）
    var wasPlayingBeforeSecondaryAudio = false
    var audioObservers: [NSObjectProtocol] = []

    init() {
        // 冷启动同步恢复续播快照（书/集/进度/总时长）：迷你播放条首帧就显示，
        // 不等 onAppear、不等网络；点播放才真正加载音频。未导入源时 Root 不显示迷你条。
        if let d = UserDefaults.standard.data(forKey: "lastBook"),
           let b = try? JSONDecoder().decode(Book.self, from: d) {
            book = b
            title = UserDefaults.standard.string(forKey: "lastChapterTitle") ?? ""
            currentChapterId = UserDefaults.standard.integer(forKey: "lastChapterId")
            resumePosition = UserDefaults.standard.double(forKey: "lastPosition")
            current = resumePosition
            duration = UserDefaults.standard.double(forKey: "lastDuration")
            progress = duration > 0 ? min(max(current / duration, 0), 1) : 0
        }
        let savedRate = UserDefaults.standard.double(forKey: "defaultRate")
        if savedRate > 0 { rate = Float(savedRate) } // 启动默认倍速
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            DispatchQueue.main.async { self?.isOnWiFi = wifi }
        }
        pathMonitor.start(queue: DispatchQueue(label: "tingbook.pathmonitor"))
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
        audioObservers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refreshSleepCountdown()
        })
    }
    deinit {
        audioObservers.forEach { NotificationCenter.default.removeObserver($0) }
        pathMonitor.cancel()
    }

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
        resumeSleepTimer()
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
                pauseSleepTimer()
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
                pauseSleepTimer()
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
        // 耳机拔出/蓝牙断开：按惯例暂停且不自动恢复，避免突然外放（设置里可关，关掉则继续外放）
        if reason == .oldDeviceUnavailable, store?.pauseOnHeadphoneDisconnect ?? true {
            clearAutoResumeFlags()
            if playing {
                av?.pause()
                playing = false
                pauseSleepTimer()
                saveResume()
                updateNowPlaying()
            }
        }
    }

    var hasContent: Bool { book != nil && !title.isEmpty }

    /// 清除源时立即停播并清空当前播放（迷你条随之隐藏，锁屏信息移除）。
    /// 书架/历史/下载和续播记录保留，重新导入源后可恢复。
    func stopAndClear() {
        cancelPreload(clearFiles: true) // 清除源：取消预缓存并清掉集数缓存文件
        cancelCurrentCache()
        clearAutoResumeFlags() // 清除源停播后，打断结束不要自动恢复
        saveResume()
        av?.pause()
        av?.volume = 1.0
        av = nil
        timer?.invalidate(); timer = nil
        sleepTickTimer?.invalidate(); sleepTickTimer = nil
        sleepEndDate = nil
        sleepPausedRemaining = nil
        sleepMinutes = 0
        sleepRemainingSeconds = 0
        sleepHint = ""
        playError = ""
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
        duration = UserDefaults.standard.double(forKey: "lastDuration")
        progress = duration > 0 ? min(max(current / duration, 0), 1) : 0
    }
    private var lastSavedResumeBook: Book?
    func saveResume() {
        guard let book else { return }
        if lastSavedResumeBook != book { // 同一本书不重复编码写入
            lastSavedResumeBook = book
            if let d = try? JSONEncoder().encode(book) { UserDefaults.standard.set(d, forKey: "lastBook") }
        }
        UserDefaults.standard.set(currentChapterId, forKey: "lastChapterId")
        UserDefaults.standard.set(title, forKey: "lastChapterTitle")
        UserDefaults.standard.set(current, forKey: "lastPosition")
        if duration > 0 { UserDefaults.standard.set(duration, forKey: "lastDuration") }
    }

    func play(book: Book, chapters: [Chapter], index: Int) {
        guard store?.sourceActive == true else { return } // 未导入源不能播放
        // 换书/新播放：旧的预缓存失效（目标集正是要播的这集则保留，load 里会用上）
        let targetKey = chapters.indices.contains(index) ? "\(book.id)|\(chapters[index].id)" : ""
        if preloadKey != targetKey { cancelPreload(clearFiles: false) }
        applyDefaultRateOnLoad = true // 新播放套用默认倍速
        self.book = book; self.chapters = chapters; self.index = index
        Task { await load() }
    }
    func resumePlay() {
        guard store?.sourceActive == true else { return }
        if av != nil { toggle(); return }
        applyDefaultRateOnLoad = true // 续播（含启动自动续播）套用默认倍速
        guard let book else { return }
        let chapterId = currentChapterId
        Task {
            let list = await fetchChapters(book)
            await MainActor.run {
                if list.isEmpty { return }
                chapters = list
                index = list.firstIndex(where: { $0.id == chapterId }) ?? 0
            }
            await load()
        }
    }
    func resumeHistory(_ h: HistoryItem) {
        guard store?.sourceActive == true else { return }
        applyDefaultRateOnLoad = true
        self.book = h.book
        self.currentChapterId = h.chapterId
        Task {
            let list = await fetchChapters(h.book)
            await MainActor.run {
                guard !list.isEmpty else { return }
                self.chapters = list
                self.index = list.firstIndex(where: { $0.id == h.chapterId }) ?? 0
            }
            if !list.isEmpty { await load() }
        }
    }

    func load(isRetry: Bool = false) async {
        guard store?.sourceActive == true else { return }
        guard let book, chapters.indices.contains(index) else { return }
        let ch = chapters[index]
        let savedBook = try? JSONDecoder().decode(Book.self, from: UserDefaults.standard.data(forKey: "lastBook") ?? Data())
        let savedChapterId = UserDefaults.standard.integer(forKey: "lastChapterId")
        let savedPosition = UserDefaults.standard.double(forKey: "lastPosition")
        let isSameSavedBook = savedBook != nil && (savedBook?.id == book.id || store?.isSameBook(savedBook!, book) == true)
        await MainActor.run {
            if !isRetry { itemRetryCount = 0 }
            playError = ""
            title = ch.title
            currentChapterId = ch.id
            // 总时长先用章节自带时长、进度先定位续播位置，不等音频流加载完才显示
            duration = ch.duration
            if isSameSavedBook && savedChapterId == ch.id && savedPosition > 5 {
                current = savedPosition
            } else {
                current = 0
            }
            progress = duration > 0 ? min(max(current / duration, 0), 1) : 0
            store?.record(book, ch)
        }
        // 切到的不是预缓存目标集：取消在途预缓存（目标集本身则保留文件直接播）
        let thisKey = "\(book.id)|\(ch.id)"
        await MainActor.run {
            if preloadKey != thisKey { cancelPreload(clearFiles: false) }
            if currentCacheKey != thisKey { cancelCurrentCache() } // 切走的集不再缓存
            enforceAudioCacheLimit()
        }
        let local = localFileURL(bookId: book.id, chapterId: ch.id)
        let precached = precacheFileURL(bookId: book.id, chapterId: ch.id)
        var url: URL?
        var fromPrecache = false
        if FileManager.default.fileExists(atPath: local.path) {
            url = local // 用户主动下载优先
        } else if FileManager.default.fileExists(atPath: precached.path) {
            url = precached // 本集已缓存（当前集缓存/提前缓存）：直接播本地，弱网优先
            fromPrecache = true
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: precached.path)
            await MainActor.run { enforceAudioCacheLimit() }
        } else {
            for attempt in 1...3 {
                if let s = await fetchPlayURL(book: book, chapter: ch), let parsed = URL(string: s) {
                    url = parsed
                    break
                }
                if attempt < 3 { try? await Task.sleep(nanoseconds: 800_000_000) }
            }
        }
        guard let playURL = url else {
            await MainActor.run {
                playing = false
                pauseSleepTimer()
                playError = "无法获取音频地址（已重试3次），可重试或换源播放"
                updateNowPlaying()
            }
            return
        }
        var startAt: Double = 0
        if isSameSavedBook && savedChapterId == ch.id && savedPosition > 5 {
            startAt = savedPosition
        } else if let store = store, store.skipIntro > 0 {
            startAt = Double(store.skipIntro)
        }
        await MainActor.run {
            guard store?.sourceActive == true else { return } // 请求期间源被清除则不播
            clearAutoResumeFlags()
            if applyDefaultRateOnLoad {
                applyDefaultRateOnLoad = false
                if let store { rate = Float(store.defaultRate) }
            }
            activateAudioSession()
            outroTriggered = false // 新的一集播放器已启动，重新允许片尾跳过触发一次
            activePlayURLIsPrecache = fromPrecache
            av = AVPlayer(url: playURL)
            av?.volume = 1.0
            if startAt > 0 {
                av?.seek(to: CMTime(seconds: startAt, preferredTimescale: 600))
                current = startAt
            }
            av?.play()
            av?.rate = rate
            playing = true
            resumeSleepTimer()
            saveResume()
            updateNowPlaying()
            startTimer()
            // 当前集边播边缓存：在线播的这一集后台整集下载到集数缓存，
            // 重开 App/续播直接播本地文件，不用每次重新加载。
            if !playURL.isFileURL {
                cacheCurrentEpisode(book: book, chapter: ch, remoteURL: playURL)
            }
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
            if av.currentItem?.status == .failed {
                self.handlePlaybackFailure()
                return
            }
            // 进度节流：0.5 秒一跳，数值没变就不发布，避免全页重绘
            let t = av.currentTime().seconds
            if t.isFinite && abs(t - self.current) > 0.01 { self.current = t }
            let d = av.currentItem?.duration.seconds ?? 0
            if d.isFinite && d > 0 {
                let hadDuration = self.duration > 0
                if abs(d - self.duration) > 0.01 { self.duration = d }
                // 总时长刚拿到时补更新一次锁屏（之后靠系统推算，不再定时刷新）
                if !hadDuration {
                    self.updateNowPlaying()
                    self.saveResume()
                    if self.sleepMinutes == -1 {
                        self.refreshEndOfChapterSleep(duration: d, position: self.current)
                    }
                }
                let p = self.current / d
                if abs(p - self.progress) > 0.0005 { self.progress = p }
            }
            if self.sleepMinutes == -1, self.sleepEndDate == nil, self.playing, d.isFinite, d > 0 {
                let rem = max(0, d - self.current)
                self.sleepRemainingSeconds = Int(ceil(rem))
                if rem <= 15 && self.current > 5 {
                    self.av?.volume = Float(max(0.05, rem / 15.0))
                } else if self.av?.volume != 1.0 {
                    self.av?.volume = 1.0
                }
            }
            // 自动跳过片尾：距结尾 <= 设置秒数时自动下一集（只触发一次；
            // 手动拖进片尾区已在 seek/skip 里抑制，不与拖动/定时冲突）
            if self.playing, !self.outroTriggered, let store = self.store, store.skipOutro > 0 {
                let chDur = self.chapters.indices.contains(self.index) ? self.chapters[self.index].duration : 0
                let effDur = (d.isFinite && d > 0) ? d : chDur
                if effDur > Double(store.skipOutro) + 5,
                   self.current > 5,
                   effDur - self.current <= Double(store.skipOutro) {
                    self.outroTriggered = true
                    self.handleEnded()
                    return
                }
            }
            // 提前缓存下一集：剩余约 60 秒且进度过 90%（取较晚者，短集不误触发）
            if self.playing, audioCacheEnabled(), self.store?.preloadNextEnabled ?? true {
                let chDur = self.chapters.indices.contains(self.index) ? self.chapters[self.index].duration : 0
                let effDur = (d.isFinite && d > 0) ? d : chDur
                if effDur > 0, self.current > 5,
                   effDur - self.current <= 60, self.current >= effDur * 0.9 {
                    self.maybePreloadNext()
                }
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
    func handlePlaybackFailure() {
        av?.pause()
        if activePlayURLIsPrecache, let book, currentChapterId > 0 {
            deletePrecache(bookId: book.id, chapterId: currentChapterId)
            activePlayURLIsPrecache = false
        }
        if itemRetryCount < 3 {
            itemRetryCount += 1
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await self.load(isRetry: true)
            }
        } else {
            playing = false
            pauseSleepTimer()
            playError = "音频播放失败（已重试3次），可重试或换源播放"
            updateNowPlaying()
        }
    }
    func switchBookSource(to newBook: Book) {
        guard store?.sourceActive == true else { return }
        let targetIndex = max(0, index)
        let targetPosition = current
        av?.pause()
        playing = false
        playError = ""
        Task {
            let list = await fetchChapters(newBook)
            await MainActor.run {
                guard !list.isEmpty else {
                    self.playError = "新书源暂无章节，请换其他书源"
                    return
                }
                self.book = newBook
                self.chapters = list
                self.index = min(targetIndex, list.count - 1)
                if let d = try? JSONEncoder().encode(newBook) {
                    UserDefaults.standard.set(d, forKey: "lastBook")
                }
                UserDefaults.standard.set(list[self.index].id, forKey: "lastChapterId")
                UserDefaults.standard.set(targetPosition, forKey: "lastPosition")
            }
            if !chapters.isEmpty { await load() }
        }
    }
    func handleEnded() {
        // 已播完章节保留在 LRU 缓存上限内，不立即删除
        if sleepMinutes == -1 {
            clearAutoResumeFlags() // 定时到点停播后不要被打断结束误恢复
            stopBySleep()
            current = 0; progress = 0
            saveResume()
            return
        }
        if index + 1 < chapters.count {
            next()
        } else {
            clearAutoResumeFlags()
            av?.pause()
            av?.volume = 1.0
            playing = false
            pauseSleepTimer()
            saveResume()
            updateNowPlaying()
            deactivateAudioSession()
        }
    }
    func toggle() {
        guard store?.sourceActive == true else { return }
        if av == nil { clearAutoResumeFlags(); resumePlay(); return }
        if playing {
            clearAutoResumeFlags() // 手动暂停后不要被打断/其他音频结束误恢复
            cancelPreload(clearFiles: false) // 暂停取消在途预缓存（已缓存好的文件保留，恢复播放可再触发）
            av?.pause()
            playing = false
            pauseSleepTimer()
            deactivateAudioSession()
        } else {
            clearAutoResumeFlags()
            guard activateAudioSession() else { playing = false; updateNowPlaying(); return }
            av?.play(); av?.rate = rate
            playing = true
            resumeSleepTimer()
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
        updateOutroSuppression(target: target)
        if sleepMinutes == -1, duration > 0 {
            refreshEndOfChapterSleep(duration: duration, position: target)
        }
        updateNowPlaying(elapsedOverride: target)
    }
    /// 手动拖动/快进落点在片尾区内则抑制片尾跳过（尊重手动定位），拖回片尾区外则重新允许
    func updateOutroSuppression(target: Double) {
        guard let store, store.skipOutro > 0, duration > 0 else { return }
        outroTriggered = duration - target <= Double(store.skipOutro)
    }
    func seek(toFraction f: Double) {
        guard duration > 0 else { return }
        let target = f * duration
        av?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        current = target
        progress = f
        updateOutroSuppression(target: target)
        if sleepMinutes == -1 {
            refreshEndOfChapterSleep(duration: duration, position: target)
        }
        saveResume()
        updateNowPlaying(elapsedOverride: target)
    }
    func setRate(_ r: Float) {
        rate = r
        if playing { av?.rate = r }
        updateNowPlaying()
    }
    func formatSleepCountdown() -> String? {
        guard sleepMinutes != 0 else { return nil }
        let sec: Int
        if let end = sleepEndDate {
            sec = max(0, Int(ceil(end.timeIntervalSinceNow)))
        } else if let paused = sleepPausedRemaining {
            sec = max(0, Int(ceil(paused)))
        } else {
            sec = max(0, sleepRemainingSeconds)
        }
        if sec >= 3600 {
            return String(format: "%d:%02d:%02d", sec / 3600, (sec % 3600) / 60, sec % 60)
        }
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
    private func refreshEndOfChapterSleep(duration d: Double, position pos: Double) {
        guard sleepMinutes == -1, d > 0 else { return }
        let rem = max(0, d - pos)
        let capped = min(rem, 7200)
        sleepHint = rem > 7200 ? "当前章剩余超2小时，已按最多2小时兜底关闭" : ""
        sleepRemainingSeconds = Int(ceil(capped))
        if playing {
            sleepEndDate = Date().addingTimeInterval(capped)
            sleepPausedRemaining = nil
            startSleepTickTimer()
        } else {
            sleepEndDate = nil
            sleepPausedRemaining = capped
        }
    }
    func setSleep(_ minutes: Int) {
        sleepTickTimer?.invalidate()
        sleepTickTimer = nil
        sleepEndDate = nil
        sleepPausedRemaining = nil
        sleepHint = ""
        av?.volume = 1.0
        sleepMinutes = minutes
        if minutes > 0 {
            let total = TimeInterval(minutes) * 60
            sleepRemainingSeconds = Int(total)
            if playing {
                sleepEndDate = Date().addingTimeInterval(total)
                startSleepTickTimer()
            } else {
                sleepPausedRemaining = total
            }
        } else if minutes == -1 {
            let itemDur = av?.currentItem?.duration.seconds ?? 0
            let chDur = chapters.indices.contains(index) ? chapters[index].duration : 0
            let effDur = (itemDur.isFinite && itemDur > 0) ? itemDur : (duration > 0 ? duration : chDur)
            if effDur > 0 {
                refreshEndOfChapterSleep(duration: effDur, position: current)
            } else {
                sleepHint = "当前章时长未知，已按最多2小时兜底关闭"
                let cap: TimeInterval = 7200
                sleepRemainingSeconds = Int(cap)
                if playing {
                    sleepEndDate = Date().addingTimeInterval(cap)
                    startSleepTickTimer()
                } else {
                    sleepPausedRemaining = cap
                }
            }
        } else {
            sleepRemainingSeconds = 0
        }
    }
    func pauseSleepTimer() {
        sleepTickTimer?.invalidate()
        sleepTickTimer = nil
        av?.volume = 1.0
        if let end = sleepEndDate {
            sleepPausedRemaining = max(1, end.timeIntervalSinceNow)
            sleepEndDate = nil
            sleepRemainingSeconds = Int(ceil(sleepPausedRemaining ?? 0))
        }
    }
    func resumeSleepTimer() {
        guard sleepMinutes != 0 else { return }
        if let rem = sleepPausedRemaining {
            sleepEndDate = Date().addingTimeInterval(rem)
            sleepPausedRemaining = nil
            sleepRemainingSeconds = Int(ceil(rem))
        }
        if sleepEndDate != nil || sleepMinutes == -1 {
            startSleepTickTimer()
        }
    }
    func startSleepTickTimer() {
        sleepTickTimer?.invalidate()
        sleepTickTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshSleepCountdown()
        }
    }
    func refreshSleepCountdown() {
        guard sleepMinutes != 0 else { return }
        if let end = sleepEndDate {
            guard playing else { return }
            let rem = end.timeIntervalSinceNow
            if rem <= 0 {
                stopBySleep()
            } else {
                sleepRemainingSeconds = Int(ceil(rem))
                if rem <= 15 {
                    av?.volume = Float(max(0.05, rem / 15.0))
                } else if av?.volume != 1.0 {
                    av?.volume = 1.0
                }
            }
        } else if let paused = sleepPausedRemaining {
            sleepRemainingSeconds = Int(ceil(paused))
        }
    }
    func stopBySleep() {
        clearAutoResumeFlags()
        sleepTickTimer?.invalidate()
        sleepTickTimer = nil
        sleepEndDate = nil
        sleepPausedRemaining = nil
        sleepMinutes = 0
        sleepRemainingSeconds = 0
        sleepHint = ""
        av?.pause()
        av?.volume = 1.0
        deactivateAudioSession()
        playing = false
        saveResume()
        updateNowPlaying()
    }
    /// 取消提前缓存：在途任务取消；clearFiles 时连已缓存文件一起清（关开关/清源）。
    /// 暂停/切集只取消任务不清文件，已缓存好的下一集切过去仍可直接播。
    func cancelPreload(clearFiles: Bool) {
        preloadTask?.cancel()
        preloadTask = nil
        preloadKey = ""
        if clearFiles { cleanupPrecache() }
    }
    func cancelCurrentCache() {
        currentCacheTask?.cancel()
        currentCacheTask = nil
        currentCacheKey = ""
    }
    /// 当前集的音频缓存文件（正在播的这集，清理时保留不打断播放）
    func currentEpisodeCacheURL() -> URL? {
        guard let book, currentChapterId > 0 else { return nil }
        return precacheFileURL(bookId: book.id, chapterId: currentChapterId)
    }
    /// 清除音频缓存：取消在途缓存任务，删当前集+下一集缓存文件，
    /// 但保留正在播的这集文件；手动下载不在缓存目录，不受影响。
    func clearAudioCache() {
        cancelCurrentCache()
        cancelPreload(clearFiles: false)
        cleanupPrecache(keeping: currentEpisodeCacheURL())
    }
    /// 音频缓存超上限删最旧（正在播的保留）
    func enforceAudioCacheLimit() {
        prunePrecacheToLimit(keeping: currentEpisodeCacheURL())
    }
    /// 集数缓存只留当前集 + 下一集（提前缓存目标）：听完自动切集、手动切集/换书后
    /// 立即删掉之前听过的集缓存。正在播的当前集不删；手动下载不在缓存目录，不受影响。
    func pruneEpisodeCache(extraKeep: [URL] = []) {
        guard let book else { prunePrecache(protected: extraKeep); return }
        var keep = extraKeep
        if currentChapterId > 0 {
            keep.append(precacheFileURL(bookId: book.id, chapterId: currentChapterId))
        }
        if chapters.indices.contains(index + 1) {
            keep.append(precacheFileURL(bookId: book.id, chapterId: chapters[index + 1].id))
        }
        prunePrecache(protected: keep)
    }
    /// 把一集音频整集下载到集数缓存（当前集缓存与提前缓存下一集共用）。
    /// m3u8/非 2xx/太小（错误页）/太大（约 300MB）都放弃并返回 false，静默走在线播。
    func downloadEpisodeToCache(remoteURL: URL, dest: URL) async -> Bool {
        guard !remoteURL.path.lowercased().hasSuffix(".m3u8"),
              let (tmp, response) = try? await URLSession.shared.download(from: remoteURL) else { return false }
        if Task.isCancelled { try? FileManager.default.removeItem(at: tmp); return false }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tmp); return false
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 10_000, size < 300_000_000 else {
            try? FileManager.default.removeItem(at: tmp); return false
        }
        let fm = FileManager.default
        try? fm.removeItem(at: dest)
        return (try? fm.moveItem(at: tmp, to: dest)) != nil
    }
    /// 当前集边播边缓存：复用本次播放已取到的地址后台下载，不重复取播放地址、
    /// 不影响正在播的流；已下载/已缓存不重复下；尊重仅 Wi-Fi 下载；失败静默，
    /// 下次仍在线播。缓存完成后只留当前集 + 下一集，正在播的这集不删。
    func cacheCurrentEpisode(book: Book, chapter: Chapter, remoteURL: URL) {
        guard store?.sourceActive == true, audioCacheEnabled() else { return }
        let key = "\(book.id)|\(chapter.id)"
        guard currentCacheKey != key else { return } // 同一集只触发一次，失败不反复重试
        if FileManager.default.fileExists(atPath: localFileURL(bookId: book.id, chapterId: chapter.id).path) { return }
        let dest = precacheFileURL(bookId: book.id, chapterId: chapter.id)
        if FileManager.default.fileExists(atPath: dest.path) { currentCacheKey = key; return }
        if store?.downloadWiFiOnly == true && !isOnWiFi { return }
        currentCacheKey = key
        currentCacheTask = Task { [weak self] in
            // 稍等几秒再下，让播放先稳定起播，避免和流抢带宽
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            guard await self?.downloadEpisodeToCache(remoteURL: remoteURL, dest: dest) == true else { return }
            await MainActor.run {
                guard let self else { return }
                guard self.currentCacheKey == key else { self.enforceAudioCacheLimit(); return }
                self.enforceAudioCacheLimit() // 超上限删最旧，正在播的保留
            }
        }
    }
    /// 本集快结束时后台提前缓存下一集整集到集数缓存（缓存只留当前集 + 下一集）。
    /// 已下载/已预缓存/无下一集/仅 Wi-Fi 且在蜂窝时不触发；失败静默，
    /// 正常切集仍走原流程（重新取播放地址在线播），signed URL 过期也无碍——
    /// 缓存的是音频文件本身。m3u8 播放列表无法整集缓存，跳过。
    func maybePreloadNext() {
        guard store?.sourceActive == true, audioCacheEnabled(), store?.preloadNextEnabled ?? true,
              let book, index + 1 < chapters.count else { return }
        let next = chapters[index + 1]
        let key = "\(book.id)|\(next.id)"
        guard preloadKey != key else { return } // 同一集只触发一次，失败不反复重试
        if FileManager.default.fileExists(atPath: localFileURL(bookId: book.id, chapterId: next.id).path) { return }
        let dest = precacheFileURL(bookId: book.id, chapterId: next.id)
        if FileManager.default.fileExists(atPath: dest.path) { preloadKey = key; return }
        if store?.downloadWiFiOnly == true && !isOnWiFi { return } // 尊重仅 Wi-Fi 下载
        preloadKey = key
        let bookId = book.id
        preloadTask = Task { [weak self] in
            guard let s = await fetchPlayURL(book: book, chapter: next), let url = URL(string: s) else { return }
            guard await self?.downloadEpisodeToCache(remoteURL: url, dest: dest) == true else { return }
            await MainActor.run {
                guard let self else { return }
                guard !Task.isCancelled, self.preloadKey == key,
                      self.book?.id == bookId else { self.enforceAudioCacheLimit(); return }
                self.enforceAudioCacheLimit() // 超上限删最旧，正在播的保留
            }
        }
    }
    func downloadCurrent() {
        guard store?.sourceActive == true else { return }
        guard let book, currentChapterId > 0, !downloading else { return }
        let bookId = book.id
        let chapterId = currentChapterId
        let chapter = chapters.indices.contains(index) ? chapters[index] : nil
        let dest = localFileURL(bookId: bookId, chapterId: chapterId)
        if FileManager.default.fileExists(atPath: dest.path) { downloadMsg = "本集已下载"; return }
        if store?.downloadWiFiOnly == true && !isOnWiFi {
            downloadMsg = "已开启仅 Wi-Fi 下载，请连接 Wi-Fi 后再下载"
            return
        }
        downloading = true
        downloadMsg = "下载中…"
        Task {
            var ok = false
            let playString: String?
            if let chapter, !chapter.url.isEmpty {
                playString = await fetchPlayURL(book: book, chapter: chapter)
            } else {
                playString = await fetchPlayURL(book: book, chapterId: chapterId)
            }
            if let s = playString, let url = URL(string: s),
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
        // 锁屏/灵动岛标题：设置开启时带「第X集」（标题已含集数则不重复加）
        var displayTitle = title
        if store?.showEpisodeInNowPlaying ?? true, currentChapterId > 0,
           !title.contains("第 \(currentChapterId) 集"), !title.contains("第\(currentChapterId)集") {
            displayTitle = title.isEmpty ? "第 \(currentChapterId) 集" : "第 \(currentChapterId) 集 · \(title)"
        }
        var info: [String: Any] = [MPMediaItemPropertyTitle: displayTitle,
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
                else if self.activateAudioSession() { self.av?.play(); self.av?.rate = self.rate; self.playing = true; self.resumeSleepTimer(); self.updateNowPlaying() }
                else { self.playing = false; self.updateNowPlaying(); return .commandFailed }
                return .success
            }
            c.pauseCommand.addTarget { [weak self] _ in
                guard let self else { return .commandFailed }
                self.clearAutoResumeFlags() // 锁屏手动暂停后不要误恢复
                self.av?.pause(); self.playing = false; self.pauseSleepTimer(); self.deactivateAudioSession(); self.saveResume(); self.updateNowPlaying()
                return .success
            }
            c.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
            c.previousTrackCommand.addTarget { [weak self] _ in self?.prev(); return .success }
            c.skipForwardCommand.isEnabled = true
            c.skipForwardCommand.preferredIntervals = [15]
            c.skipForwardCommand.addTarget { [weak self] event in
                let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
                self?.skip(interval)
                return .success
            }
            c.skipBackwardCommand.isEnabled = true
            c.skipBackwardCommand.preferredIntervals = [15]
            c.skipBackwardCommand.addTarget { [weak self] event in
                let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
                self?.skip(-interval)
                return .success
            }
        }
    }
}

// MARK: - Source import

/// 解析源内容（JSON / JS / 纯文本）。返回提示文案与新增源 id 列表（用于自动测源）。
func importSourceData(_ data: Data, filename: String, store: Store) -> (message: String, addedIds: [String]) {
    guard !data.isEmpty else { return ("导入失败：文件是空的", []) }
    // 去 BOM，依次尝试 utf8 / utf16
    var bytes = data
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = Data(bytes.dropFirst(3)) }
    let text = String(data: bytes, encoding: .utf8)
        ?? String(data: bytes, encoding: .utf16)
        ?? String(decoding: bytes, as: UTF8.self)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return ("导入失败：内容为空", []) }
    // 通用规则引擎：任意 Legado 格式 JSON 书源都可导入并按源内规则运行；
    // 只有格式不对（缺 searchUrl / ruleSearch 等关键字段）才拒绝，不保存不启用。
    guard let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) else {
        return ("源格式不支持：需要 Legado 格式 JSON 书源（包含 searchUrl 和 ruleSearch）", [])
    }
    let dicts: [[String: Any]]
    if let arr = obj as? [[String: Any]] { dicts = arr }
    else if let d = obj as? [String: Any] { dicts = [d] }
    else { dicts = [] }
    // 数组里可能有多个源：合法的全部进列表，跳过重复源
    var valid: [(name: String, content: String)] = []
    for d in dicts {
        guard let data = try? JSONSerialization.data(withJSONObject: d),
              let content = String(data: data, encoding: .utf8),
              let parsed = LegadoSource.parse(content) else { continue }
        var name = parsed.name
        if name.isEmpty {
            for key in ["name", "title", "sourceName"] {
                if let n = d[key] as? String, !n.isEmpty { name = n; break }
            }
        }
        if name.isEmpty {
            let base = (filename as NSString).deletingPathExtension
            name = base.isEmpty ? "已导入源" : base
        }
        valid.append((name, content))
    }
    guard !valid.isEmpty else {
        return ("源格式不支持：需要 Legado 格式 JSON 书源（包含 searchUrl 和 ruleSearch）", [])
    }
    var addedIds: [String] = []
    var skipped = 0
    var lastSingleMsg = ""
    for item in valid.reversed() {
        let res = store.addSource(name: item.name, content: item.content)
        lastSingleMsg = res.message
        if let aid = res.addedId { addedIds.append(aid) }
        if res.skippedDuplicate { skipped += 1 }
    }
    if valid.count == 1 {
        return (lastSingleMsg + (addedIds.isEmpty ? "" : "，正在自动测试…"), addedIds)
    }
    var msg = "导入完成：新增 \(addedIds.count) 个源"
    if skipped > 0 { msg += "，已存在跳过 \(skipped) 个" }
    if !addedIds.isEmpty { msg += "，正在自动测试…" }
    return (msg, addedIds)
}

func importSource(_ url: URL, store: Store) -> (message: String, addedIds: [String]) {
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
        return ("导入失败：读不到「\(url.lastPathComponent)」，请确认文件已下载到本机（不是仅 iCloud 占位），或换粘贴/链接导入", [])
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
    static func topViewController() -> UIViewController? {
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
    @State var renameTargetId = ""
    @State var renameText = ""
    @State var showRenameAlert = false
    @FocusState var focused: Bool
    func show(_ m: String) { msg = m; showMsg = true }
    func handleImportResult(_ res: (message: String, addedIds: [String])) {
        show(res.message)
        if !res.addedIds.isEmpty {
            Task { await store.testSources(ids: res.addedIds) }
        }
    }
    var hasFailedSources: Bool {
        store.sources.contains { $0.enabled && (!$0.isValid || ($0.lastTestStatus?.isFailure == true)) }
    }
    var body: some View {
        Form {
            Section("书源概览") {
                HStack {
                    Label(store.sourceActive ? "已启用 \(store.enabledSources.count) 个书源" : "未启用书源",
                          systemImage: store.sourceActive ? "checkmark.circle.fill" : "doc")
                    Spacer()
                    Text("共 \(store.sources.count) 个")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !store.sources.isEmpty {
                    HStack(spacing: 12) {
                        Button {
                            let ids = store.sources.map(\.id)
                            Task { await store.testSources(ids: ids) }
                        } label: {
                            Label(store.testingSourceIds.isEmpty ? "一键测全部" : "测试中(\(store.testingSourceIds.count))",
                                  systemImage: "network")
                        }
                        .disabled(!store.testingSourceIds.isEmpty)
                        Spacer()
                        Button("一键禁用失效源") {
                            let n = store.disableInvalidSources()
                            show(n > 0 ? "已禁用 \(n) 个失效书源" : "暂无可禁用的失效源")
                        }
                        .disabled(!hasFailedSources)
                    }
                    .font(.subheadline)
                }
            }
            Section("书源列表（\(store.sources.count)）") {
                if store.sources.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("暂无书源", systemImage: "doc.badge.plus")
                            .foregroundStyle(.secondary)
                        Text("用下方任意一种方式导入书源，已启用的源都会参与推荐和全源搜索。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(store.sortedSources) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                if item.isPinned {
                                    Image(systemName: "pin.fill")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Text(item.displayName)
                                    .foregroundStyle(item.enabled ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                            }
                            HStack(spacing: 6) {
                                Text(item.isValid ? (item.enabled ? "已启用" : "已禁用") : "格式不支持")
                                if store.testingSourceIds.contains(item.id) {
                                    Text("测源中…")
                                } else if let st = item.lastTestStatus {
                                    Text(st.label)
                                    if let ms = item.lastTestLatencyMs, ms > 0 {
                                        Text("\(ms)ms")
                                    }
                                    if let dt = item.lastTestedAt {
                                        Text(dt, style: .time)
                                    }
                                }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if store.testingSourceIds.contains(item.id) {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("测试") {
                                Task { await store.testSources(ids: [item.id]) }
                            }
                            .font(.caption).buttonStyle(.bordered)
                        }
                        Toggle("", isOn: Binding(
                            get: { item.enabled },
                            set: { _ in store.toggleSourceEnabled(id: item.id) }
                        ))
                        .labelsHidden()
                        .disabled(!item.isValid)
                    }
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button {
                            store.toggleSourcePin(id: item.id)
                        } label: {
                            Label(item.isPinned ? "取消置顶" : "置顶",
                                  systemImage: item.isPinned ? "pin.slash" : "pin")
                        }
                        Button {
                            renameTargetId = item.id
                            renameText = item.alias ?? item.name
                            showRenameAlert = true
                        } label: {
                            Label("重命名/备注", systemImage: "pencil")
                        }
                        Button {
                            Task { await store.testSources(ids: [item.id]) }
                        } label: {
                            Label("测试书源", systemImage: "network")
                        }
                        if item.isValid {
                            Button {
                                store.toggleSourceEnabled(id: item.id)
                            } label: {
                                Label(item.enabled ? "禁用" : "启用",
                                      systemImage: item.enabled ? "pause.circle" : "checkmark.circle")
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            store.deleteSource(id: item.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
                .onDelete { offsets in
                    let sorted = store.sortedSources
                    let ids = offsets.map { sorted[$0].id }
                    ids.forEach { store.deleteSource(id: $0) }
                }
                if !store.sources.isEmpty {
                    Text("开关控制是否参与搜索与推荐；长按可置顶、重命名备注或单源测试；左滑可删除。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("导入新源") {
                Button {
                    dismissKeyboard()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    let presented = SourceDocumentPicker.shared.present { url in
                        handleImportResult(importSource(url, store: store))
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
                    handleImportResult(importSourceData(Data(pasteText.utf8), filename: "粘贴源", store: store))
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
        .alert(msg, isPresented: $showMsg) { Button("好", role: .cancel) {} }
        .alert("重命名/备注书源", isPresented: $showRenameAlert) {
            TextField("输入备注名（留空恢复原名）", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") {
                store.renameSource(id: renameTargetId, alias: renameText)
            }
        }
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
            handleImportResult(importSourceData(data, filename: url.lastPathComponent, store: store))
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
    var sourceLabel: String? = nil
    @AppStorage("fontSizeLevel") var fontSizeLevel = 1 // 设置-字体大小：0小/1标准/2大
    var titleSize: CGFloat { fontSizeLevel == 0 ? 14 : (fontSizeLevel == 2 ? 17 : 15) }
    var subSize: CGFloat { fontSizeLevel == 0 ? 11 : (fontSizeLevel == 2 ? 13 : 12) }
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            CoverImage(url: b.cover, maxPixel: 160)
                .frame(width: 54, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: TBStyle.coverRadius, style: .continuous))
                .shadow(color: Color.black.opacity(0.14), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: 5) {
                // 固定两行高度，书名长短不同卡片也对齐
                Text(b.title)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2).truncationMode(.tail)
                    .frame(minHeight: fontSizeLevel == 2 ? 46 : 40, alignment: .topLeading)
                HStack(spacing: 8) {
                    if !b.author.isEmpty {
                        Text(b.author).font(.system(size: subSize)).foregroundStyle(.secondary).lineLimit(1)
                    } else if !b.intro.isEmpty {
                        Text(b.intro).font(.system(size: subSize)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if b.count > 0 {
                        Text("共 \(b.count) 集")
                            .font(.system(size: subSize - 1, weight: .medium))
                            .foregroundStyle(TBStyle.accent)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(TBStyle.accent.opacity(0.12), in: Capsule())
                    }
                    if let sourceLabel, !sourceLabel.isEmpty {
                        Text(sourceLabel)
                            .font(.system(size: subSize - 1))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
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

/// Apple Music 左下角同款音频输出选择：系统 AVRoutePickerView 只负责点按弹出
/// 输出选择（iPhone / 耳机 / 蓝牙等），自身 AirPlay 三角图标设为透明隐藏，
/// 界面上显示的是下层手机/耳机 SF Symbol + iPhone/设备名，透明 picker 覆盖整行承接点按。
struct RoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .clear
        v.activeTintColor = .clear
        v.backgroundColor = .clear
        v.prioritizesVideoDevices = false
        // 允许被 SwiftUI 拉伸到覆盖整行（图标+设备名），点哪都能打开选择器
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = .clear
        uiView.activeTintColor = .clear
        uiView.backgroundColor = .clear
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

/// 推荐页统一导航路径：搜索结果与选集都走同一条 value 导航，
/// 避免 isPresented 与 value 两种 destination 混用时点书多跳/重影。
enum RecommendRoute: Hashable {
    case search(String)
    case book(Book)
}

struct RecommendView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var keyword = ""
    @State var books: [Book] = []
    @State var msg = ""
    @State var selectedCategory = ""
    @State var loading = false
    @State var suggestions: [String] = []
    @State var suggestTask: Task<Void, Never>?
    @FocusState var searchFocused: Bool
    @State var showSourceManage = false
    @State var navPath: [RecommendRoute] = []
    @State var didSilentRefreshKey = ""
    init(player: Player, store: Store) {
        _player = ObservedObject(wrappedValue: player)
        _store = ObservedObject(wrappedValue: store)
        // 冷启动首帧直接显示上次缓存书单+分类（按所选书源隔离），后台再静默刷新
        if let cache = store.cachedRecommend(for: store.recommendSourceId) {
            _books = State(initialValue: cache.books)
            _selectedCategory = State(initialValue: cache.category)
        }
    }
    let hotWords = ["三体", "盗墓笔记", "鬼吹灯", "凡人修仙传", "斗破苍穹", "庆余年", "雪中悍刀行", "诡秘之主"]
    /// 推荐分类来自当前所选书源（或全部启用源）
    var categories: [(String, String)] { store.exploreCategories(for: store.recommendSourceId) }
    var recommendSourceLabel: String {
        if store.recommendSourceId.isEmpty { return "全部" }
        return store.enabledSources.first(where: { $0.id == store.recommendSourceId })?.displayName ?? "全部"
    }
    var body: some View {
        NavigationStack(path: $navPath) {
            VStack(spacing: 12) {
                HStack(alignment: .center) {
                    PageTitle(title: "推荐")
                    if store.sourceActive {
                        Menu {
                            Button {
                                switchRecommendSource("")
                            } label: {
                                if store.recommendSourceId.isEmpty {
                                    Label("全部", systemImage: "checkmark")
                                } else { Text("全部") }
                            }
                            Divider()
                            ForEach(store.enabledSources) { src in
                                Button {
                                    switchRecommendSource(src.id)
                                } label: {
                                    if store.recommendSourceId == src.id {
                                        Label(src.displayName, systemImage: "checkmark")
                                    } else { Text(src.displayName) }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(recommendSourceLabel)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color(.secondarySystemFill), in: Capsule())
                        }
                        .padding(.top, 8)
                    }
                }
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
                            .onSubmit { startSearch(keyword) }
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
                    Button { startSearch(keyword) } label: {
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
                // 搜索下拉：点搜索框聚焦时显示（不再常驻占推荐页）——
                // 关键词为空显示搜索历史（带清空），输入后显示联想词（历史+推荐书名+热门词）；
                // 失焦/点选搜索后收起，点历史词直接搜索跳二级页。
                if searchFocused && (keyword.trimmingCharacters(in: .whitespaces).isEmpty
                                      ? !store.searchHistory.isEmpty : !suggestions.isEmpty) {
                    VStack(alignment: .leading, spacing: 0) {
                        if keyword.trimmingCharacters(in: .whitespaces).isEmpty {
                            HStack {
                                Text("搜索历史").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                Spacer()
                                Button {
                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { store.searchHistory = [] }
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "trash").font(.caption)
                                        Text("清空").font(.caption)
                                    }
                                    .foregroundStyle(.secondary)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(PressScaleButtonStyle())
                            }
                            .padding(.top, 12).padding(.horizontal, 14).padding(.bottom, 2)
                        }
                        ForEach(keyword.trimmingCharacters(in: .whitespaces).isEmpty ? store.searchHistory : suggestions, id: \.self) { s in
                            Button { startSearch(s) } label: {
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
                            if s != (keyword.trimmingCharacters(in: .whitespaces).isEmpty ? store.searchHistory : suggestions).last { Divider().opacity(0.5).padding(.leading, 42) }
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
                if !categories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories.indices, id: \.self) { i in
                            Button {
                                searchFocused = false; dismissKeyboard()
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { selectedCategory = categories[i].0 }
                                Task { await loadCategory(categories[i].0, categories[i].1) }
                            } label: {
                                Text(categories[i].0)
                                    .font(.subheadline.weight(selectedCategory == categories[i].0 ? .semibold : .regular))
                                    .foregroundStyle(selectedCategory == categories[i].0 ? TBStyle.onAccent : Color.primary)
                                    .padding(.horizontal, 15).padding(.vertical, 8)
                                    .background {
                                        if selectedCategory == categories[i].0 {
                                            Capsule().fill(Color.primary)
                                                .shadow(color: Color.black.opacity(0.16), radius: 7, y: 3)
                                        } else {
                                            Capsule().fill(Color(.secondarySystemFill))
                                        }
                                    }
                                    .overlay(Capsule().stroke(Color.primary.opacity(selectedCategory == categories[i].0 ? 0 : 0.06), lineWidth: 0.7))
                            }
                            .buttonStyle(PressScaleButtonStyle())
                        }
                    }
                }
                }
                if !msg.isEmpty { Text(msg).font(.caption).foregroundStyle(.secondary) }
                if loading && books.isEmpty {
                    SkeletonBookList()
                } else if books.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "books.vertical").font(.system(size: 32)).foregroundStyle(.secondary)
                        Text(msg.isEmpty ? "当前书源暂无推荐内容或已失效，可切换其他书源" : msg)
                            .font(.subheadline).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 32)
                    Spacer()
                } else {
                    List(books) { b in
                        NavigationLink(value: RecommendRoute.book(b)) {
                            BookRow(b: b, sourceLabel: store.recommendSourceId.isEmpty ? b.sourceName : nil)
                        }
                    }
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
            .animation(.spring(response: 0.4, dampingFraction: 0.88), value: searchFocused)
            .animation(.spring(response: 0.4, dampingFraction: 0.88), value: store.searchHistory)
            .animation(.easeInOut(duration: 0.3), value: loading)
            .navigationBarHidden(true)
            .navigationDestination(for: RecommendRoute.self) { route in
                switch route {
                case .search(let kw):
                    SearchResultsView(initialKeyword: kw, player: player, store: store)
                case .book(let b):
                    ChapterView(book: b, player: player, store: store)
                }
            }
            .task {
                // 冷启动：已有缓存先显示，只后台静默刷新一次（同源同分类不重复请求）；
                // 无缓存才走骨架屏正常加载。
                guard store.sourceActive, let first = categories.first else { return }
                let target = categories.first(where: { $0.0 == selectedCategory }) ?? first
                selectedCategory = target.0
                let key = "\(store.recommendSourceId)|\(target.1)"
                guard didSilentRefreshKey != key else { return }
                didSilentRefreshKey = key
                await loadCategory(target.0, target.1)
            }
            .onChange(of: store.enabledSources.map(\.id)) { _, _ in
                if !store.recommendSourceId.isEmpty && !store.enabledSources.contains(where: { $0.id == store.recommendSourceId }) {
                    store.recommendSourceId = ""
                }
                reloadRecommendForCurrentSource()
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
            .onChange(of: store.searchHistory) { _, _ in
                // 设置里清除/备份恢复搜索历史后，联想下拉立即同步
                let kw = keyword.trimmingCharacters(in: .whitespaces)
                suggestions = kw.isEmpty ? [] : computeSuggestions(kw)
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
    func switchRecommendSource(_ id: String) {
        guard store.recommendSourceId != id else { return }
        store.recommendSourceId = id
        reloadRecommendForCurrentSource()
    }
    func reloadRecommendForCurrentSource() {
        msg = ""; suggestions = []; loading = false
        let cats = categories
        guard store.sourceActive, let first = cats.first else {
            books = []; selectedCategory = ""
            if store.sourceActive { msg = "当前书源暂无推荐分类，可直接搜索书名" }
            return
        }
        let sid = store.recommendSourceId
        if let cache = store.cachedRecommend(for: sid) {
            books = cache.books
            selectedCategory = cats.contains(where: { $0.0 == cache.category }) ? cache.category : first.0
            let tpl = cats.first(where: { $0.0 == selectedCategory })?.1 ?? first.1
            didSilentRefreshKey = "\(sid)|\(tpl)"
            Task { await loadCategory(selectedCategory, tpl) }
        } else {
            books = []
            selectedCategory = first.0
            didSilentRefreshKey = "\(sid)|\(first.1)"
            Task { await loadCategory(first.0, first.1) }
        }
    }
    func loadCategory(_ category: String, _ template: String) async {
        guard store.sourceActive else { return } // 未导入源不请求接口
        let sourceId = store.recommendSourceId
        let silent = !books.isEmpty // 已有缓存/书单时静默刷新：不闪骨架屏、不清空
        if !silent { loading = true }
        let list: [Book]?
        if sourceId.isEmpty {
            // 「全部」模式：并发限流 10，每源最多取 8 条，谁先返回谁先上屏，不空白死等
            let targets = store.enabledSources
            var merged: [Book] = []
            var seenKeys = Set<String>()
            await withTaskGroup(of: [Book].self) { group in
                var iter = targets.makeIterator()
                func enqueue(_ item: SourceItem) {
                    let tpl = LegadoSource.parse(item.content)?.explore.first(where: { $0.0 == category })?.1
                        ?? LegadoSource.parse(item.content)?.explore.first?.1
                    guard let tpl else { return }
                    group.addTask {
                        let res = await fetchExploreBooks(template: tpl, sourceItem: item) ?? []
                        return Array(res.prefix(8))
                    }
                }
                for _ in 0..<SearchConfig.maxConcurrentSourceRequests {
                    guard let item = iter.next() else { break }
                    enqueue(item)
                }
                while let batch = await group.next() {
                    guard store.recommendSourceId == sourceId, selectedCategory == category else {
                        group.cancelAll()
                        if !silent { loading = false }
                        return
                    }
                    var added = false
                    for b in batch {
                        let t = b.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let a = b.author.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let k = (!t.isEmpty && !a.isEmpty) ? "\(t)|\(a)" : "\(b.sourceId ?? "")|\(b.id)"
                        if seenKeys.insert(k).inserted {
                            merged.append(b)
                            added = true
                        }
                    }
                    if added && !silent {
                        books = merged
                    }
                    if let next = iter.next() { enqueue(next) }
                }
            }
            list = merged
        } else if let src = store.enabledSources.first(where: { $0.id == sourceId }) {
            list = await fetchExploreBooks(template: template, sourceItem: src)
        } else {
            list = nil
        }
        // 请求期间切了源/分类：旧结果直接丢弃，避免串源覆盖
        guard store.recommendSourceId == sourceId, selectedCategory == category else {
            if !silent { loading = false }
            return
        }
        if let list {
            if !list.isEmpty || !silent {
                books = list
                msg = books.isEmpty ? "当前书源暂无推荐内容或已失效，可切换其他书源" : ""
                store.saveRecommendCache(for: sourceId, category: category, template: template, books: list)
            }
        } else if !silent {
            msg = "加载失败，检查网络或切换书源"
        }
        loading = false
    }
    /// 搜索统一入口：记录历史后跳转二级「搜索结果」页，推荐列表/分类保持原样
    func startSearch(_ raw: String) {
        guard store.sourceActive else { return } // 未导入源不搜索
        let kw = raw.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        keyword = kw
        store.addSearch(kw)
        suggestions = []; searchFocused = false; dismissKeyboard()
        // 只 push 一次：已在同一搜索页时不重复入栈
        if navPath.last != .search(kw) { navPath.append(.search(kw)) }
    }
}

/// 二级搜索结果页：标题显示关键词+结果数，左上返回（系统导航栏，支持侧滑返回），
/// 顶部搜索框预填关键词可再次搜索；点书进选集（复用 Book 导航目标）。
struct SearchResultsView: View {
    let initialKeyword: String
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var keyword = ""
    @State var groups: [SearchBookGroup] = []
    @State var msg = ""
    @State var loading = false
    @State var searchedKeyword = ""
    @State var pendingGroup: SearchBookGroup? = nil
    @State var pickedBook: Book? = nil
    @State var searchTask: Task<Void, Never>? = nil
    @State var searchGen: Int = 0
    @FocusState var searchFocused: Bool
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(searchFocused ? Color.primary : Color.secondary)
                    TextField("搜书名", text: $keyword)
                        .font(.system(size: 16))
                        .tint(.primary)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .onSubmit { startRunSearch() }
                    if !keyword.isEmpty {
                        Button { keyword = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16)).foregroundStyle(.tertiary)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14).frame(height: 44)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(searchFocused ? Color.primary.opacity(0.35) : Color.primary.opacity(0.08),
                                          lineWidth: searchFocused ? 1.2 : 0.7))
                Button { startRunSearch() } label: {
                    Text("搜索").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TBStyle.onAccent).lineLimit(1)
                        .padding(.horizontal, 20).frame(height: 44)
                        .background(Color.primary, in: Capsule())
                }
                .buttonStyle(PressScaleButtonStyle())
                .opacity(keyword.trimmingCharacters(in: .whitespaces).isEmpty ? 0.55 : 1)
            }
            HStack {
                Text("「\(searchedKeyword)」").font(.headline).lineLimit(1)
                if loading {
                    ProgressView().controlSize(.small)
                }
                if !groups.isEmpty || !loading {
                    Text("\(groups.count) 本").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if loading && groups.isEmpty {
                SkeletonBookList()
            } else if groups.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 34)).foregroundStyle(.secondary)
                    Text(msg.isEmpty ? "没搜到，换个书名试试" : msg)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                List(groups) { g in
                    if g.variants.count == 1 {
                        NavigationLink(value: RecommendRoute.book(g.variants[0])) {
                            VStack(alignment: .leading, spacing: 4) {
                                BookRow(b: g.primary)
                                Text("来源：\(g.sourceNames.joined(separator: " · "))")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .padding(.leading, 68)
                            }
                        }
                    } else {
                        Button {
                            pendingGroup = g
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                BookRow(b: g.primary)
                                Text("来源：\(g.sourceNames.joined(separator: " · "))（\(g.variants.count) 个源）")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .padding(.leading, 68)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 16)
        .navigationTitle("搜索结果")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $pickedBook) { b in
            ChapterView(book: b, player: player, store: store)
        }
        .confirmationDialog(
            "选择书源",
            isPresented: Binding(
                get: { pendingGroup != nil },
                set: { if !$0 { pendingGroup = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let g = pendingGroup {
                ForEach(g.variants.indices, id: \.self) { idx in
                    let variant = g.variants[idx]
                    let sName = variant.sourceName ?? "书源 \(idx + 1)"
                    Button(sName) {
                        pendingGroup = nil
                        pickedBook = variant
                    }
                }
            }
            Button("取消", role: .cancel) { pendingGroup = nil }
        } message: {
            Text(pendingGroup?.primary.title ?? "")
        }
        .task {
            if keyword.isEmpty { keyword = initialKeyword }
            if searchedKeyword.isEmpty { startRunSearch() }
        }
        .onDisappear { searchTask?.cancel() }
    }
    func startRunSearch() {
        searchTask?.cancel()
        searchGen += 1
        let gen = searchGen
        searchTask = Task { await runSearch(gen: gen) }
    }
    func runSearch(gen: Int) async {
        guard store.sourceActive else { return }
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searchFocused = false; dismissKeyboard()
        store.addSearch(kw)
        searchedKeyword = kw
        groups = []
        loading = true; msg = ""
        var succeededCount = 0
        var failedCount = 0
        await store.searchAllEnabledSources(keyword: kw) { sourceItem, batch in
            guard !Task.isCancelled, searchGen == gen, searchedKeyword == kw else { return }
            guard let batch else {
                failedCount += 1
                return
            }
            succeededCount += 1
            for b in batch {
                let normTitle = b.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let normAuthor = b.author.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                // 保守合并：书名和作者都非空且相同时才合并，避免不同书误合并
                let key = (!normTitle.isEmpty && !normAuthor.isEmpty)
                    ? "\(normTitle)|\(normAuthor)"
                    : "\(b.sourceId ?? sourceItem.id)|\(b.id)"
                if let idx = groups.firstIndex(where: { $0.id == key }) {
                    if !groups[idx].variants.contains(where: { $0.sourceId == b.sourceId && $0.id == b.id }) {
                        groups[idx].variants.append(b)
                    }
                    let sName = b.sourceName ?? sourceItem.displayName
                    if !groups[idx].sourceNames.contains(sName) {
                        groups[idx].sourceNames.append(sName)
                    }
                } else {
                    let sName = b.sourceName ?? sourceItem.displayName
                    groups.append(SearchBookGroup(id: key, primary: b, variants: [b], sourceNames: [sName]))
                }
            }
        }
        if !Task.isCancelled && searchGen == gen {
            loading = false
            if groups.isEmpty {
                msg = (succeededCount == 0 && failedCount > 0) ? "搜索失败，检查网络或书源" : "没搜到，换个书名试试"
            } else {
                msg = ""
            }
        }
    }
}

// MARK: - Chapters

/// 选集组件：区间跳转 + 倒序 + 集数/章节名列表。每次只渲染 100 集，集多不卡。
struct ChapterPickerView: View {
    let book: Book
    let chapters: [Chapter]
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    var scrollProxy: ScrollViewProxy? = nil
    /// 播放页选集打开时自动滚动定位到当前集（书籍详情页不启用，保持原有区间定位行为）
    var autoScrollToCurrent: Bool = false
    var onPlay: (Int) -> Void
    var isLoading: Bool = true
    @State var rangeStart = 0
    @State var reversed = false
    @State var jump = ""
    @State var highlightChapterId: Int? = nil
    @State var didAutoLocate = false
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
        let text = jump.trimmingCharacters(in: .whitespaces)
        jump = ""
        guard !chapters.isEmpty, let raw = Int(text) else { return }
        // 超出范围钳制到 1...总集数；只定位不播放，点行才播放
        let n = min(max(raw, 1), chapters.count)
        let target = chapters[n - 1]
        rangeStart = (n - 1) / 100 * 100
        withAnimation(.easeInOut(duration: 0.25)) { highlightChapterId = target.id }
        // 先切区间让目标行进入渲染范围，延迟一帧再滚动到目标行居中（倒序同样按行 id 定位）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeInOut(duration: 0.35)) {
                scrollProxy?.scrollTo("chapter-\(target.id)", anchor: .center)
            }
        }
        // 高亮短暂提示后自动消退
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if highlightChapterId == target.id {
                withAnimation(.easeInOut(duration: 0.4)) { highlightChapterId = nil }
            }
        }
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
                    ForEach(ranges.indices, id: \.self) { i in
                        Button("\(ranges[i].0 + 1)-\(ranges[i].1)") {
                            jumpFocused = false; dismissKeyboard(); rangeStart = ranges[i].0
                        }
                        .buttonStyle(.bordered)
                        .tint(rangeStart == ranges[i].0 ? Color.primary : Color.secondary)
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
                        let isHighlighted = highlightChapterId == ch.id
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
                                    .font(.system(size: store.fontSizeLevel == 0 ? 14 : (store.fontSizeLevel == 2 ? 17 : 15)).monospacedDigit())
                                    .frame(minWidth: 44, alignment: .trailing)
                                    .foregroundStyle(isCurrent ? TBStyle.accent : .secondary)
                                Text(ch.title.isEmpty ? "第 \(ch.id) 集" : ch.title)
                                    .font(.system(size: store.fontSizeLevel == 0 ? 14 : (store.fontSizeLevel == 2 ? 17 : 15),
                                                  weight: isCurrent ? .semibold : .regular))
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
                            .background(isHighlighted ? TBStyle.accent.opacity(0.18)
                                        : (isCurrent ? TBStyle.accent.opacity(0.10) : Color.clear))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(isHighlighted ? TBStyle.accent.opacity(0.55) : Color.clear, lineWidth: 1.5))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .id("chapter-\(ch.id)")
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
        if autoScrollToCurrent {
            // 播放页选集：只自动定位一次。章节未加载到当前集时不标记，
            // 等 chapters.count 变化（加载完成）再定位；定位后不再打扰手动滚动。
            guard !didAutoLocate,
                  player.book?.id == book.id,
                  let i = chapters.firstIndex(where: { $0.id == player.currentChapterId }) else { return }
            didAutoLocate = true
            let target = chapters[i]
            rangeStart = i / 100 * 100
            withAnimation(.easeInOut(duration: 0.25)) { highlightChapterId = target.id }
            // 先切到当前集所在区间让目标行进入渲染范围，等 sheet 展开动画后
            // 按行 id 滚动居中（正序/倒序都按 id 定位，不受顺序影响）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                withAnimation(.easeInOut(duration: 0.35)) {
                    scrollProxy?.scrollTo("chapter-\(target.id)", anchor: .center)
                }
            }
            // 临时高亮提示后消退，当前集本身的高亮（左色条/底色/波形图标）常驻
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                if highlightChapterId == target.id {
                    withAnimation(.easeInOut(duration: 0.4)) { highlightChapterId = nil }
                }
            }
            return
        }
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
    @State var chapters: [Chapter]
    @State var loadingChapters: Bool
    @State var showPlayer = false
    @State var appeared = false
    @State var showSourceManage = false
    @State var intro: String
    @State var introExpanded = false
    /// 缓存写入时间：60 秒内刚刷新过就不再重复请求，避免反复进出选集页刷接口
    let cacheSavedAt: Date?
    init(book: Book, player: Player, store: Store) {
        self.book = book
        _player = ObservedObject(wrappedValue: player)
        _store = ObservedObject(wrappedValue: store)
        // 首帧直接用章节缓存显示选集（内存/磁盘），不等网络；无缓存才骨架加载
        let cached = store.sourceActive ? ChapterCache.cached(book) : nil
        _chapters = State(initialValue: cached?.chapters ?? [])
        _loadingChapters = State(initialValue: cached == nil)
        _intro = State(initialValue: cached?.intro ?? "")
        cacheSavedAt = cached?.savedAt
    }
    /// 简介：详情加载补全的优先，其次列表带来的
    var displayIntro: String { intro.isEmpty ? book.intro : intro }
    var effectiveBook: Book {
        var b = book
        if b.intro.isEmpty { b.intro = displayIntro }
        return b
    }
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
        ScrollViewReader { proxy in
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
                            Button(store.isOnShelf(book) ? "已在书架" : "加入书架") {
                                store.toggleShelf(effectiveBook)
                            }
                            .buttonStyle(.borderedProminent).tint(TBStyle.accent).foregroundStyle(TBStyle.onAccent)
                            ShareLink(item: book.id.hasPrefix("http") ? "\(book.title) \(book.id)" : book.title) {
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
                if !displayIntro.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("简介").font(.subheadline.weight(.semibold))
                        Text(displayIntro)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineSpacing(4)
                            .lineLimit(introExpanded ? nil : 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(introExpanded ? "收起" : "展开") {
                            withAnimation(.easeInOut(duration: 0.25)) { introExpanded.toggle() }
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.primary)
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))
                    .shadow(color: Color.black.opacity(0.06), radius: 10, y: 4)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.25)) { introExpanded.toggle() }
                    }
                }
                if let last = store.lastChapter(book),
                   let idx = chapters.firstIndex(where: { $0.id == last.chapterId }) {
                    Button { play(idx) } label: {
                        Label("继续听：\(last.chapterTitle)", systemImage: "play.circle.fill")
                            .lineLimit(1).frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(TBStyle.accent).foregroundStyle(TBStyle.onAccent)
                }
                ChapterPickerView(book: book, chapters: chapters, player: player, store: store, scrollProxy: proxy, onPlay: { play($0) }, isLoading: loadingChapters)
            }.padding()
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 16)
        }
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { appeared = true } }
        .navigationTitle("选集")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(store.colorScheme) // 设置-外观模式全局生效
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
        // 有缓存：已立即显示，后台静默刷新新章/集数（60 秒内刷过的不重复请求）；
        // 无缓存：骨架加载。刷新失败/返回空时保留缓存，不闪空。
        if !chapters.isEmpty, let savedAt = cacheSavedAt,
           Date().timeIntervalSince(savedAt) < 60 {
            loadingChapters = false
            return
        }
        if chapters.isEmpty { loadingChapters = true }
        let result = await fetchChaptersWithIntro(book)
        if !result.chapters.isEmpty {
            chapters = result.chapters
            if !result.intro.isEmpty { intro = result.intro }
            store.updateKnown(bookId: book.id, count: chapters.count)
        }
        loadingChapters = false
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
            if store.sourceActive, let recent = store.history.first {
                Button {
                    if player.book?.id == recent.book.id {
                        player.toggle()
                    } else {
                        player.resumeHistory(recent)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(TBStyle.accent)
                        Text("继续听：\(recent.book.title) · \(recent.chapterTitle)")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
            }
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
                                                    .frame(width: geo.size.width * CGFloat(min(1, Double(last.chapterId) / Double(total))))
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
            // 书架封面缓存：打开书架/书架变化时预下载全部封面到磁盘缓存（已有跳过），
            // 封面首帧读本地缓存立即显示，不重新加载
            .task(id: store.shelf.map { $0.cover }.joined(separator: "|")) {
                CoverImageLoader.shared.prefetch(store.shelf.map { $0.cover }, maxPixel: 160)
            }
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


// MARK: - Settings

/// 设置页：播放 / 下载与缓存（存储空间二级页）/ 外观 三组，全部持久化并接真实逻辑
struct SettingsView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var showClearSearchConfirm = false
    @State var pendingBackup: Store.TingBookBackup?
    @State var showImportConfirm = false
    @State var backupMsg = ""
    @State var showBackupMsg = false
    func showBackup(_ m: String) { backupMsg = m; showBackupMsg = true }
    /// 导出备份：生成带日期的 JSON 文件，弹系统分享（可保存到「文件」/发送）
    func exportBackup() {
        guard let data = store.makeBackupData() else {
            showBackup("导出失败：生成备份数据出错，请重试"); return
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        let name = "听书备份-\(f.string(from: Date())).json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            showBackup("导出失败：写文件出错（\(error.localizedDescription)）"); return
        }
        guard let top = SourceDocumentPicker.topViewController() else {
            showBackup("导出失败：打不开分享面板，请重试"); return
        }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // iPad 需要锚点，否则分享面板会崩溃
        activity.popoverPresentationController?.sourceView = top.view
        activity.popoverPresentationController?.sourceRect = CGRect(
            x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        top.present(activity, animated: true)
    }
    /// 导入备份：复用 UIKit 文档选择器选文件，校验通过后弹确认覆盖
    func pickBackup() {
        let presented = SourceDocumentPicker.shared.present { url in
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
                showBackup("导入失败：读不到「\(url.lastPathComponent)」，请确认文件已下载到本机（不是仅 iCloud 占位）")
                return
            }
            let parsed = Store.parseBackup(data)
            if let error = parsed.error {
                showBackup(error)
            } else if let backup = parsed.backup {
                pendingBackup = backup
                showImportConfirm = true
            }
        }
        if !presented { showBackup("导入失败：打不开文件选择器，请重试") }
    }
    /// 确认覆盖恢复：先停播（避免旧续播被写回），恢复数据，再按新续播记录恢复迷你条
    func applyPendingBackup() {
        guard let backup = pendingBackup else { return }
        pendingBackup = nil
        player.stopAndClear()
        store.applyBackup(backup)
        // 等 Root 的源切换监听处理完再恢复续播，避免刚恢复就被停播清掉
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if store.sourceActive { player.restoreFromStore() }
        }
        showBackup("恢复成功：书架 \(backup.shelf?.count ?? store.shelf.count) 本、书源 \(backup.sources?.count ?? store.sources.count) 个已生效")
    }
    var body: some View {
        Form {
            Section("播放") {
                Stepper("片头跳过 \(store.skipIntro) 秒", value: $store.skipIntro, in: 0...120, step: 5)
                Stepper("片尾跳过 \(store.skipOutro) 秒", value: $store.skipOutro, in: 0...120, step: 5)
                Picker("默认播放倍速", selection: $store.defaultRate) {
                    Text("0.75×").tag(0.75)
                    Text("1×").tag(1.0)
                    Text("1.25×").tag(1.25)
                    Text("1.5×").tag(1.5)
                    Text("2×").tag(2.0)
                }
                Toggle("耳机断开自动暂停", isOn: $store.pauseOnHeadphoneDisconnect).tint(.green)
                Toggle("锁屏显示集数", isOn: $store.showEpisodeInNowPlaying).tint(.green)
                    .onChange(of: store.showEpisodeInNowPlaying) { _, _ in
                        player.updateNowPlaying() // 立即刷新锁屏/灵动岛标题
                    }
                Toggle("启动自动续播", isOn: $store.autoResumeOnLaunch).tint(.green)
                Toggle("音量均衡", isOn: $store.volumeBalance).tint(.green)
                Toggle("提前缓存下一集", isOn: $store.preloadNextEnabled).tint(.green)
                    .onChange(of: store.preloadNextEnabled) { _, enabled in
                        if !enabled { player.cancelPreload(clearFiles: false) } // 只停预缓存任务，已缓存的当前集/下一集保留，听过的照常删
                    }
            }
            Section("下载与缓存") {
                NavigationLink {
                    StorageView(player: player, store: store)
                } label: {
                    Label("存储空间", systemImage: "internaldrive")
                }
                Toggle("下载只用 Wi-Fi", isOn: $store.downloadWiFiOnly).tint(.green)
            }
            Section("外观") {
                Picker("外观模式", selection: $store.appearanceMode) {
                    Text("跟随系统").tag(0)
                    Text("浅色").tag(1)
                    Text("深色").tag(2)
                }
                Picker("字体大小", selection: $store.fontSizeLevel) {
                    Text("小").tag(0)
                    Text("标准").tag(1)
                    Text("大").tag(2)
                }
                .pickerStyle(.segmented)
            }
            Section("数据") {
                Button(role: .destructive) { showClearSearchConfirm = true } label: {
                    HStack {
                        Text("清除搜索历史")
                        Spacer()
                        Text("\(store.searchHistory.count) 条").foregroundStyle(.secondary)
                    }
                }
                .disabled(store.searchHistory.isEmpty)
                Button { exportBackup() } label: {
                    Label("导出备份", systemImage: "square.and.arrow.up")
                }
                Button { pickBackup() } label: {
                    Label("导入备份", systemImage: "square.and.arrow.down")
                }
                Text("备份包含书架、历史、书源、设置、续播记录和听书统计，不含下载音频。导入会覆盖当前数据。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("设置")
        .alert("清除搜索历史？", isPresented: $showClearSearchConfirm) {
            Button("清除", role: .destructive) { store.searchHistory = [] }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除全部 \(store.searchHistory.count) 条搜索历史，推荐页搜索下拉同步消失。")
        }
        .alert("导入备份并覆盖？", isPresented: $showImportConfirm) {
            Button("覆盖恢复", role: .destructive) { applyPendingBackup() }
            Button("取消", role: .cancel) { pendingBackup = nil }
        } message: {
            Text("将用备份覆盖当前书架（\(pendingBackup?.shelf?.count ?? 0) 本）、历史、书源（\(pendingBackup?.sources?.count ?? 0) 个）、设置、续播记录和统计。当前播放会停止。")
        }
        .alert(backupMsg, isPresented: $showBackupMsg) { Button("好", role: .cancel) {} }
    }
}

/// 存储空间页（设置 → 下载与缓存 → 存储空间）：照 Antunes 样式适配听书，
/// 全部真实数据：iPhone 卷容量、听书占用、图片/音频/章节缓存、手动下载。
struct StorageView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var totalBytes = 0
    @State var freeBytes = 0
    @State var appBytes = 0
    @State var imageBytes = 0
    @State var audioBytes = 0
    @State var chapterBytes = 0
    @State var manualBytes = 0
    @State var showClearImage = false
    @State var showClearAudio = false
    @State var showClearChapter = false
    func fmtBytes(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
    var usedBytes: Int { max(totalBytes - freeBytes, 0) }
    var otherUsedBytes: Int { max(usedBytes - appBytes, 0) }
    func refresh() {
        // 目录递归统计放后台，不卡页面打开
        DispatchQueue.global(qos: .userInitiated).async {
            let attrs = try? FileManager.default.attributesOfFileSystem(forPath: documentsDir().path)
            let total = (attrs?[.systemSize] as? NSNumber)?.intValue ?? 0
            let free = (attrs?[.systemFreeSize] as? NSNumber)?.intValue ?? 0
            let app = appStorageBytes()
            let image = CoverImageLoader.shared.diskCacheBytes
            let audio = precacheBytes()
            let chapter = ChapterCache.cacheBytes
            let manual = manualDownloadBytes()
            DispatchQueue.main.async {
                totalBytes = total; freeBytes = free; appBytes = app
                imageBytes = image; audioBytes = audio
                chapterBytes = chapter; manualBytes = manual
            }
        }
    }
    @ViewBuilder
    func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 6)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))
    }
    func headerRow(_ icon: String, _ title: String, _ bytes: Int) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 22)).foregroundStyle(.red).frame(width: 28)
            Text(title)
            Spacer()
            Text(fmtBytes(bytes)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 14)
    }
    func clearRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Text(title).foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
        }
    }
    func footnote(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.top, -8)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // 顶部：iPhone 总容量
                card {
                    HStack(alignment: .firstTextBaseline) {
                        Text("iPhone").font(.headline)
                        Spacer()
                        Text(totalBytes > 0 ? "已用 \(fmtBytes(usedBytes))，共 \(fmtBytes(totalBytes))" : "读取中…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.top, 14).padding(.bottom, 12)
                    GeometryReader { geo in
                        let total = max(Double(totalBytes), 1)
                        let appW = appBytes > 0 ? max(geo.size.width * CGFloat(Double(appBytes) / total), 3) : 0
                        let otherW = max(geo.size.width * CGFloat(Double(otherUsedBytes) / total) - appW, 0)
                        HStack(spacing: 0) {
                            Color.red.frame(width: appW)
                            Color.secondary.opacity(0.55).frame(width: otherW)
                            Color.primary.opacity(0.12)
                        }
                    }
                    .frame(height: 14)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    HStack(spacing: 18) {
                        Label("听书", systemImage: "circle.fill").foregroundStyle(.secondary)
                            .labelStyle(LegendLabelStyle(color: .red))
                        Label("其他已用", systemImage: "circle.fill").foregroundStyle(.secondary)
                            .labelStyle(LegendLabelStyle(color: Color.secondary.opacity(0.55)))
                        Label("可用", systemImage: "circle.fill").foregroundStyle(.secondary)
                            .labelStyle(LegendLabelStyle(color: Color.primary.opacity(0.25)))
                    }
                    .font(.caption)
                    .padding(.top, 10).padding(.bottom, 14)
                }
                // 听书占用
                card {
                    HStack {
                        Text("听书占用")
                        Spacer()
                        Text(fmtBytes(appBytes)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 16)
                }
                // 图片缓存
                card {
                    headerRow("photo.on.rectangle.angled", "图片缓存", imageBytes)
                    Divider().padding(.leading, 42)
                    clearRow("清除图片缓存") { showClearImage = true }
                }
                footnote("封面图片缓存，清除后需要联网重新获取。")
                // 音频缓存
                card {
                    headerRow("music.note", "音频缓存", audioBytes)
                    Divider().padding(.leading, 42)
                    Toggle("音频缓存", isOn: $store.audioCacheEnabled).tint(.green)
                        .padding(.vertical, 10)
                        .onChange(of: store.audioCacheEnabled) { _, enabled in
                            if !enabled { player.clearAudioCache(); refresh() } // 关：清已有缓存，正在播保留
                        }
                    Divider()
                    Picker("上限", selection: $store.audioCacheLimitMB) {
                        Text("200 MB").tag(200)
                        Text("500 MB").tag(500)
                        Text("1 GB").tag(1024)
                        Text("2 GB").tag(2048)
                    }
                    .tint(.red)
                    .padding(.vertical, 6)
                    .onChange(of: store.audioCacheLimitMB) { _, _ in
                        player.enforceAudioCacheLimit() // 超上限立即删最旧
                        refresh()
                    }
                    Divider()
                    clearRow("清除音频缓存") { showClearAudio = true }
                }
                footnote("包括当前集缓存与提前缓存的下一集，不含手动下载。清除时会保留正在播放的音频。")
                // 章节缓存
                card {
                    headerRow("list.bullet.rectangle", "章节缓存", chapterBytes)
                    Divider().padding(.leading, 42)
                    clearRow("清除章节缓存") { showClearChapter = true }
                }
                footnote("选集列表缓存，清除后打开选集需要联网重新加载。")
                // 手动下载
                card {
                    headerRow("arrow.down.circle", "手动下载", manualBytes)
                }
                footnote("手动下载的集数在「我的 → 我的下载」里管理删除，不会被清除缓存删掉。")
                Spacer(minLength: 90)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("存储空间")
        .onAppear { refresh() }
        .alert("清除图片缓存？", isPresented: $showClearImage) {
            Button("清除", role: .destructive) { CoverImageLoader.shared.clearCache(); refresh() }
            Button("取消", role: .cancel) {}
        } message: { Text("将清除全部封面图片缓存，之后需要联网重新获取。") }
        .alert("清除音频缓存？", isPresented: $showClearAudio) {
            Button("清除", role: .destructive) { player.clearAudioCache(); refresh() }
            Button("取消", role: .cancel) {}
        } message: { Text("将清除当前集与下一集的音频缓存（正在播放的保留），不含手动下载。") }
        .alert("清除章节缓存？", isPresented: $showClearChapter) {
            Button("清除", role: .destructive) { ChapterCache.clear(); refresh() }
            Button("取消", role: .cancel) {}
        } message: { Text("将清除全部选集列表缓存，之后打开选集需要联网重新加载。") }
    }
}

/// 存储空间图例：小圆点 + 文字
struct LegendLabelStyle: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 7)).foregroundStyle(color)
            configuration.title
        }
    }
}

// MARK: - Mine

struct AboutView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 12) {
                    Text("听书 TingBook\n导入源、推荐、书架、选集、后台播放，封面同步系统播放器。")
                        .multilineTextAlignment(.center)
                    Text(AppVersion.text).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("关于")
    }
}

struct MineView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var downloadCount = 0
    func fmtDuration(_ s: Double) -> String {
        let m = Int(s) / 60
        if m < 60 { return "\(m) 分钟" }
        return "\(m / 60) 小时 \(m % 60) 分钟"
    }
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
                                store.sourceActive ? "\(store.enabledSources.count) 个已启用" : "未导入")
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
                            SettingsView(player: player, store: store)
                        } label: { row("gearshape.fill", "设置") }
                        Divider().padding(.leading, 60)
                        NavigationLink {
                            AboutView()
                        } label: { row("info.circle.fill", "关于", AppVersion.short) }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: TBStyle.cardRadius, style: .continuous))
                    Text(AppVersion.text)
                        .font(.caption).foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Spacer(minLength: 90)
                }
                .padding(.horizontal, 16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarHidden(true)
            .onAppear {
                let all = (try? FileManager.default.contentsOfDirectory(atPath: documentsDir().path)) ?? []
                downloadCount = all.filter { $0.hasSuffix(".m4a") }.count
            }
        }
    }
}

struct HistoryList: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var showClearConfirm = false
    var body: some View {
        List {
            ForEach(store.history) { h in
                NavigationLink(value: h.book) {
                    VStack(alignment: .leading) {
                        BookRow(b: h.book)
                        Text("听到：\(h.chapterTitle)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { offsets in
                // 只删历史记录，不影响书架/下载/续播，也不停止当前播放
                withAnimation { store.history.remove(atOffsets: offsets) }
            }
        }
        .navigationTitle("历史")
        .toolbar {
            if !store.history.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") { showClearConfirm = true }
                        .foregroundStyle(.primary)
                }
            }
        }
        .alert("清空播放历史？", isPresented: $showClearConfirm) {
            Button("清空", role: .destructive) {
                withAnimation { store.history = [] }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除全部 \(store.history.count) 条播放历史，不影响书架、下载和当前播放。")
        }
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
                    .frame(width: geo.size.width * CGFloat(fraction))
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
    @Environment(\.scenePhase) var scenePhase
    @StateObject var player = Player.shared
    @StateObject var store = Store.shared
    @State var showPlayer = false
    @State var selectedTab = 0
    @State var didLaunchResume = false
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
        .fullScreenCover(isPresented: $showPlayer) { PlayerView(player: player, store: store).tint(.primary) }
        .tint(.primary) // 全局黑白灰，不用系统蓝色
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: player.hasContent)
        .onAppear {
            player.store = store
            // 启动即预下载书架全部封面到磁盘缓存，打开书架封面立即显示
            CoverImageLoader.shared.prefetch(store.shelf.map { $0.cover }, maxPixel: 160)
            if store.sourceActive { player.restoreFromStore() } // 未导入不自动恢复
            // 设置-启动自动续播：仅启动时一次，有源且有续播记录才自动播放
            if !didLaunchResume {
                didLaunchResume = true
                if store.autoResumeOnLaunch, store.sourceActive, player.hasContent {
                    player.resumePlay()
                }
            }
        }
        .onChange(of: store.sourceActive) { _, active in
            if active {
                player.restoreFromStore()
            } else {
                // 清除/禁用全部书源立即失效：停播、关播放页、隐藏迷你条
                showPlayer = false
                player.stopAndClear()
            }
        }
        .onChange(of: store.sources) { _, _ in
            // 删除/禁用单个源时，若当前正在播放的书属于该源则保守停播
            if player.hasContent, let b = player.book, store.source(for: b) == nil {
                showPlayer = false
                player.stopAndClear()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                player.refreshSleepCountdown()
            }
        }
    }
}

// MARK: - Player page

struct PlayerView: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var dragValue: Double = 0
    @State var dragging = false
    @State var showChapters = false
    @State var sheetChapters: [Chapter] = []
    @State var dragOffset: CGFloat = 0
    @State var coverRGB = CoverRGB(r: 0.16, g: 0.16, b: 0.16)
    @State var appeared = false
    @State var sheetAppeared = false
    @State var outputName = "iPhone"
    @State var outputIsHeadphones = false
    @State var showCustomSleep = false
    @State var customSleepText = ""
    @State var alternateBooks: [Book] = []
    @State var showSwitchSourceDialog = false
    @State var searchingAlternates = false
    /// 当前音频输出设备名，路由变化时刷新；照 Apple Music 左下角：
    /// 本机扬声器显示手机图标 +「iPhone」，外接耳机/蓝牙显示耳机图标 + 设备名
    func refreshOutputName() {
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return }
        switch port.portType {
        case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            outputIsHeadphones = true
            if !port.portName.isEmpty {
                outputName = port.portName
            }
        default:
            // 本机输出（内置扬声器等）：固定显示 iPhone，不用系统给的「扬声器」字样
            outputIsHeadphones = false
            outputName = "iPhone"
        }
    }
    func fmt(_ t: Double) -> String {
        let s = Int(max(0, t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    var sleepCountdownText: String {
        let s = max(0, player.sleepRemainingSeconds)
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
    var sleepLabel: String {
        if player.sleepMinutes == 0 { return "定时" }
        if player.sleepMinutes == -1 { return "本章播完" }
        let remain = max(1, Int(ceil(Double(player.sleepRemainingSeconds) / 60.0)))
        return "\(remain)分钟"
    }
    /// 定时时长名称（二级菜单共用）
    func sleepName(_ minutes: Int) -> String {
        minutes == -1 ? "本章播完（超2小时按2小时）" : "\(minutes) 分钟"
    }
    /// 一级菜单顶部只读状态行
    var sleepStatusText: String {
        if player.sleepMinutes == 0 { return "定时未开启" }
        if player.sleepMinutes == -1 { return "定时：本章播完（\(sleepCountdownText)）" }
        return "定时：剩余 \(sleepCountdownText)"
    }
    /// 自定义定时输入校验：1-600 分钟
    var customSleepMinutes: Int? {
        guard let m = Int(customSleepText.trimmingCharacters(in: .whitespaces)),
              (1...600).contains(m) else { return nil }
        return m
    }
    /// 二级菜单时长项（当前选中打勾，选中立即生效）
    @ViewBuilder func sleepOptionButton(_ minutes: Int) -> some View {
        Button { player.setSleep(minutes) } label: {
            if player.sleepMinutes == minutes {
                Label(sleepName(minutes), systemImage: "checkmark")
            } else { Text(sleepName(minutes)) }
        }
    }
    /// 当前集是否已下载到本地（下载中/下载完成/切集时界面都会刷新重算）
    var currentDownloaded: Bool {
        guard let book = player.book, player.currentChapterId > 0 else { return false }
        return FileManager.default.fileExists(atPath: localFileURL(bookId: book.id, chapterId: player.currentChapterId).path)
    }
    var shownTime: Double { dragging ? dragValue * player.duration : player.current }
    /// 播放页右下角纯小图标（Apple Music 式，无文字）：
    /// 状态靠变亮/填充图标/小圆点表示，downloading 时换成转圈。触摸区 40×40，图标约 19pt。
    func bottomIcon(_ icon: String, active: Bool = false, downloading: Bool = false) -> some View {
        ZStack {
            if downloading {
                ProgressView().tint(.white).controlSize(.small)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .medium))
            }
            if active && !downloading {
                Circle().fill(.white).frame(width: 5, height: 5)
                    .offset(x: 13, y: -13)
            }
        }
        .foregroundStyle(.white.opacity(active ? 1 : 0.65))
        .frame(width: 40, height: 40)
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

            // 间距全部显式固定（Apple Music 均匀节奏），不用 VStack 统一 spacing 叠加。
            // 封面上下各放一个弹性 Spacer（等分额外高度）：专辑封面在顶部把手与
            // 章节名称之间的空白区域里垂直居中，上下空隙大致均分，看起来协调；
            // 章节名称仍靠近进度条，进度条及以下板块间距节奏不变。
            // 整体上移一点：底部留白 20pt（安全区上方留呼吸），封面上下弹性
            // 空隙自动各收约 8pt，封面仍大致居中、不贴顶。
            GeometryReader { geo in
            VStack(spacing: 0) {
                Capsule().fill(.white.opacity(0.45)).frame(width: 40, height: 5)
                    .padding(.top, 8)
                // 封面上方弹性空隙（与封面下方 Spacer 等分）
                Spacer(minLength: 12)
                if let book = player.book {
                    CoverImage(url: book.cover, maxPixel: 700)
                        .frame(width: min(292, geo.size.width - 56, max(200, geo.size.height * 0.34)),
                               height: min(292, geo.size.width - 56, max(200, geo.size.height * 0.34)))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .shadow(color: .black.opacity(0.5), radius: 28, y: 12)
                        .scaleEffect(player.playing ? 1.0 : 0.92)
                        .animation(.spring(response: 0.55, dampingFraction: 0.82), value: player.playing)
                    // 封面下方弹性空隙（与上方 Spacer 等分，封面居中；
                    // 最小 16pt 保证小屏幕封面与章节名称不重叠）
                    Spacer(minLength: 16)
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
                            // 倍速集成到更多菜单：二级菜单选倍速，当前打勾，选中立即生效（不回写设置默认倍速）
                            Menu {
                                ForEach([Float(0.75), Float(1.0), Float(1.25), Float(1.5), Float(2.0)], id: \.self) { r in
                                    Button { player.setRate(r) } label: {
                                        if player.rate == r {
                                            Label("\(r, specifier: "%.2g")×", systemImage: "checkmark")
                                        } else { Text("\(r, specifier: "%.2g")×") }
                                    }
                                }
                            } label: {
                                Label("播放倍速（\(String(format: "%.2g", player.rate))×）",
                                      systemImage: "speedometer")
                            }
                            // 下载集成到更多菜单：未下载可点，下载中/已下载禁用并显示状态
                            if player.downloading {
                                Button {} label: { Label("下载中…", systemImage: "arrow.down.circle") }
                                    .disabled(true)
                            } else if currentDownloaded {
                                Button {} label: { Label("已下载本集", systemImage: "checkmark.circle.fill") }
                                    .disabled(true)
                            } else {
                                Button { player.downloadCurrent() } label: {
                                    Label("下载本集", systemImage: "arrow.down.circle")
                                }
                            }
                            Divider()
                            ShareLink(item: book.id.hasPrefix("http") ? "\(book.title) \(book.id)" : book.title) {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                            Button { store.toggleShelf(book) } label: {
                                Label(store.isOnShelf(book) ? "移出书架" : "加入书架",
                                      systemImage: "books.vertical")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.title3.weight(.semibold)).foregroundStyle(.white)
                                .frame(width: 40, height: 40).contentShape(Rectangle())
                        }
                    }
                }
                // 标题与进度条之间只留固定小间距，章节名称仍靠近进度条
                Color.clear.frame(height: 14)
                // Apple Music 同款进度条：粗胶囊轨道、无滑块；拖动只更新显示，松手才跳转，点按可跳转
                VStack(spacing: 6) {
                    GeometryReader { geo in
                        let frac = min(max(dragging ? dragValue : player.progress, 0), 1)
                        let trackH: CGFloat = dragging ? 10 : 7.5
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.30)).frame(height: trackH)
                            Capsule().fill(.white)
                                .frame(width: max(trackH, geo.size.width * CGFloat(frac)), height: trackH)
                        }
                        .frame(height: 32)
                        .contentShape(Rectangle())
                        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: dragging)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { v in
                                    dragging = true
                                    dragValue = min(max(Double(v.location.x / max(geo.size.width, 1)), 0), 1)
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
                .padding(.top, 14)
                // 按钮行：只留上一集/暂停/下一集居中均匀分布（Apple Music 间距）；与进度条/音量条视觉空隙均匀
                HStack(spacing: 44) {
                    Button { player.prev() } label: {
                        Image(systemName: "backward.fill").font(.system(size: 30)).foregroundStyle(.white)
                            .frame(width: 58, height: 56)
                    }
                    Button { player.toggle() } label: {
                        Image(systemName: player.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 54)).foregroundStyle(.white)
                            .frame(width: 84, height: 72)
                    }
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.system(size: 30)).foregroundStyle(.white)
                            .frame(width: 58, height: 56)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 34)
                // Apple Music 同款音量条：小喇叭 + 粗胶囊轨道 + 大喇叭
                // 两侧图标与轨道统一 32pt 行高、固定宽度框内垂直居中。
                // 真机截图：MPVolumeView 内部 UISlider 在 32pt frame 内不垂直
                // 居中，轨道中心比喇叭中心高约 6pt，故轨道整体 offset 下移 6pt
                // 与喇叭中心同一水平线；offset 同步移动触控区（仍在行内中部，
                // 不挡下方左右角按钮），拖动区域高度不变仍易点。
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "speaker.fill")
                        .font(.system(size: 13))
                        .frame(width: 18, height: 32, alignment: .center)
                    VolumeView().frame(height: 32)
                        .offset(y: 6)
                    Image(systemName: "speaker.wave.3.fill")
                        .font(.system(size: 16))
                        .frame(width: 22, height: 32, alignment: .center)
                }
                .frame(height: 32)
                .foregroundStyle(.white.opacity(0.55))
                // 音量条下移：与按钮行拉开，贴近下方底部功能键行
                .padding(.top, 30)
                // 底部一行（Apple Music 式）：左下音频输出选择，右下定时/选集紧凑图标（倍速/下载在 … 更多菜单）
                HStack(alignment: .center, spacing: 8) {
                    // 左下（Apple Music 同款）：本机输出手机图标 +「iPhone」，外接耳机/蓝牙
                    // 耳机图标 + 设备名并变纯白；同一行灰白小字，图标与文字视觉居中对齐，无圆形底。
                    // 透明 AVRoutePickerView 覆盖整行承接点按，弹出系统输出选择
                    HStack(alignment: .center, spacing: 6) {
                        Image(systemName: outputIsHeadphones ? "headphones" : "iphone")
                            .font(.system(size: 19))
                            .frame(width: 22, height: 40, alignment: .center)
                        Text(outputName)
                            .font(.system(size: 14, weight: .medium))
                            .lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: 120, alignment: .leading)
                    }
                    .foregroundStyle(outputIsHeadphones ? .white : .white.opacity(0.7))
                    .frame(height: 40)
                    .contentShape(Rectangle())
                    .accessibilityHidden(true)
                    .overlay {
                        RoutePickerView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityLabel("音频输出，当前 \(outputName)，点按切换")
                    }
                    Spacer(minLength: 8)
                    // 右下：只留定时、选集两个纯小图标靠右对齐（倍速/下载已集成到标题旁 … 更多菜单）
                    HStack(alignment: .center, spacing: 0) {
                        // 定时二级菜单：点按弹出（状态、10/15/30分钟、自定义、本章播完、关闭定时）
                        Menu {
                            Button {} label: { Text(sleepStatusText) }
                                .disabled(true)
                            Menu {
                                sleepOptionButton(10)
                                sleepOptionButton(15)
                                sleepOptionButton(30)
                                sleepOptionButton(-1)
                                Button {
                                    // 当前是自定义时长时预填，方便改；菜单收起后再弹输入框，避免弹窗被菜单吞掉
                                    customSleepText = (player.sleepMinutes > 0 && ![10, 15, 30].contains(player.sleepMinutes))
                                        ? "\(player.sleepMinutes)" : ""
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                        showCustomSleep = true
                                    }
                                } label: {
                                    if player.sleepMinutes > 0 && ![10, 15, 30].contains(player.sleepMinutes) {
                                        Label("自定义（\(player.sleepMinutes) 分钟）…", systemImage: "checkmark")
                                    } else {
                                        Label("自定义…", systemImage: "pencil")
                                    }
                                }
                            } label: {
                                Label("定时关闭", systemImage: "moon.zzz")
                            }
                            if player.sleepMinutes != 0 {
                                Button(role: .destructive) { player.setSleep(0) } label: {
                                    Label("关闭定时", systemImage: "xmark.circle")
                                }
                            }
                        } label: {
                            bottomIcon(player.sleepMinutes != 0 ? "moon.zzz.fill" : "moon.zzz",
                                       active: player.sleepMinutes != 0)
                                .overlay(alignment: .bottom) {
                                    if player.sleepMinutes != 0 && player.sleepRemainingSeconds > 0 {
                                        Text(sleepCountdownText)
                                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                                            .foregroundStyle(.white.opacity(0.9))
                                            .offset(y: 10)
                                    }
                                }
                        }
                        .accessibilityLabel("睡眠定时，\(sleepLabel)")
                        Button { withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { showChapters = true } } label: {
                            bottomIcon("list.bullet")
                        }
                        .buttonStyle(PressScaleButtonStyle())
                        .accessibilityLabel("选集")
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                // 音量条紧贴底部功能键，只留 6pt 小间距
                .padding(.top, 6)
                // 下载/定时提示浮在底部行上方显示，不占布局高度
                .overlay(alignment: .top) {
                    if !player.downloadMsg.isEmpty {
                        Text(player.downloadMsg)
                            .font(.caption).foregroundStyle(.white.opacity(0.6))
                            .offset(y: -18)
                            .transition(.opacity)
                    } else if !player.sleepHint.isEmpty {
                        Text(player.sleepHint)
                            .font(.caption).foregroundStyle(.white.opacity(0.6))
                            .offset(y: -18)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.25), value: player.downloadMsg)
            }
            .padding(.horizontal, 28)
            // 整体上移一点：底部留白 4 → 20pt，不再太靠下
            .padding(.bottom, 20)
            .opacity(appeared ? 1 : 0)
            .scaleEffect(appeared ? 1 : 0.96)
            .offset(y: dragOffset + (appeared ? 0 : 30))
            }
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
                  let rgb = await Task.detached(priority: .userInitiated, operation: { extractDominantColor(from: img) }).value else { return }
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
                ScrollViewReader { proxy in
                ScrollView {
                    if let book = player.book {
                        ChapterPickerView(book: book,
                                          chapters: sheetChapters.isEmpty ? player.chapters : sheetChapters,
                                          player: player, store: store, scrollProxy: proxy,
                                          autoScrollToCurrent: true) { i in
                            if player.chapters.isEmpty { player.chapters = sheetChapters }
                            player.playChapter(at: i)
                            showChapters = false
                        }.padding()
                        .opacity(sheetAppeared ? 1 : 0)
                        .offset(y: sheetAppeared ? 0 : 20)
                    }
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
                    guard let book = player.book else { return }
                    // 播放页选集同样走章节缓存：无已加载章节时先立即显示缓存定位当前集，
                    // 再后台静默刷新新章；刷新失败保留缓存/现有章节。
                    var savedAt: Date? = nil
                    if let cached = ChapterCache.cached(book) {
                        savedAt = cached.savedAt
                        if player.chapters.isEmpty { sheetChapters = cached.chapters }
                    }
                    if let savedAt, Date().timeIntervalSince(savedAt) < 60 { return }
                    let fresh = await fetchChapters(book)
                    guard !fresh.isEmpty, player.book?.id == book.id else { return }
                    sheetChapters = fresh
                    if player.chapters.isEmpty {
                        player.chapters = fresh
                        player.index = fresh.firstIndex(where: { $0.id == player.currentChapterId }) ?? player.index
                    } else if fresh.count != player.chapters.count {
                        // 静默更新集数（新章），当前集位置按集号保持不变
                        let currentId = player.currentChapterId
                        player.chapters = fresh
                        player.index = fresh.firstIndex(where: { $0.id == currentId }) ?? player.index
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .alert("自定义定时", isPresented: $showCustomSleep) {
            TextField("分钟数（1-600）", text: $customSleepText)
                .keyboardType(.numberPad)
            Button("取消", role: .cancel) {}
            Button("开启") {
                if let minutes = customSleepMinutes { player.setSleep(minutes) }
            }
            .disabled(customSleepMinutes == nil)
        } message: {
            Text("输入 1-600 分钟，到时自动暂停播放。")
        }
        .alert("播放失败", isPresented: Binding(
            get: { !player.playError.isEmpty },
            set: { if !$0 { player.playError = "" } }
        )) {
            Button("重试") {
                player.playError = ""
                Task { await player.load() }
            }
            Button("换源播放") {
                player.playError = ""
                Task { await findAlternateSources() }
            }
            Button("取消", role: .cancel) { player.playError = "" }
        } message: {
            Text(player.playError)
        }
        .confirmationDialog("选择其他书源", isPresented: $showSwitchSourceDialog, titleVisibility: .visible) {
            ForEach(alternateBooks) { alt in
                Button(alt.sourceName ?? "其他书源") {
                    player.switchBookSource(to: alt)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(alternateBooks.isEmpty ? "未找到其他可用书源" : "选择要切换的书源")
        }
    }
    @MainActor
    func findAlternateSources() async {
        guard let currentBook = player.book, !searchingAlternates else { return }
        searchingAlternates = true
        var found: [Book] = []
        await store.searchAllEnabledSources(keyword: currentBook.title) { _, batch in
            for b in batch where store.isSameBook(b, currentBook) && b.sourceId != currentBook.sourceId {
                if !found.contains(where: { $0.sourceId == b.sourceId }) {
                    found.append(b)
                }
            }
        }
        searchingAlternates = false
        alternateBooks = found
        showSwitchSourceDialog = true
    }
}
