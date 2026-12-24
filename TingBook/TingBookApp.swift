import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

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
struct Chapter: Identifiable, Hashable { let id: Int; let title: String; var duration: Double = 0 }
struct HistoryItem: Identifiable, Codable {
    var id: String { book.id }
    let book: Book
    let chapterId: Int
    let chapterTitle: String
    let date: Date
}

// MARK: - API helpers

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
    let req = apiRequest("/listening-api/chapters/\(bookId)")
    guard let (data, _) = try? await URLSession.shared.data(for: req),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = obj["chapters"] as? [[String: Any]] else { return [] }
    return list.map { Chapter(id: $0["index"] as? Int ?? 0, title: $0["title"] as? String ?? "", duration: ($0["duration"] as? NSNumber)?.doubleValue ?? 0) }
}
func fetchPlayURL(bookId: String, chapterId: Int) async -> String? {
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
    documentsDir().appendingPathComponent("\(bookId)-\(chapterId).m4a")
}

// MARK: - Store

final class Store: ObservableObject {
    @Published var shelf: [Book] = [] { didSet { save(shelf, "shelf") } }
    @Published var favs: [Book] = [] { didSet { save(favs, "favs") } }
    @Published var history: [HistoryItem] = [] { didSet { save(history, "history") } }
    @Published var sourceName: String = UserDefaults.standard.string(forKey: "sourceName") ?? "未导入源" {
        didSet { UserDefaults.standard.set(sourceName, forKey: "sourceName") }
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
        shelf = load("shelf")
        favs = load("favs")
        history = load("history")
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
    func toggleFav(_ b: Book) {
        if let i = favs.firstIndex(where: { $0.id == b.id }) { favs.remove(at: i) } else { favs.insert(b, at: 0) }
    }
    func record(_ b: Book, _ ch: Chapter) {
        history.removeAll { $0.book.id == b.id }
        history.insert(HistoryItem(book: b, chapterId: ch.id, chapterTitle: ch.title, date: Date()), at: 0)
        listened.insert("\(b.id)-\(ch.id)")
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
    weak var store: Store?

    var hasContent: Bool { book != nil && !title.isEmpty }

    func restoreFromStore() {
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
        self.book = book; self.chapters = chapters; self.index = index
        Task { await load() }
    }
    func resumePlay() {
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
        } else if let s = await fetchPlayURL(bookId: book.id, chapterId: ch.id) {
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
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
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
            self.current = av.currentTime().seconds
            let d = av.currentItem?.duration.seconds ?? 0
            if d.isFinite && d > 0 { self.duration = d; self.progress = self.current / d }
            if self.playing {
                self.store?.addListeningTime(0.5)
                self.tickCount += 1
                if self.tickCount % 10 == 0 { self.saveResume(); self.updateNowPlaying() }
            }
        }
    }
    func handleEnded() {
        if sleepMinutes == -1 {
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
        if av == nil { resumePlay(); return }
        if playing { av?.pause() } else { av?.play(); av?.rate = rate }
        playing.toggle()
        saveResume()
        updateNowPlaying()
    }
    func next() { if index + 1 < chapters.count { index += 1; Task { await load() } } }
    func prev() { if index > 0 { index -= 1; Task { await load() } } }
    func skip(_ seconds: Double) {
        guard let av else { return }
        let target = max(0, av.currentTime().seconds + seconds)
        av.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        current = target
    }
    func seek(toFraction f: Double) {
        guard duration > 0 else { return }
        let target = f * duration
        av?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        current = target
        progress = f
        saveResume()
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
                self.av?.pause()
                self.playing = false
                self.sleepMinutes = 0
                self.saveResume()
                self.updateNowPlaying()
            }
        }
    }
    func downloadCurrent() {
        guard let book, currentChapterId > 0, !downloading else { return }
        let bookId = book.id
        let chapterId = currentChapterId
        let dest = localFileURL(bookId: bookId, chapterId: chapterId)
        if FileManager.default.fileExists(atPath: dest.path) { downloadMsg = "本集已下载"; return }
        downloading = true
        downloadMsg = "下载中…"
        Task {
            var ok = false
            if let s = await fetchPlayURL(bookId: bookId, chapterId: chapterId), let url = URL(string: s),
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
    func updateNowPlaying() {
        guard let book else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: title,
                                   MPMediaItemPropertyArtist: book.title,
                                   MPNowPlayingInfoPropertyPlaybackRate: playing ? Double(rate) : 0.0]
        let itemDur = av?.currentItem?.duration.seconds ?? 0
        let chDur = chapters.indices.contains(index) ? chapters[index].duration : 0
        let dur = (itemDur.isFinite && itemDur > 0) ? itemDur : chDur
        if dur > 0 { info[MPMediaItemPropertyPlaybackDuration] = dur; if duration == 0 { duration = dur } }
        if let t = av?.currentTime().seconds, t.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = t }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let url = URL(string: book.cover), !book.cover.isEmpty {
            URLSession.shared.dataTask(with: url) { data, _, _ in
                guard let data, let img = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    var i = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                    i[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = i
                }
            }.resume()
        }
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.isEnabled = true
        c.pauseCommand.isEnabled = true
        c.nextTrackCommand.isEnabled = true
        c.previousTrackCommand.isEnabled = true
        c.playCommand.removeTarget(nil)
        c.pauseCommand.removeTarget(nil)
        c.nextTrackCommand.removeTarget(nil)
        c.previousTrackCommand.removeTarget(nil)
        c.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            if self.av == nil { self.resumePlay() } else { self.av?.play(); self.av?.rate = self.rate; self.playing = true }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in self?.av?.pause(); self?.playing = false; self?.saveResume(); return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.prev(); return .success }
    }
}

