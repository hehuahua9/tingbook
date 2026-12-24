import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

@main struct TingBookApp: App { var body: some Scene { WindowGroup { RootView() } } }

struct Book: Identifiable, Hashable { let id: String; let title: String; let cover: String; let author: String }
struct Chapter: Identifiable, Hashable { let id: Int; let title: String }

final class Player: ObservableObject {
    @Published var title = ""; @Published var playing = false; @Published var progress: Double = 0; @Published var duration: Double = 0; @Published var current: Double = 0; var timer: Timer?
    var av: AVPlayer?; var book: Book?; var chapters: [Chapter] = []; var index = 0
    func play(book: Book, chapters: [Chapter], index: Int) {
        self.book = book; self.chapters = chapters; self.index = index
        Task { await load() }
    }
    func load() async {
        guard let book, chapters.indices.contains(index) else { return }
        let ch = chapters[index]; title = ch.title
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
        var info: [String: Any] = [MPMediaItemPropertyTitle: title, MPMediaItemPropertyArtist: book.title,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0]
        if let t = av?.currentItem?.duration.seconds, t.isFinite { info[MPMediaItemPropertyPlaybackDuration] = t }
        if let t = av?.currentTime().seconds { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = t }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let url = URL(string: book.cover) {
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
        c.playCommand.addTarget { [weak self] _ in self?.av?.play(); self?.playing = true; return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.av?.pause(); self?.playing = false; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.prev(); return .success }
    }
}

struct ContentView: View {
    @ObservedObject var player: Player
    @State var showPlayer = false
    @State var keyword = ""; @State var books: [Book] = []; @State var chapters: [Chapter] = []
    @State var selected: Book?; @State var sourceName = "未导入源"; @State var importing = false
    var body: some View {
        NavigationStack {
            VStack {
                HStack { Text(sourceName).font(.caption).foregroundStyle(.secondary); Spacer()
                    Button("导入源") { importing = true } }
                HStack { TextField("搜书名", text: $keyword).textFieldStyle(.roundedBorder)
                    Button("搜索") { Task { await search() } } }
                if let selected {
                    HStack { AsyncImage(url: URL(string: selected.cover)) { $0.resizable() } placeholder: { Color.gray }
                        .frame(width: 60, height: 80).cornerRadius(6)
                        VStack(alignment: .leading) { Text(selected.title).bold(); Text(selected.author).font(.caption) }; Spacer() }
                    List(chapters) { ch in Button(ch.title) { player.play(book: selected, chapters: chapters, index: chapters.firstIndex(of: ch) ?? 0); showPlayer = true } }
                } else {
                    List(books) { b in Button { selected = b; Task { await loadChapters(b) } } label: {
                        HStack { AsyncImage(url: URL(string: b.cover)) { $0.resizable() } placeholder: { Color.gray }
                            .frame(width: 45, height: 60).cornerRadius(4)
                            VStack(alignment: .leading) { Text(b.title); Text(b.author).font(.caption).foregroundStyle(.secondary) } } } }
                }
                if !player.title.isEmpty {
                    Divider()
                    Text(player.title).font(.subheadline).lineLimit(1)
                    HStack(spacing: 40) {
                        Button { player.prev() } label: { Image(systemName: "backward.fill") }
                        Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.largeTitle) }
                        Button { player.next() } label: { Image(systemName: "forward.fill") }
                    }
                }
            }.padding().navigationTitle("听书")
            .toolbar { if selected != nil { Button("返回") { selected = nil } } }
            .sheet(isPresented: $showPlayer) { PlayerView(player: player) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { r in
                if case .success(let url) = r, url.startAccessingSecurityScopedResource(),
                   let data = try? Data(contentsOf: url),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                   let name = arr.first?["bookSourceName"] as? String { sourceName = name; url.stopAccessingSecurityScopedResource() }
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
              let results = obj["results"] as? [[String: Any]] else { return }
        books = results.map { Book(id: "\($0["id"] ?? "")", title: $0["title"] as? String ?? "",
            cover: $0["cover_url"] as? String ?? "", author: ($0["teller"] as? String) ?? ($0["author"] as? String ?? "")) }
    }
    func loadChapters(_ b: Book) async {
        var req = URLRequest(url: URL(string: "https://tingyoufm.com/listening-api/chapters/\(b.id)")!)
        req.setValue("https://tingyoufm.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["chapters"] as? [[String: Any]] else { return }
        chapters = list.map { Chapter(id: $0["index"] as? Int ?? 0, title: $0["title"] as? String ?? "") }
    }
}

struct RootView: View {
    @ObservedObject var player: Player
    @State var showPlayer = false
    var body: some View {
        TabView {
            ContentView(player: player).tabItem { Label("播放", systemImage: "play.circle.fill") }
            MineView().tabItem { Label("我的", systemImage: "person.circle.fill") }
        }
    }
}
struct MineView: View {
    var body: some View {
        NavigationStack { List {
            Section("我的") { Label("书架", systemImage: "books.vertical"); Label("收藏", systemImage: "star"); Label("历史", systemImage: "clock") }
            Section("设置") { Label("书源管理", systemImage: "doc.text"); Label("关于", systemImage: "info.circle") }
        }.navigationTitle("我的") }
    }
}
struct PlayerView: View {
    @ObservedObject var player: Player
    func fmt(_ t: Double) -> String { let s = Int(t); return String(format: "%d:%02d", s/60, s%60) }
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red:0.23,green:0.16,blue:0.24), Color(red:0.10,green:0.07,blue:0.11)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 24) {
                Capsule().fill(.white.opacity(0.4)).frame(width: 40, height: 5).padding(.top, 8)
                if let book = player.book {
                    AsyncImage(url: URL(string: book.cover)) { $0.resizable().scaledToFill() } placeholder: { Color.gray }
                        .frame(width: 300, height: 300).clipShape(RoundedRectangle(cornerRadius: 16))
                        .shadow(radius: 20)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(player.title).font(.title3.bold()).foregroundStyle(.white).lineLimit(1)
                            Text(book.title).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "star").foregroundStyle(.white)
                        Image(systemName: "ellipsis").foregroundStyle(.white).padding(.leading, 16)
                    }
                }
                VStack(spacing: 6) {
                    Slider(value: Binding(get: { player.progress }, set: { v in
                        if player.duration > 0 { player.av?.seek(to: CMTime(seconds: v * player.duration, preferredTimescale: 600)) }
                    }), in: 0...1).tint(.white)
                    HStack { Text(fmt(player.current)); Spacer(); Text(fmt(player.duration)) }
                        .font(.caption).foregroundStyle(.white.opacity(0.6))
                }
                HStack(spacing: 56) {
                    Button { player.prev() } label: { Image(systemName: "backward.fill").font(.title).foregroundStyle(.white).frame(width:64,height:64) }.buttonStyle(.glass)
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.system(size: 40)).foregroundStyle(.white).frame(width:84,height:84) }.buttonStyle(.glassProminent)
                    Button { player.next() } label: { Image(systemName: "forward.fill").font(.title).foregroundStyle(.white).frame(width:64,height:64) }.buttonStyle(.glass)
                }
                HStack { Image(systemName: "speaker.fill"); Slider(value: .constant(0.5)).tint(.white); Image(systemName: "speaker.wave.3.fill") }
                    .foregroundStyle(.white.opacity(0.7))
                Spacer()
            }.padding(.horizontal, 28)
        }
    }
}
