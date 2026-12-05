import SwiftUI
import AVFoundation
import MediaPlayer
import ImageIO
import UniformTypeIdentifiers

enum Artwork {
    static let cache = NSCache<NSString, UIImage>()

    static func load(custom: URL?, track: Track?) async -> UIImage? {
        guard let key = custom?.path ?? track?.url.path else { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        var image: UIImage?
        if let custom {
            image = UIImage(contentsOfFile: custom.path)
        } else if let track, let meta = try? await AVURLAsset(url: track.url).load(.commonMetadata),
                  let item = AVMetadataItem.metadataItems(from: meta, filteredByIdentifier: .commonIdentifierArtwork).first,
                  let data = try? await item.load(.dataValue) {
            image = UIImage(data: data)
        }
        if let full = image {
            let scale = min(1, 600 / max(1, max(full.size.width, full.size.height)))
            let small = full.preparingThumbnail(of: CGSize(width: full.size.width * scale, height: full.size.height * scale)) ?? full
            cache.setObject(small, forKey: key as NSString)
            return small
        }
        return nil
    }

    static func lockScreen(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}

struct ArtRef {
    var custom: URL?
    var track: Track?
}

struct Art: View {
    let ref: ArtRef
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.25)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: "music.note").foregroundStyle(.gray) }
            }
            .clipped()
            .task(id: ref.custom?.path ?? ref.track?.url.path ?? "") {
                image = await Artwork.load(custom: ref.custom, track: ref.track)
            }
    }
}

struct LyricLine {
    let time: Double
    let text: String
}

enum Lyrics {
    static func load(for track: Track) -> [LyricLine] {
        let folder = track.url.deletingLastPathComponent()
        let wanted = (track.url.deletingPathExtension().lastPathComponent + ".lrc").lowercased()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard let name = names.first(where: { $0.lowercased() == wanted }),
              let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return [] }
        let utf16 = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        let text = (utf16 ? String(data: data, encoding: .utf16) : String(data: data, encoding: .utf8))
            ?? String(data: data, encoding: .windowsCP1252) ?? ""
        return parse(text)
    }

    static func parse(_ text: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        var offset = 0.0
        for raw in text.components(separatedBy: .newlines) {
            var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
            var times: [Double] = []
            while rest.hasPrefix("["), let end = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<end]
                let parts = tag.split(separator: ":")
                if parts.count == 2, parts[0] == "offset" {
                    offset = (Double(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0) / 1000
                } else if parts.count == 2, let m = Double(parts[0]),
                          let s = Double(parts[1].replacingOccurrences(of: ",", with: ".")) {
                    times.append(m * 60 + s)
                }
                rest = rest[rest.index(after: end)...]
            }
            let words = String(rest).replacingOccurrences(of: "<[0-9:.]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            for t in times { lines.append(LyricLine(time: t, text: words.isEmpty ? "♪" : words)) }
        }
        return lines.map { LyricLine(time: max(0, $0.time - offset), text: $0.text) }.sorted { $0.time < $1.time }
    }
}

/// Control del volumen del iPhone a través del deslizador oculto de MPVolumeView.
@MainActor
final class SystemVolume {
    let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
    private var value: Double?
    private var lastChange = Date.distantPast

    func change(by delta: Double) -> Double {
        let slider = view.subviews.compactMap { $0 as? UISlider }.first
        if Date().timeIntervalSince(lastChange) > 1 { value = Double(AVAudioSession.sharedInstance().outputVolume) }
        lastChange = Date()
        let new = min(1, max(0, (value ?? 0.5) + delta))
        value = new
        slider?.setValue(Float(new), animated: false)
        slider?.sendActions(for: .valueChanged)
        return new
    }
}

struct VolumeHost: UIViewRepresentable {
    let system: SystemVolume
    func makeUIView(context: Context) -> MPVolumeView { system.view }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

struct WidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Texto de una línea: si no cabe, se desplaza (pausa, avanza, pausa, regresa) como en un iPod.
struct Marquee: View {
    let text: String
    let font: Font
    let width: CGFloat
    @State private var textWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    var body: some View {
        Text(text).font(font).lineLimit(1).fixedSize()
            .background(GeometryReader { g in Color.clear.preference(key: WidthKey.self, value: g.size.width) })
            .onPreferenceChange(WidthKey.self) { textWidth = $0 }
            .offset(x: offset)
            .frame(width: width, alignment: .leading)
            .clipped()
            .task(id: "\(text)|\(Int(textWidth))|\(Int(width))") { await loop() }
    }

