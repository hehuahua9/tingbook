
import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

@main struct TingBookApp: App { var body: some Scene { WindowGroup { RootView() } } }

struct Book: Identifiable, Hashable, Codable { let id: String; let title: String; let cover: String; let author: String }
struct Chapter: Identifiable, Hashable { let id: Int; let title: String }
struct HistoryItem: Identifiable, Codable { var id: String { book.id }; let book: Book; let chapterId: Int; let chapterTitle: String; let date: Date }

final class Store: ObservableObject {
    @Published var shelf: [Book] = [] { didSet { save(shelf, "shelf") } }
    @Published var favs: [Book] = [] { didSet { save(favs, "favs") } }
    @Published var history: [HistoryItem] = [] { didSet { save(history, "history") } }
    @Published var sourceName: String = UserDefaults.standard.string(forKey: "sourceName") ?? "未导入源" { didSet { UserDefaults.standard.set(sourceName, forKey: "sourceName") } }
    init() { shelf = load("shelf"); favs = load("favs"); history = load("history") }
    func save<T: Encodable>(_ v: T, _ k: String) { if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: k) } }
    func load<T: Decodable>(_ k: String) -> [T] { guard let d = UserDefaults.standard.data(forKey: k), let v = try? JSONDecoder().decode([T].self, from: d) else { return [] }; return v }
    func toggleShelf(_ b: Book) { if let i = shelf.firstIndex(of: b) { shelf.remove(at: i) } else { shelf.insert(b, at: 0) } }
    func toggleFav(_ b: Book) { if let i = favs.firstIndex(of: b) { favs.remove(at: i) } else { favs.insert(b, at: 0) } }
    func record(_ b: Book, _ ch: Chapter) { history.removeAll { $0.book.id == b.id }; history.insert(HistoryItem(book: b, chapterId: ch.id, chapterTitle: ch.title, date: Date()), at: 0) }
    func lastChapter(_ b: Book) -> HistoryItem? { history.first { $0.book.id == b.id } }
}

final class Player: ObservableObject {
    @Published var title = ""; @Published var playing = false; @Published var progress: Double = 0; @Published var duration: Double = 0; @Published var current: Double = 0; var timer: Timer?
    var av: AVPlayer?; var book: Book?; var chapters: [Chapter] = []; var index = 0; weak var store: Store?
    func play(book: Book, chapters: [Chapter], index: Int) { self.book = book; self.chapters = chapters; self.index = index; Task { await load() } }
    func load() async {
        guard let book, chapters.indices.contains(index) else { return }
        let ch = chapters[index]; title = ch.title
        await MainActor.run { store?.record(book, ch) }
        var req = URLRequest(url: URL(string: "https://tingyoufm.com/listening-api/play")!)
        req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://tingyoufm.com/", forHTTPHeaderField: "Referer")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["album_id": book.id, "chapter_idx": ch.id, "type": ""])
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlStr = obj["play_url"] as? String, let url = URL(string: urlStr) else { return }
        await MainActor.run {
            try? AVAudioSession.sharedInstance().setCategory(.playback); try? AVAudioSession.sharedInstance().setActive(true)
            av = AVPlayer(url: url); av?.play(); playing = true; updateNowPlaying()
            timer?.invalidate(); timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self, let av = self.av else { return }
                self.current = av.currentTime().seconds
                let d = av.currentItem?.duration.seconds ?? 0
                if d.isFinite && d > 0 { self.duration = d; self.progress = self.current / d }
            }
            NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: av?.currentItem, queue: .main) { [weak self] _ in self?.next() }
        }
    }
    func toggle() { playing ? av?.pause() : av?.play(); playing.toggle(); updateNowPlaying() }
    func next() { if index + 1 < chapters.count { index += 1; Task { await load() } } }
    func prev() { if index > 0 { index -= 1; Task { await load() } } }
    func updateNowPlaying() {
        guard let book else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: title, MPMediaItemPropertyArtist: book.title, MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0]
        if let t = av?.currentItem?.duration.seconds, t.isFinite { info[MPMediaItemPropertyPlaybackDuration] = t }
        if let t = av?.currentTime().seconds { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = t }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let url = URL(string: book.cover) {
            URLSession.shared.dataTask(with: url) { data, _, _ in
                guard let data, let img = UIImage(data: data) else { return }
                DispatchQueue.main.async { var i = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]; i[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }; MPNowPlayingInfoCenter.default().nowPlayingInfo = i }
            }.resume()
        }
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.av?.play(); self?.playing = true; return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.av?.pause(); self?.playing = false; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.prev(); return .success }
    }
}