// MARK: - Source import

func importSource(_ url: URL, store: Store) -> String {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    guard let data = try? Data(contentsOf: url) else { return "导入失败：读不到文件" }
    if let obj = try? JSONSerialization.jsonObject(with: data) {
        if let arr = obj as? [[String: Any]], let n = arr.first?["bookSourceName"] as? String {
            store.sourceName = n; return "已导入：\(n)"
        }
        if let d = obj as? [String: Any], let n = d["bookSourceName"] as? String {
            store.sourceName = n; return "已导入：\(n)"
        }
    }
    let text = String(data: data, encoding: .utf8) ?? ""
    if text.contains("tingyoufm") || text.contains("听友") {
        store.sourceName = "[听]听友FM"; return "已导入：[听]听友FM"
    }
    store.sourceName = url.deletingPathExtension().lastPathComponent
    return "已导入：\(store.sourceName)"
}

// MARK: - Shared views

struct BookRow: View {
    let b: Book
    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: b.cover)) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.3) }
                .frame(width: 48, height: 64).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(b.title).lineLimit(2)
                if !b.author.isEmpty { Text(b.author).font(.caption).foregroundStyle(.secondary) }
                if b.count > 0 { Text("共 \(b.count) 集").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

struct VolumeView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: .zero)
        v.showsRouteButton = false
        v.tintColor = .white
        return v
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

// MARK: - Recommend