    @MainActor private func loop() async {
        offset = 0
        let overflow = textWidth - width
        guard overflow > 1, width > 0 else { return }
        let travel = Double(overflow) + 4
        let duration = travel / 30   // 30 pt/s
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }
            withAnimation(.linear(duration: duration)) { offset = -CGFloat(travel) }
            try? await Task.sleep(nanoseconds: UInt64((duration + 1.0) * 1_000_000_000))
            if Task.isCancelled { return }
            withAnimation(.easeInOut(duration: 0.4)) { offset = 0 }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }
}

/// Carátula inclinada tipo Cover Flow, con su reflejo.
struct TiltedCover: View {
    let track: Track?
    let side: CGFloat
    private let tilt: Double = 12   // si se ve inclinada hacia el lado contrario, cambiar a -12

    var body: some View {
        VStack(spacing: 2) {
            Art(ref: ArtRef(track: track))
                .frame(width: side, height: side)
            Art(ref: ArtRef(track: track))
                .frame(width: side, height: side)
                .scaleEffect(x: 1, y: -1)
                .frame(height: side * 0.4, alignment: .top)
                .clipped()
                .mask(LinearGradient(colors: [.white.opacity(0.4), .clear], startPoint: .top, endPoint: .bottom))
        }
        .frame(width: side)
        .allowsHitTesting(false)
        .rotation3DEffect(.degrees(tilt), axis: (x: 0, y: 1, z: 0), anchor: .leading, perspective: 0.5)
    }
}

/// Barra delgada y minimalista. Con `onChange`/`onEnd` se puede arrastrar; sin ellos es solo indicador.
struct MinimalBar: View {
    let value: Double
    let total: Double
    let fill: Color
    let track: Color
    var knob = true
    var onChange: ((Double) -> Void)? = nil
    var onEnd: ((Double) -> Void)? = nil

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let p = CGFloat(min(1, max(0, value / max(0.001, total))))
            ZStack(alignment: .leading) {
                Capsule().fill(track).frame(height: 3)
                Capsule().fill(fill).frame(width: w * p, height: 3)
                if knob {
                    Circle().fill(fill).frame(width: 10, height: 10)
                        .offset(x: min(max(0, w * p - 5), w - 10))
                }
            }
            .frame(width: w, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in onChange?(Double(min(1, max(0, g.location.x / w))) * total) }
                .onEnded { g in onEnd?(Double(min(1, max(0, g.location.x / w))) * total) })
            .allowsHitTesting(onEnd != nil)
        }
        .frame(height: 24)
    }
}

struct NowPlayingView: View {
    @EnvironmentObject var player: Player
    let showLyrics: Bool
    let accent: Color
    let ink: Color          // negro o blanco según el fondo de la pantalla
    let showVolume: Bool
    @State private var lines: [LyricLine] = []
    @State private var drag: Double?

    private var active: Int { lines.lastIndex(where: { $0.time <= player.time + 0.15 }) ?? 0 }

    var body: some View {
        GeometryReader { geo in
            let side = max(40, min(geo.size.width * 0.50, (geo.size.height - 58) / 1.42))
            ZStack {
                if showLyrics {
                    VStack(spacing: 6) { lyrics; controls }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .transition(.opacity)
                } else {
                    VStack(spacing: 6) { cover(side: side, width: geo.size.width); controls }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.35), value: showLyrics)
        }
        .padding(.horizontal, 20).padding(.vertical, 6)
        .task(id: player.current?.id) {
            lines = player.current.map { Lyrics.load(for: $0) } ?? []
        }
    }