func importSource(_ url: URL, store: Store) -> String {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    guard let data = try? Data(contentsOf: url) else { return "导入失败：读不到文件" }
    if let obj = try? JSONSerialization.jsonObject(with: data) {
        if let arr = obj as? [[String: Any]], let n = arr.first?["bookSourceName"] as? String { store.sourceName = n; return "已导入：\(n)" }
        if let d = obj as? [String: Any], let n = d["bookSourceName"] as? String { store.sourceName = n; return "已导入：\(n)" }
    }
    let text = String(data: data, encoding: .utf8) ?? ""
    if text.contains("tingyoufm") || text.contains("听友") { store.sourceName = "[听]听友FM"; return "已导入：[听]听友FM" }
    store.sourceName = url.deletingPathExtension().lastPathComponent
    return "已导入：\(store.sourceName)"
}

struct BookRow: View { let b: Book; var body: some View {
    HStack(spacing: 12) {
        AsyncImage(url: URL(string: b.cover)) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.3) }
            .frame(width: 48, height: 64).clipShape(RoundedRectangle(cornerRadius: 6))
        VStack(alignment: .leading, spacing: 4) { Text(b.title).lineLimit(2); if !b.author.isEmpty { Text(b.author).font(.caption).foregroundStyle(.secondary) } }
    } } }

struct ContentView: View {
    @ObservedObject var player: Player; @ObservedObject var store: Store
    @State var showPlayer = false; @State var keyword = ""; @State var books: [Book] = []
    @State var importing = false; @State var msg = ""
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack { Text(store.sourceName).font(.caption).foregroundStyle(.secondary); Spacer(); Button("导入源") { importing = true } }
                HStack { TextField("搜书名", text: $keyword).textFieldStyle(.roundedBorder).onSubmit { Task { await search() } }
                    Button("搜索") { Task { await search() } } }
                if !msg.isEmpty { Text(msg).font(.caption).foregroundStyle(.secondary) }
                List(books) { b in NavigationLink(value: b) { BookRow(b: b) } }
                    .listStyle(.plain)
                if !player.title.isEmpty {
                    Divider(); Text(player.title).font(.subheadline).lineLimit(1)
                    HStack(spacing: 40) {
                        Button { player.prev() } label: { Image(systemName: "backward.fill") }
                        Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.largeTitle) }
                        Button { player.next() } label: { Image(systemName: "forward.fill") }
                        Button("播放页") { showPlayer = true }
                    }
                }
            }.padding().navigationTitle("听书")
            .navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
            .sheet(isPresented: $showPlayer) { PlayerView(player: player, store: store) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .text, .data]) { r in
                if case .success(let url) = r { msg = importSource(url, store: store) } else { msg = "导入取消" }
            }
        }
    }
    func search() async {
        var req = URLRequest(url: URL(string: "https://tingyoufm.com/listening-api/search")!)
        req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://tingyoufm.com/", forHTTPHeaderField: "Referer")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["keyword": keyword, "page": 1])
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else { msg = "搜索失败，检查网络"; return }
        books = results.map { Book(id: "\($0["id"] ?? "")", title: $0["title"] as? String ?? "", cover: $0["cover_url"] as? String ?? "", author: ($0["teller"] as? String) ?? ($0["author"] as? String ?? "")) }
        msg = books.isEmpty ? "没搜到" : ""
    }
}