struct RecommendView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var keyword = ""
    @State var books: [Book] = []
    @State var msg = ""
    @State var selectedCategory = "有声小说"
    @State var loading = false
    let categories: [(String, String)] = [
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
                HStack {
                    TextField("搜书名", text: $keyword)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await search() } }
                    Button("搜索") { Task { await search() } }
                }
                if !store.searchHistory.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
                            ForEach(store.searchHistory, id: \.self) { kw in
                                Button(kw) { keyword = kw; Task { await search() } }
                                    .font(.caption).buttonStyle(.bordered)
                            }
                        }
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories, id: \.0) { cat in
                            Button(cat.0) {
                                selectedCategory = cat.0
                                Task { await loadCategory(cat.1) }
                            }
                            .buttonStyle(.bordered)
                            .tint(selectedCategory == cat.0 ? .accentColor : .gray)
                        }
                    }
                }
                if !msg.isEmpty { Text(msg).font(.caption).foregroundStyle(.secondary) }
                if loading { ProgressView() }
                List(books) { b in NavigationLink(value: b) { BookRow(b: b) } }
                    .listStyle(.plain)
            }
            .padding()
            .navigationTitle("推荐")
            .navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
            .task { if books.isEmpty { await loadCategory(categories[0].1) } }
        }
    }
    func loadCategory(_ path: String) async {
        loading = true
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
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        store.addSearch(kw)
        loading = true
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

struct ChapterView: View {
    let book: Book
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var chapters: [Chapter] = []
    @State var rangeStart = 0
    @State var reversed = false
    @State var showPlayer = false
    @State var jump = ""
    var ranges: [(Int, Int)] {
        stride(from: 0, to: max(chapters.count, 1), by: 100).map { ($0, min($0 + 100, chapters.count)) }
    }
    var shown: [Chapter] {
        let s = Array(chapters.dropFirst(rangeStart).prefix(100))
        return reversed ? Array(s.reversed()) : s
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    AsyncImage(url: URL(string: book.cover)) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.3) }
                        .frame(width: 84, height: 112).clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(book.title).font(.headline).lineLimit(3)
                        if !book.author.isEmpty { Text(book.author).font(.caption).foregroundStyle(.secondary) }
                        Text("共 \(chapters.count) 集").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button(store.shelf.contains(where: { $0.id == book.id }) ? "已在书架" : "加入书架") {
                                store.toggleShelf(book)
                            }.buttonStyle(.bordered)
                            Button { store.toggleFav(book) } label: {
                                Image(systemName: store.favs.contains(where: { $0.id == book.id }) ? "star.fill" : "star")
                            }.buttonStyle(.bordered)
                            ShareLink(item: "\(book.title) https://tingyoufm.com") {
                                Image(systemName: "square.and.arrow.up")
                            }.buttonStyle(.bordered)
                        }
                    }
                }
                if let last = store.lastChapter(book),
                   let idx = chapters.firstIndex(where: { $0.id == last.chapterId }) {
                    Button { play(idx) } label: {
                        Label("继续听：\(last.chapterTitle)", systemImage: "play.circle.fill")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                }
                HStack {
                    TextField("跳到第几集", text: $jump)
                        .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                    Button("跳转") {
                        if let n = Int(jump), n >= 1, n <= chapters.count {
                            rangeStart = (n - 1) / 100 * 100
                        }
                    }
                    Button(reversed ? "正序" : "倒序") { reversed.toggle() }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ranges, id: \.0) { r in
                            Button("\(r.0 + 1)-\(r.1)") { rangeStart = r.0 }
                                .buttonStyle(.bordered)
                                .tint(rangeStart == r.0 ? .accentColor : .gray)
                        }
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 10) {
                    ForEach(shown) { ch in
                        let isCurrent = player.book?.id == book.id && player.currentChapterId == ch.id
                        let isListened = store.listened.contains("\(book.id)-\(ch.id)")
                        Button {
                            if let i = chapters.firstIndex(of: ch) { play(i) }
                        } label: {
                            Text("\(ch.id)")
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                                .foregroundStyle(isListened && !isCurrent ? Color.secondary : Color.primary)
                                .background(isCurrent ? Color.accentColor.opacity(0.3) : Color.gray.opacity(isListened ? 0.06 : 0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain)
                    }
                }
                if chapters.isEmpty { ProgressView("加载选集…").frame(maxWidth: .infinity) }
            }.padding()
        }
        .navigationTitle("选集")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPlayer) { PlayerView(player: player, store: store) }
        .task { await load() }
    }
    func play(_ i: Int) {
        player.play(book: book, chapters: chapters, index: i)
        showPlayer = true
    }
    func load() async {
        chapters = await fetchChapters(book.id)
        store.updateKnown(bookId: book.id, count: chapters.count)
        if let last = store.lastChapter(book),
           let i = chapters.firstIndex(where: { $0.id == last.chapterId }) {
            rangeStart = i / 100 * 100
        }
    }
}