    private var controls: some View {
        VStack(spacing: 2) {
            if showVolume {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill").font(.caption)
                    MinimalBar(value: player.shownVolume, total: 1, fill: ink, track: ink.opacity(0.2), knob: false)
                    Image(systemName: "speaker.wave.3.fill").font(.caption)
                }
            } else {
                HStack(spacing: 8) {
                    Text(clock(drag ?? player.time)).font(.caption).monospacedDigit()
                        .frame(width: 40, alignment: .leading)
                    MinimalBar(value: drag ?? player.time, total: max(1, player.duration), fill: ink, track: ink.opacity(0.2),
                               onChange: { drag = $0 },
                               onEnd: { player.seek($0); drag = nil })
                    Text("-" + clock(max(0, player.duration - (drag ?? player.time)))).font(.caption).monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                }
            }
            Button(action: player.cycleRepeat) {
                Image(systemName: player.mode == .one ? "repeat.1" : "repeat")
                    .font(.system(size: 13))
                    .foregroundStyle(ink.opacity(player.mode == .off ? 0.35 : 1))
                    .frame(width: 60, height: 22)
            }
        }
    }

    private func cover(side: CGFloat, width: CGFloat) -> some View {
        let column = max(40, width - side - 16)
        return HStack(alignment: .top, spacing: 16) {
            TiltedCover(track: player.current, side: side)
            VStack(alignment: .leading, spacing: 4) {
                Marquee(text: player.current?.title ?? "Not Playing", font: .system(size: 17, weight: .bold), width: column)
                Marquee(text: player.current?.artist ?? "", font: .system(size: 15), width: column).opacity(0.65)
                Text(player.current?.album ?? "").font(.system(size: 15)).lineLimit(1).opacity(0.5)
                    .frame(width: column, alignment: .leading)
            }
            .frame(width: column, height: side, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder private var lyrics: some View {
        if lines.isEmpty {
            Text("No lyrics for this song").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(lines.indices, id: \.self) { i in
                            Text(lines[i].text)
                                .font(.system(size: 16, weight: i == active ? .bold : .regular))
                                .foregroundStyle(ink)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                                .onTapGesture { player.seek(lines[i].time) }
                                .id(i)
                        }
                    }
                    .padding(.vertical, 80)
                }
                .onChange(of: active) { _, i in withAnimation { proxy.scrollTo(i, anchor: .center) } }
                .onAppear { proxy.scrollTo(active, anchor: .center) }
            }
        }
    }

    private func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

/// Carátula circular tipo disco: gira mientras suena y se queda quieta al pausar.
struct SpinningDisc: View {
    let track: Track?
    let playing: Bool
    @State private var base: Double = 0
    @State private var since: Date?
    private let degreesPerSecond = 60.0   // una vuelta cada 6 s

    var body: some View {
        TimelineView(.animation(paused: !playing)) { ctx in
            let extra = since.map { ctx.date.timeIntervalSince($0) * degreesPerSecond } ?? 0
            Art(ref: ArtRef(track: track))
                .frame(width: 18, height: 18)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                .overlay(Circle().fill(Color.black.opacity(0.75)).frame(width: 5, height: 5))
                .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: 0.5).frame(width: 5, height: 5))
                .rotationEffect(.degrees(base + extra))
        }
        .onAppear { if playing { since = Date() } }
        .onChange(of: playing) { _, now in
            if now {
                since = Date()
            } else {
                if let s = since { base = (base + Date().timeIntervalSince(s) * degreesPerSecond).truncatingRemainder(dividingBy: 360) }
                since = nil
            }
        }
    }
}

/// Barritas de ecualizador: se mueven al sonar y se quedan fijas en pausa. Usan el color del texto de la fila.
struct EqualizerBars: View {
    let playing: Bool
    private let speeds: [Double] = [5.1, 7.3, 6.2, 8.4]
    private let phases: [Double] = [0, 1.3, 2.1, 0.6]
    private let frozen: [Double] = [0.4, 0.8, 0.55, 0.3]

    private func level(_ i: Int, _ t: Double) -> Double {
        playing ? 0.25 + 0.75 * (0.5 + 0.5 * sin(t * speeds[i] + phases[i])) : frozen[i]
    }

    var body: some View {
        TimelineView(.animation(paused: !playing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().frame(width: 2.5, height: 14 * level(i, t))
                }
            }
            .frame(height: 14, alignment: .bottom)
        }
        .padding(.leading, 4)
    }
}

// MARK: - Carrusel de carátulas del menú principal

extension Artwork {
    /// Miniatura chica (hasta 160 px) para el carrusel.
    static func thumbnail(for track: Track) async -> UIImage? {
        guard let full = await load(custom: nil, track: track) else { return nil }
        let scale = min(1, 160 / max(1, max(full.size.width, full.size.height)))
        return full.preparingThumbnail(of: CGSize(width: full.size.width * scale, height: full.size.height * scale)) ?? full
    }
}

/// Carpeta `CarouselCovers` dentro de la app (visible en Archivos): ahí viven las imágenes que eliges para el carrusel.
enum CarouselFolder {
    static let max = 16
    static let imageTypes: Set<String> = ["jpg", "jpeg", "png", "heic", "webp"]