struct ChapterView: View {
    let book: Book; @ObservedObject var player: Player; @ObservedObject var store: Store
    @State var chapters: [Chapter] = []; @State var rangeStart = 0; @State var reversed = false; @State var showPlayer = false; @State var jump = ""
    var ranges: [(Int, Int)] { stride(from: 0, to: max(chapters.count, 1), by: 100).map { ($0, min($0 + 100, chapters.count)) } }
    var shown: [Chapter] { let s = Array(chapters.dropFirst(rangeStart).prefix(100)); return reversed ? s.reversed() : s }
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
                            Button(store.shelf.contains(book) ? "已在书架" : "加入书架") { store.toggleShelf(book) }.buttonStyle(.bordered)
                            Button { store.toggleFav(book) } label: { Image(systemName: store.favs.contains(book) ? "star.fill" : "star") }.buttonStyle(.bordered)
                        }
                    }
                }
                if let last = store.lastChapter(book), let idx = chapters.firstIndex(where: { $0.id == last.chapterId }) {
                    Button { play(idx) } label: { Label("继续听：\(last.chapterTitle)", systemImage: "play.circle.fill").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                }
                HStack {
                    TextField("跳到第几集", text: $jump).keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                    Button("跳转") { if let n = Int(jump), n >= 1, n <= chapters.count { rangeStart = (n - 1) / 100 * 100 } }
                    Button(reversed ? "正序" : "倒序") { reversed.toggle() }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ranges, id: \.0) { r in
                            Button("\(r.0 + 1)-\(r.1)") { rangeStart = r.0 }
                                .buttonStyle(.bordered).tint(rangeStart == r.0 ? .accentColor : .gray)
                        }
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 10) {
                    ForEach(shown) { ch in
                        Button { if let i = chapters.firstIndex(of: ch) { play(i) } } label: {
                            Text("\(ch.id)").frame(maxWidth: .infinity).padding(.vertical, 12)
                                .background(player.book?.id == book.id && player.title == ch.title ? Color.accentColor.opacity(0.25) : Color.gray.opacity(0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain)
                    }
                }
                if chapters.isEmpty { ProgressView("加载选集…").frame(maxWidth: .infinity) }
            }.padding()
        }.navigationTitle("选集").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPlayer) { PlayerView(player: player, store: store) }
        .task { await load() }
    }
    func play(_ i: Int) { player.play(book: book, chapters: chapters, index: i); showPlayer = true }
    func load() async {
        var req = URLRequest(url: URL(string: "https://tingyoufm.com/listening-api/chapters/\(book.id)")!)
        req.setValue("https://tingyoufm.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["chapters"] as? [[String: Any]] else { return }
        chapters = list.map { Chapter(id: $0["index"] as? Int ?? 0, title: $0["title"] as? String ?? "") }
        if let last = store.lastChapter(book), let i = chapters.firstIndex(where: { $0.id == last.chapterId }) { rangeStart = i / 100 * 100 }
    }
}

struct RootView: View {
    @StateObject var player = Player(); @StateObject var store = Store()
    var body: some View {
        TabView {
            ContentView(player: player, store: store).tabItem { Label("播放", systemImage: "play.circle.fill") }
            MineView(player: player, store: store).tabItem { Label("我的", systemImage: "person.circle.fill") }
        }.onAppear { player.store = store }
    }
}