// MARK: - Shelf

struct ShelfView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    var body: some View {
        NavigationStack {
            List {
                ForEach(store.shelf) { b in
                    NavigationLink(value: b) {
                        HStack(spacing: 8) {
                            BookRow(b: b)
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                if let known = store.knownCount[b.id], known > 0, b.count > known {
                                    Circle().fill(Color.red).frame(width: 9, height: 9)
                                }
                                if let last = store.lastChapter(b) {
                                    Text("听到第 \(last.chapterId) 集")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if b.count > 0 {
                                    Text("共 \(b.count) 集").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .onDelete { offsets in store.shelf.remove(atOffsets: offsets) }
            }
            .navigationTitle("书架")
            .navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
            .overlay {
                if store.shelf.isEmpty { Text("书架空空的，去推荐页添加吧").foregroundStyle(.secondary) }
            }
        }
    }
}

// MARK: - Mine

struct MineView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var importing = false
    @State var msg = ""
    func fmtDuration(_ s: Double) -> String {
        let m = Int(s) / 60
        if m < 60 { return "\(m) 分钟" }
        return "\(m / 60) 小时 \(m % 60) 分钟"
    }
    var body: some View {
        NavigationStack {
            List {
                Section("我的") {
                    NavigationLink {
                        BookList(title: "收藏", books: store.favs, player: player, store: store)
                    } label: { Label("收藏（\(store.favs.count)）", systemImage: "star") }
                    NavigationLink {
                        HistoryList(player: player, store: store)
                    } label: { Label("历史（\(store.history.count)）", systemImage: "clock") }
                    NavigationLink {
                        DownloadsView()
                    } label: { Label("下载", systemImage: "arrow.down.circle") }
                }
                Section("听书统计") {
                    Label("今日 \(fmtDuration(store.todaySeconds))", systemImage: "calendar")
                    Label("总时长 \(fmtDuration(store.totalSeconds))", systemImage: "chart.bar")
                }
                Section("设置") {
                    Button { importing = true } label: {
                        Label("书源管理：\(store.sourceName)", systemImage: "doc.text")
                    }
                    Stepper("片头跳过 \(store.skipIntro) 秒", value: $store.skipIntro, in: 0...120, step: 5)
                    Toggle("音量均衡", isOn: $store.volumeBalance)
                    NavigationLink {
                        Text("听书 TingBook\n导入源、推荐、书架、选集、后台播放，封面同步系统播放器。")
                            .padding().navigationTitle("关于")
                    } label: { Label("关于", systemImage: "info.circle") }
                }
                if !msg.isEmpty { Text(msg).font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle("我的")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .text, .data]) { r in
                if case .success(let url) = r { msg = importSource(url, store: store) }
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
    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: player.book?.cover ?? "")) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.3) }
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
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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
    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                RecommendView(player: player, store: store)
                    .tabItem { Label("推荐", systemImage: "sparkles") }
                ShelfView(player: player, store: store)
                    .tabItem { Label("书架", systemImage: "books.vertical") }
                MineView(player: player, store: store)
                    .tabItem { Label("我的", systemImage: "person.circle.fill") }
            }
            if player.hasContent {
                MiniPlayerBar(player: player) { showPlayer = true }
                    .padding(.bottom, 96)
            }
        }
        .sheet(isPresented: $showPlayer) { PlayerView(player: player, store: store) }
        .onAppear {
            player.store = store
            player.restoreFromStore()
        }
    }
}

// MARK: - Player page

