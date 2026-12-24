import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

@main struct TingBookApp: App { var body: some Scene { WindowGroup { ContentView() } } }

struct Book: Identifiable, Hashable { let id: String; let title: String; let cover: String; let author: String }
struct Chapter: Identifiable, Hashable { let id: Int; let title: String }

final class Player: ObservableObject {
    @Published var title = ""; @Published var playing = false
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
    @StateObject var player = Player()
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
                    List(chapters) { ch in Button(ch.title) { player.play(book: selected, chapters: chapters, index: chapters.firstIndex(of: ch) ?? 0) } }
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