struct MineView: View {
    @ObservedObject var player: Player; @ObservedObject var store: Store
    @State var importing = false; @State var msg = ""
    var body: some View {
        NavigationStack { List {
            Section("我的") {
                NavigationLink { BookList(title: "书架", books: store.shelf, player: player, store: store) } label: { Label("书架（\(store.shelf.count)）", systemImage: "books.vertical") }
                NavigationLink { BookList(title: "收藏", books: store.favs, player: player, store: store) } label: { Label("收藏（\(store.favs.count)）", systemImage: "star") }
                NavigationLink { HistoryList(player: player, store: store) } label: { Label("历史（\(store.history.count)）", systemImage: "clock") }
            }
            Section("设置") {
                Button { importing = true } label: { Label("书源管理：\(store.sourceName)", systemImage: "doc.text") }
                NavigationLink { Text("听书 TingBook\n导入源、搜索、选集、后台播放，封面同步系统播放器。").padding().navigationTitle("关于") } label: { Label("关于", systemImage: "info.circle") }
            }
            if !msg.isEmpty { Text(msg).font(.caption).foregroundStyle(.secondary) }
        }.navigationTitle("我的")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .text, .data]) { r in if case .success(let url) = r { msg = importSource(url, store: store) } }
        }
    }
}
struct BookList: View { let title: String; let books: [Book]; @ObservedObject var player: Player; @ObservedObject var store: Store
    var body: some View { List(books) { b in NavigationLink(value: b) { BookRow(b: b) } }
        .navigationTitle(title).navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
        .overlay { if books.isEmpty { Text("空空的，去搜索添加吧").foregroundStyle(.secondary) } } } }
struct HistoryList: View { @ObservedObject var player: Player; @ObservedObject var store: Store
    var body: some View { List(store.history) { h in NavigationLink(value: h.book) {
        VStack(alignment: .leading) { BookRow(b: h.book); Text("听到：\(h.chapterTitle)").font(.caption).foregroundStyle(.secondary) } } }
        .navigationTitle("历史").navigationDestination(for: Book.self) { b in ChapterView(book: b, player: player, store: store) }
        .overlay { if store.history.isEmpty { Text("还没有听过").foregroundStyle(.secondary) } } } }

struct PlayerView: View {
    @ObservedObject var player: Player; @ObservedObject var store: Store
    func fmt(_ t: Double) -> String { let s = Int(t); return String(format: "%d:%02d", s/60, s%60) }
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red:0.23,green:0.16,blue:0.24), Color(red:0.10,green:0.07,blue:0.11)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 24) {
                Capsule().fill(.white.opacity(0.4)).frame(width: 40, height: 5).padding(.top, 8)
                if let book = player.book {
                    AsyncImage(url: URL(string: book.cover)) { $0.resizable().scaledToFill() } placeholder: { Color.gray }
                        .frame(width: 300, height: 300).clipShape(RoundedRectangle(cornerRadius: 16)).shadow(radius: 20)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(player.title).font(.title3.bold()).foregroundStyle(.white).lineLimit(1)
                            Text(book.title).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                        }
                        Spacer()
                        Button { store.toggleFav(book) } label: { Image(systemName: store.favs.contains(book) ? "star.fill" : "star").foregroundStyle(.white) }
                    }
                }
                VStack(spacing: 6) {
                    Slider(value: Binding(get: { player.progress }, set: { v in if player.duration > 0 { player.av?.seek(to: CMTime(seconds: v * player.duration, preferredTimescale: 600)) } }), in: 0...1).tint(.white)
                    HStack { Text(fmt(player.current)); Spacer(); Text(fmt(player.duration)) }.font(.caption).foregroundStyle(.white.opacity(0.6))
                }
                HStack(spacing: 56) {
                    Button { player.prev() } label: { Image(systemName: "backward.fill").font(.title).foregroundStyle(.white).frame(width:64,height:64) }
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.system(size: 40)).foregroundStyle(.white).frame(width:84,height:84) }
                    Button { player.next() } label: { Image(systemName: "forward.fill").font(.title).foregroundStyle(.white).frame(width:64,height:64) }
                }
                Spacer()
            }.padding(.horizontal, 28)
        }
    }
}