struct PlayerView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: Store
    @State var dragValue: Double = 0
    @State var dragging = false
    func fmt(_ t: Double) -> String {
        let s = Int(max(0, t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    var sleepLabel: String {
        if player.sleepMinutes == 0 { return "定时" }
        if player.sleepMinutes == -1 { return "本集结束" }
        return "\(player.sleepMinutes)分钟"
    }
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.23, green: 0.16, blue: 0.24),
                                    Color(red: 0.10, green: 0.07, blue: 0.11)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 20) {
                Capsule().fill(.white.opacity(0.4)).frame(width: 40, height: 5).padding(.top, 8)
                if let book = player.book {
                    AsyncImage(url: URL(string: book.cover)) { $0.resizable().scaledToFill() } placeholder: { Color.gray }
                        .frame(width: 300, height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .shadow(radius: 20)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(player.title).font(.title3.bold()).foregroundStyle(.white).lineLimit(1)
                            Text(book.title).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                        }
                        Spacer()
                        Button { store.toggleFav(book) } label: {
                            Image(systemName: store.favs.contains(where: { $0.id == book.id }) ? "star.fill" : "star")
                                .foregroundStyle(.white)
                        }
                        ShareLink(item: "\(book.title) https://tingyoufm.com") {
                            Image(systemName: "square.and.arrow.up").foregroundStyle(.white)
                        }
                        .padding(.leading, 14)
                    }
                }
                VStack(spacing: 6) {
                    Slider(value: $dragValue, in: 0...1) { editing in
                        dragging = editing
                        if !editing { player.seek(toFraction: dragValue) }
                    }.tint(.white)
                    HStack {
                        Text(fmt(dragging ? dragValue * player.duration : player.current))
                        Spacer()
                        Text(fmt(player.duration))
                    }
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                }
                HStack(spacing: 28) {
                    Button { player.prev() } label: {
                        Image(systemName: "backward.fill").font(.title2).foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                    }
                    Button { player.skip(-15) } label: {
                        Image(systemName: "gobackward.15").font(.title2).foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                    }
                    Button { player.toggle() } label: {
                        Image(systemName: player.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 40)).foregroundStyle(.white)
                            .frame(width: 76, height: 76)
                    }
                    Button { player.skip(15) } label: {
                        Image(systemName: "goforward.15").font(.title2).foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                    }
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.title2).foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                    }
                }
                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill")
                    VolumeView().frame(height: 30)
                    Image(systemName: "speaker.wave.3.fill")
                }.foregroundStyle(.white.opacity(0.7))
                HStack(spacing: 12) {
                    Menu {
                        ForEach([Float(0.75), Float(1.0), Float(1.25), Float(1.5), Float(2.0)], id: \.self) { r in
                            Button {
                                player.setRate(r)
                            } label: {
                                if player.rate == r {
                                    Label("\(r, specifier: "%.2g")x", systemImage: "checkmark")
                                } else {
                                    Text("\(r, specifier: "%.2g")x")
                                }
                            }
                        }
                    } label: {
                        Label("\(player.rate, specifier: "%.2g")x", systemImage: "speedometer")
                    }.buttonStyle(.bordered).tint(.white)
                    Menu {
                        Button("关闭") { player.setSleep(0) }
                        Button("15 分钟") { player.setSleep(15) }
                        Button("30 分钟") { player.setSleep(30) }
                        Button("60 分钟") { player.setSleep(60) }
                        Button("本集结束") { player.setSleep(-1) }
                    } label: {
                        Label(sleepLabel, systemImage: "moon.zzz")
                    }.buttonStyle(.bordered).tint(.white)
                    Button {
                        player.downloadCurrent()
                    } label: {
                        Label(player.downloading ? "下载中" : "下载本集", systemImage: "arrow.down.circle")
                    }.buttonStyle(.bordered).tint(.white)
                }
                if !player.downloadMsg.isEmpty {
                    Text(player.downloadMsg).font(.caption).foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
            }.padding(.horizontal, 28)
        }
        .onAppear { dragValue = player.progress }
        .onChange(of: player.progress) { _, newValue in
            if !dragging { dragValue = newValue }
        }
    }
}
