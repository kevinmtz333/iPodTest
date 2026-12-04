import AVFoundation
import UIKit

struct Track: Identifiable, Hashable {
    let id: String      // ruta relativa a la carpeta Music
    let url: URL
    let title: String
    let artist: String
    let album: String
    var duration: Double = 0
}

struct DurationEntry: Codable, Equatable { let size: Int; let seconds: Double }

struct Playlist: Identifiable, Codable {
    var id = UUID()
    var name: String
    var trackIDs: [String] = []
}

func azBefore(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }

func durationText(_ s: Double) -> String {
    let t = Int(s.rounded())
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
}

@MainActor
final class Library: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var playlists: [Playlist] = [] { didSet { save() } }
    @Published var message: String?
    @Published private(set) var covers: [String: String] = [:]   // clave -> archivo de foto

    private let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var music: URL { docs.appendingPathComponent("Music", isDirectory: true) }
    private var store: URL { docs.appendingPathComponent("playlists.json") }
    private let types: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "aif", "aiff"]
    /// Texto de búsqueda ya normalizado (sin acentos ni mayúsculas), calculado una sola vez al escanear.
    private var folded: [String: (title: String, all: String)] = [:]
    /// Duración de cada canción, guardada con el tamaño del archivo: solo se lee de nuevo si el archivo cambió.
    private var durations: [String: DurationEntry] = [:]
    private var durationStore: URL { docs.appendingPathComponent("durations.json") }

    init() {
        try? FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: store),
           let saved = try? JSONDecoder().decode([Playlist].self, from: data) {
            playlists = saved
        }
        try? FileManager.default.createDirectory(at: coverFolder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: coverStore),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            covers = saved
        }
    }

    private var coverFolder: URL { docs.appendingPathComponent("Covers", isDirectory: true) }
    private var coverStore: URL { docs.appendingPathComponent("covers.json") }

    func cover(_ key: String) -> URL? { covers[key].map { coverFolder.appendingPathComponent($0) } }

    func setCover(_ key: String, from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
            message = "Couldn't open that photo"; return
        }
        let side = max(image.size.width, image.size.height)
        let scale = min(1, 800 / max(1, side))
        let small = image.preparingThumbnail(of: CGSize(width: image.size.width * scale, height: image.size.height * scale)) ?? image
        let name = UUID().uuidString + ".jpg"
        guard let jpg = small.jpegData(compressionQuality: 0.9),
              (try? jpg.write(to: coverFolder.appendingPathComponent(name))) != nil else {
            message = "Couldn't save the photo"; return
        }
        removeCover(key)
        covers[key] = name
        saveCovers()
    }

    func removeCover(_ key: String) {
        if let old = cover(key) { try? FileManager.default.removeItem(at: old) }
        covers[key] = nil
        saveCovers()
    }

    private func saveCovers() {
        if let data = try? JSONEncoder().encode(covers) { try? data.write(to: coverStore, options: .atomic) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(playlists) { try? data.write(to: store, options: .atomic) }
    }

    private func files(in folder: URL, _ extensions: Set<String>) -> [URL] {
        let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return all.filter { extensions.contains($0.pathExtension.lowercased()) }
    }

    func scan() async {
        var found: [Track] = []
        var fresh: [String: DurationEntry] = [:]
        if durations.isEmpty, let data = try? Data(contentsOf: durationStore),
           let saved = try? JSONDecoder().decode([String: DurationEntry].self, from: data) {
            durations = saved
        }
        let root = music.resolvingSymlinksInPath().path + "/"
        for url in files(in: music, types) {
            var title = url.deletingPathExtension().lastPathComponent
            var artist = "Unknown Artist"
            var album = "Unknown Album"
            if let meta = try? await AVURLAsset(url: url).load(.commonMetadata) {
                for item in meta {
                    guard let key = item.commonKey,
                          let value = try? await item.load(.stringValue), !value.isEmpty else { continue }
                    if key == .commonKeyTitle { title = value }
                    if key == .commonKeyArtist { artist = value }
                    if key == .commonKeyAlbumName { album = value }
                }
            }
            let id = url.resolvingSymlinksInPath().path.replacingOccurrences(of: root, with: "")
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            var seconds = 0.0
            if let hit = durations[id], hit.size == size {
                seconds = hit.seconds
            } else if let d = try? await AVURLAsset(url: url).load(.duration) {
                let s = CMTimeGetSeconds(d)
                if s.isFinite, s > 0 { seconds = s }
            }
            if seconds > 0 { fresh[id] = DurationEntry(size: size, seconds: seconds) }
            found.append(Track(id: id, url: url, title: title, artist: artist, album: album, duration: seconds))
        }
        if fresh != durations {
            durations = fresh
            if let data = try? JSONEncoder().encode(fresh) { try? data.write(to: durationStore, options: .atomic) }
        }
        folded = Dictionary(found.map { ($0.id, (title: fold($0.title), all: fold($0.title + " " + $0.artist + " " + $0.album))) },
                            uniquingKeysWith: { a, _ in a })
        tracks = found.sorted { azBefore($0.title, $1.title) }
    }

    func importItems(_ urls: [URL], into playlist: UUID? = nil) async {
        var songs = 0, lyrics = 0, failed = 0
        var ids: [String] = []   // todas las canciones elegidas, ya estuvieran o no en la biblioteca
        let wanted = types.union(["lrc"])
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            for file in isDir.boolValue ? files(in: url, wanted) : [url] {
                let ext = file.pathExtension.lowercased()
                guard wanted.contains(ext) else { continue }
                let target = music.appendingPathComponent(file.lastPathComponent)
                let exists = FileManager.default.fileExists(atPath: target.path)
                do {
                    if ext == "lrc" {
                        let data = try Data(contentsOf: file)
                        try data.write(to: target, options: .atomic)
                        lyrics += 1
                    } else {
                        if !exists {
                            try FileManager.default.copyItem(at: file, to: target)
                            songs += 1
                        }
                        ids.append(file.lastPathComponent)
                    }
                } catch { failed += 1 }
            }
        }
        await scan()
        var added = 0
        if let pid = playlist, let i = playlists.firstIndex(where: { $0.id == pid }) {
            let known = Set(tracks.map(\.id))
            var list = playlists[i].trackIDs
            var have = Set(list)
            for id in ids where known.contains(id) && !have.contains(id) {
                list.append(id); have.insert(id); added += 1
            }
            playlists[i].trackIDs = list
        }
        message = "New songs: \(songs). Lyrics: \(lyrics)" + (playlist != nil ? ". Added to playlist: \(added)" : "")
            + (failed > 0 ? ". Failed: \(failed)" : "")
    }

    private func fold(_ s: String) -> String { s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current) }

    /// Canciones cuyo título, artista o álbum contienen todas las palabras escritas. Primero las que coinciden en el título.
    func search(_ query: String) -> [Track] {
        let q = fold(query).trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let words = q.split(separator: " ").map(String.init)
        let matches = tracks.filter { t in
            guard let k = folded[t.id] else { return false }
            return words.allSatisfy { k.all.contains($0) }
        }
        return matches.filter { folded[$0.id]?.title.contains(q) == true } + matches.filter { folded[$0.id]?.title.contains(q) != true }
    }

    var sortedPlaylists: [Playlist] { playlists.sorted { azBefore($0.name, $1.name) } }
    var artists: [String] { Set(tracks.map(\.artist)).sorted(by: azBefore) }
    var albums: [String] { Set(tracks.map(\.album)).sorted(by: azBefore) }

    func tracks(in id: UUID) -> [Track] {
        guard let list = playlists.first(where: { $0.id == id }) else { return [] }
        let ids = Set(list.trackIDs)
        return tracks.filter { ids.contains($0.id) }   // tracks ya está en A-Z
    }

    func toggle(_ track: Track, in id: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        if let j = playlists[i].trackIDs.firstIndex(of: track.id) { playlists[i].trackIDs.remove(at: j) }
        else { playlists[i].trackIDs.append(track.id) }
    }
}