    static var url: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CarouselCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Todas las imágenes de la carpeta (por nombre), aunque pasen de 16.
    static func allFiles() -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return all.filter { imageTypes.contains($0.pathExtension.lowercased()) }
            .sorted { azBefore($0.lastPathComponent, $1.lastPathComponent) }
    }

    /// Las que usa el carrusel: las primeras 16.
    static func files() -> [URL] { Array(allFiles().prefix(max)) }

    /// Lee una imagen ya reducida (sin cargarla completa en memoria).
    static func downsample(_ file: URL, maxPixel: CGFloat) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Guarda una copia reducida (300 px) en la carpeta, con el nombre ordenado por hora para respetar el orden en que las agregas.
    @discardableResult
    static func save(_ file: URL) -> Bool {
        guard let image = downsample(file, maxPixel: 300), let jpg = image.jpegData(compressionQuality: 0.85) else { return false }
        let name = "\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(4)).jpg"
        return (try? jpg.write(to: url.appendingPathComponent(name), options: .atomic)) != nil
    }
}

/// Imágenes del carrusel: las que elegiste (se leen al instante) o, si no hay ninguna, hasta 16 carátulas al azar de la biblioteca.
@MainActor
final class CoverWall: ObservableObject {
    @Published var images: [UIImage] = []
    @Published var customCount = 0
    private var random: [UIImage] = []

    init() { loadCustom() }

    @discardableResult
    private func loadCustom() -> Bool {
        let list = CarouselFolder.files().compactMap { CarouselFolder.downsample($0, maxPixel: 300) }
        customCount = list.count
        if !list.isEmpty { images = list }
        return !list.isEmpty
    }

    func refresh(tracks: [Track]) async {
        if loadCustom() { return }
        if random.isEmpty, !tracks.isEmpty { random = await pickRandom(tracks) }
        images = random
    }

    private func pickRandom(_ tracks: [Track]) async -> [UIImage] {
        var seen = Set<String>()
        var candidates: [Track] = []
        for t in tracks.shuffled() where seen.insert(t.album).inserted { candidates.append(t) }
        var result: [UIImage] = []
        for t in candidates.prefix(60) {
            if result.count >= CarouselFolder.max { break }
            if let image = await Artwork.thumbnail(for: t) { result.append(image) }
        }
        return result
    }
}

struct CoverThumb: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(1, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .task(id: url) { image = CarouselFolder.downsample(url, maxPixel: 160) }
    }
}

/// Ajustes > Carousel Covers: elige hasta 16 imágenes (o una carpeta con imágenes) para el carrusel.
struct CarouselCoversEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var files = CarouselFolder.files()
    @State private var adding = false
    @State private var note: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Choose up to 16 images (JPG or PNG), or a folder with images. They are saved inside the app, so the carousel shows them right away. With no images, the carousel uses random covers from your library.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("\(files.count) / \(CarouselFolder.max)") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                        ForEach(files, id: \.self) { url in
                            CoverThumb(url: url)
                                .overlay(alignment: .topTrailing) {
                                    Button { remove(url) } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .black.opacity(0.6))
                                    }
                                    .buttonStyle(.plain)
                                    .padding(2)
                                }
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    Button("Add Images") { adding = true }.disabled(files.count >= CarouselFolder.max)
                    Button("Remove All", role: .destructive) { removeAll() }.disabled(files.isEmpty)
                }
            }
            .navigationTitle("Carousel Covers")
            .toolbar { Button("Done") { dismiss() } }
            .fileImporter(isPresented: $adding, allowedContentTypes: [.image, .folder], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                add(urls)
            }
            .alert(note ?? "", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) {
                Button("OK") {}
            }
        }
    }

    private func add(_ urls: [URL]) {
        var room = CarouselFolder.max - files.count
        var skipped = 0
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            let picked: [URL] = isDir.boolValue
                ? ((FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? [])
                    .filter { CarouselFolder.imageTypes.contains($0.pathExtension.lowercased()) }
                    .sorted { azBefore($0.lastPathComponent, $1.lastPathComponent) }
                : [url]
            for file in picked {
                guard room > 0 else { skipped += 1; continue }
                if CarouselFolder.save(file) { room -= 1 }
            }
        }
        files = CarouselFolder.files()
        if skipped > 0 { note = "Only \(CarouselFolder.max) covers fit. \(skipped) image(s) were skipped." }
    }

    private func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        files = CarouselFolder.files()
    }

    private func removeAll() {
        for url in CarouselFolder.allFiles() { try? FileManager.default.removeItem(at: url) }
        files = CarouselFolder.files()
    }
}

/// Reloj del carrusel: solo avanza mientras hay movimiento, así al reanudar sigue desde donde se quedó.
final class CarouselClock {
    static let shared = CarouselClock()
    private var elapsed: Double = 0
    private var since: Date?

    func time(at date: Date) -> Double { elapsed + (since.map { max(0, date.timeIntervalSince($0)) } ?? 0) }

    func run(_ moving: Bool) {
        let now = Date()
        if moving { if since == nil { since = now } }
        else { elapsed = time(at: now); since = nil }
    }
}

/// Fondo del menú principal: 4 filas de carátulas en diagonal que se desplazan despacio y, en medio, la canción actual.
struct CoverCarousel: View {
    let images: [UIImage]
    let current: Track?
    let playing: Bool     // en pausa, la carátula central se encoge y pierde el brillo
    let paused: Bool
    let background: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let gapNear: CGFloat = 14, gapFar: CGFloat = 10
            let base = min(h * 0.25, w * 0.6)
            let s0 = base * 0.55                   // carátulas de las filas
            let c0 = base * 0.85                   // carátula central (más chica)
            let need = c0 + 4 * s0 + 2 * (gapNear + gapFar)
            let f = min(1, (h - 8) / need)
            let c = c0 * f, s = s0 * f
            let d1 = c / 2 + gapNear * f + s / 2   // distancia del centro a las filas 2 y 4
            let d2 = d1 + s + gapFar * f           // distancia del centro a las filas 1 y 5
            ZStack {
                background
                if let t = current {
                    Art(ref: ArtRef(track: t))
                        .frame(width: c, height: c)
                        .scaleEffect(1.15)
                        .blur(radius: 12)
                        .opacity(playing ? 0.38 : 0)
                        .animation(.easeInOut(duration: 0.35), value: playing)
                        .position(x: w / 2, y: h / 2)
                        .id("glow" + t.id)
                        .transition(.opacity)
                }
                if !images.isEmpty {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: paused)) { ctx in
                        let t = CarouselClock.shared.time(at: ctx.date)
                        ZStack {
                            strip(0, size: s, y: h / 2 - d2, dir: 1, speed: 13, tilt: -6, t: t, width: w)
                            strip(1, size: s, y: h / 2 - d1, dir: -1, speed: 17, tilt: -6, t: t, width: w)
                            strip(2, size: s, y: h / 2 + d1, dir: 1, speed: 13, tilt: 6, t: t, width: w)
                            strip(3, size: s, y: h / 2 + d2, dir: -1, speed: 17, tilt: 6, t: t, width: w)
                        }
                    }
                }
                if let t = current {
                    Art(ref: ArtRef(track: t))
                        .frame(width: c, height: c)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.5), radius: 6, y: 3)
                        .scaleEffect(playing ? 1 : 0.82)
                        .animation(.easeInOut(duration: 0.35), value: playing)
                        .position(x: w / 2, y: h / 2)
                        .id(t.id)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.35), value: current?.id)
            .onAppear { CarouselClock.shared.run(!paused) }
            .onChange(of: paused) { _, now in CarouselClock.shared.run(!now) }
            .onDisappear { CarouselClock.shared.run(false) }
            .overlay(alignment: .leading) {
                LinearGradient(colors: [.black.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 10)
            }
        }
    }

    /// Una fila: 4 carátulas que se repiten sin cortes y se desplazan (dir 1 = hacia la derecha, -1 = hacia la izquierda).
    private func strip(_ slot: Int, size: CGFloat, y: CGFloat, dir: CGFloat, speed: Double, tilt: Double, t: Double, width: CGFloat) -> some View {
        let gap: CGFloat = 8
        let pics = (0..<4).map { images[(slot * 4 + $0) % images.count] }
        let loop = (size + gap) * CGFloat(pics.count)
        let rowW = width * 1.3
        let copies = Int(ceil(rowW / loop)) + 2
        let shift = CGFloat((t * speed).truncatingRemainder(dividingBy: Double(loop)))
        let x = dir > 0 ? -loop + shift : -shift
        return HStack(spacing: gap) {
            ForEach(0..<(copies * pics.count), id: \.self) { k in
                Image(uiImage: pics[k % pics.count])
                    .resizable().scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
        }
        .offset(x: x)
        .frame(width: rowW, height: size, alignment: .leading)
        .clipped()
        .rotationEffect(.degrees(tilt))
        .opacity(0.9)
        .position(x: width / 2, y: y)
    }
}
