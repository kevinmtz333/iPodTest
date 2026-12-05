import SwiftUI
import UniformTypeIdentifiers

enum Page: Equatable {
    case root, songs, playlists, playlist(UUID), addSongs(UUID), artists, artist(String), albums, album(String), nowPlaying, upNext, settings, boost
}

struct Item {
    let title: String
    var detail: String = ""
    var art: ArtRef? = nil
    var more: Target? = nil
    var chevron: Bool = false
    var current: Bool = false
    var icon: String? = nil
    var duration: Double? = nil
    var track: Track? = nil     // canción sobre la que actúa el botón central mantenido
    let action: () -> Void
}

enum Target {
    case playlist(UUID), artist(String), album(String), queued(UUID)
    var key: String {
        switch self {
        case .playlist(let id): return "playlist:" + id.uuidString
        case .artist(let n): return "artist:" + n
        case .album(let n): return "album:" + n
        case .queued(let id): return "queued:" + id.uuidString
        }
    }
}

struct SongMenu { let track: Track; let playlist: UUID? }

struct Level { let page: Page; var selection = 0 }

/// Tipos de transición: abrir/cerrar normal = acordeón horizontal; Now Playing = deslizar desde/hacia la derecha.
enum Move {
    case expand, squash, slideIn, slideOut
    static let duration = 0.28
    var isSlide: Bool { self == .slideIn || self == .slideOut }
}
enum Role { case current, leaving }
struct Leaving { let level: Level; let depth: Int; let move: Move; let start: Date }
struct Layer: Identifiable { let id: Int; let level: Level; let role: Role }

struct PodView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: Player
    @State private var stack = [Level(page: .root)]
    @State private var importing = false
    @State private var coverKey: String?
    @State private var target: Target?
    @State private var showOptions = false
    @State private var deleting: UUID?
    @State private var showLyrics = false
    @State private var volumeStamp = 0
    @State private var showVolume = false
    @State private var editingTheme = false
    @State private var naming = false
    @State private var renaming: UUID?
    @State private var name = ""
    @State private var leaving: Leaving?
    @StateObject private var wall = CoverWall()
    @State private var searchOpen = false
    @State private var searchCovered = false   // true cuando el panel ya terminó de abrirse
    @State private var query = ""
    @State private var results: [Track] = []
    @State private var resultSel = 0
    @FocusState private var searchFocused: Bool
    @AppStorage("body") private var shell = "C9CCD1"
    @AppStorage("wheel") private var wheel = "F4F4F4"
    @AppStorage("wheelText") private var wheelText = "77797D"
    @AppStorage("screen") private var screen = "FFFFFF"
    @AppStorage("text") private var text = "111111"
    @AppStorage("accent") private var accent = "2F7DE1"
    @AppStorage("carousel") private var carousel = "1E1F22"
    @AppStorage("topbar") private var topBar = ""     // vacío = barra automática
    @State private var songMenu: SongMenu?
    @State private var showSongMenu = false
    @State private var adding: Track?
    @State private var editingCovers = false
    @State private var importPlaylist: UUID?

    private var page: Page { stack.last!.page }
    private var selection: Int { min(stack.last!.selection, max(0, items.count - 1)) }

    private var device: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                display
                    .frame(height: geo.size.height * 0.52)
                    .background(Color(hex: screen))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(white: 0.12), lineWidth: 3))
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .padding(.horizontal, 20).padding(.top, 14)
                Spacer()
                ClickWheel(color: Color(hex: wheel), label: Color(hex: wheelText), center: Color(hex: shell),
                           turn: turn, select: select, hold: hold, menu: back,
                           next: player.next, previous: player.previous, play: player.toggle)
                    .frame(width: min(230, geo.size.height * 0.314), height: min(230, geo.size.height * 0.314))
                    .padding(.bottom, 20)   // la rueda queda pegada abajo, más cerca de los dedos
            }
        }
        .background(shellBackground)
        .background(VolumeHost(system: player.system).frame(width: 200, height: 40).opacity(0.01).offset(x: -1000))
    }

    private var presented: some View {
        device
        .ignoresSafeArea(.keyboard)
        .background(Color.clear.confirmationDialog(songMenu?.track.title ?? "", isPresented: $showSongMenu, titleVisibility: .visible) { songButtons })
        .background(Color.clear.sheet(item: $adding) { PlaylistPicker(track: $0) })
        .onChange(of: library.tracks, initial: true) { _, tracks in player.restore(tracks) }
        .fileImporter(isPresented: $importing, allowedContentTypes: importTypes, allowsMultipleSelection: coverKey == nil) { result in
            guard case .success(let urls) = result else { return }
            if let key = coverKey {
                if let url = urls.first { library.setCover(key, from: url) }
            } else {
                let into = importPlaylist
                Task { await library.importItems(urls, into: into) }
            }
        }
        .sheet(isPresented: $editingTheme) { ThemeEditor() }
        .sheet(isPresented: $editingCovers, onDismiss: { Task { await wall.refresh(tracks: library.tracks) } }) { CarouselCoversEditor() }
    }

    var body: some View {
        presented
        .confirmationDialog("Options", isPresented: $showOptions, titleVisibility: .visible) { optionButtons }
        .alert(renaming == nil ? "New Playlist" : "Rename", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save", action: savePlaylist)
            Button("Cancel", role: .cancel) {}
        }
        .background(Color.clear.alert("Delete Playlist?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive, action: deletePlaylist)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your songs won't be deleted.") })
        .overlay(Color.clear.allowsHitTesting(false)
            .alert(library.message ?? "", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
                Button("OK") {}
            })
        .task(id: library.tracks.isEmpty) {
            await wall.refresh(tracks: library.tracks)
        }
        .task(id: searchOpen) {
            searchCovered = false
            guard searchOpen else { return }
            try? await Task.sleep(nanoseconds: UInt64((Move.duration + 0.03) * 1_000_000_000))
            if !Task.isCancelled { searchCovered = true }
        }
        .onChange(of: query) { _, q in
            results = Array(library.search(q).prefix(200))
            resultSel = 0
        }
        .task(id: volumeStamp) {
            guard volumeStamp > 0 else { return }
            showVolume = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { showVolume = false }
        }
    }

    private var shellBackground: some View {
        ZStack {
            Color(hex: shell)
            LinearGradient(stops: [.init(color: .white.opacity(0.22), location: 0),
                                   .init(color: .white.opacity(0.06), location: 0.45),
                                   .init(color: .black.opacity(0.22), location: 1)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [.white.opacity(0.14), .clear], center: .topLeading, startRadius: 0, endRadius: 520)
            LinearGradient(stops: [.init(color: .black.opacity(0.35), location: 0),
                                   .init(color: .clear, location: 0.09),
                                   .init(color: .clear, location: 0.91),
                                   .init(color: .black.opacity(0.35), location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .ignoresSafeArea()
    }

    private var importTypes: [UTType] {
        if coverKey != nil { return [.image] }
        return [.audio, .folder, UTType(filenameExtension: "lrc", conformingTo: .data) ?? .plainText]
    }

    private func importMusic() { importPlaylist = nil; coverKey = nil; importing = true }

    /// Importa música desde "Add / Remove Songs": todo lo que elijas se guarda en la biblioteca y se agrega a esa playlist.
    private func importMusic(into playlist: UUID) { importPlaylist = playlist; coverKey = nil; importing = true }

    private func options(_ t: Target) { target = t; showOptions = true }

    @ViewBuilder private var optionButtons: some View {
        if let t = target {
          if case .queued(let tag) = t {
            Button("Remove from Playing Next", role: .destructive) { player.removeQueued(tag) }
          } else {
            if case .playlist(let id) = t {
                Button("Add / Remove Songs") { open(.addSongs(id)) }
                Button("Rename") {
                    renaming = id; name = library.playlists.first { $0.id == id }?.name ?? ""; naming = true
                }
            }
            Button("Choose Photo from Files") { coverKey = t.key; importing = true }
            if library.cover(t.key) != nil { Button("Remove Photo") { library.removeCover(t.key) } }
            if case .playlist(let id) = t {
                Button("Delete Playlist", role: .destructive) { deleting = id }
            }
          }
        }
        Button("Cancel", role: .cancel) {}
    }

    @ViewBuilder private var songButtons: some View {
        if let m = songMenu {
            if let id = m.playlist {
                Button("Remove from Playlist", role: .destructive) { library.toggle(m.track, in: id) }
            }
            Button(m.playlist == nil ? "Add to a Playlist" : "Add to Another Playlist") { adding = m.track }
            Button("Play Next") { player.playNext(m.track) }
            Button("Play Last") { player.playLast(m.track) }
        }
        Button("Cancel", role: .cancel) {}
    }

    /// Botón central mantenido: opciones de la canción seleccionada.
    private func hold() {
        var menu: SongMenu?
        if page == .root, searchOpen {
            if results.indices.contains(resultSel) { menu = SongMenu(track: results[resultSel], playlist: nil) }
        } else if items.indices.contains(selection), let t = items[selection].track {
            if case .playlist(let id) = page { menu = SongMenu(track: t, playlist: id) }
            else { menu = SongMenu(track: t, playlist: nil) }
        }
        guard let menu else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        searchFocused = false
        songMenu = menu
        showSongMenu = true
    }

    private func deletePlaylist() {
        guard let id = deleting else { return }
        stack.removeAll { $0.page == .playlist(id) || $0.page == .addSongs(id) }
        library.removeCover(Target.playlist(id).key)
        library.playlists.removeAll { $0.id == id }
        deleting = nil
    }

    private var pageTarget: Target? { target(for: page) }

    private func target(for page: Page) -> Target? {
        switch page {
        case .playlist(let id): return .playlist(id)
        case .artist(let n): return .artist(n)
        case .album(let n): return .album(n)
        default: return nil
        }
    }

    private func art(_ t: Target, _ first: Track?) -> ArtRef { ArtRef(custom: library.cover(t.key), track: first) }

    private var title: String {
        switch page {
        case .root: return "Menu"
        case .songs: return "Songs"
        case .playlists: return "Playlists"
        case .playlist(let id): return library.playlists.first { $0.id == id }?.name ?? "Playlist"
        case .addSongs: return "Add / Remove"
        case .artists: return "Artists"
        case .artist(let n), .album(let n): return n
        case .albums: return "Albums"
        case .nowPlaying: return "Now Playing"
        case .upNext: return "Playing Next"
        case .settings: return "Settings"
        case .boost: return "Boost: +\(Int(player.boost)) dB"
        }
    }

    private func open(_ p: Page) {
        searchFocused = false   // el teclado no debe quedarse sobre otra pantalla
        transition(p == .nowPlaying ? .slideIn : .expand) { stack.append(Level(page: p)) }
    }
    private func back() {
        if stack.count == 1 { if searchOpen { closeSearch() }; return }
        transition(page == .nowPlaying ? .slideOut : .squash) { stack.removeLast() }
    }

    private func transition(_ move: Move, _ change: () -> Void) {
        let old = Leaving(level: stack.last!, depth: stack.count, move: move, start: Date())
        change()
        leaving = old
    }

    private func songItems(_ list: [Track]) -> [Item] {
        list.enumerated().map { i, t in
            Item(title: t.title, art: ArtRef(track: t), current: player.current?.id == t.id, duration: t.duration, track: t) {
                if player.current?.id == t.id { open(.nowPlaying) }
                else { player.start(list, at: i); showLyrics = false }
            }
        }
    }

    private var items: [Item] { makeItems(for: page) }

    private func makeItems(for page: Page) -> [Item] {
        switch page {
        case .root:
            return [Item(title: "Playlists", chevron: true) { open(.playlists) },
                    Item(title: "Artists", chevron: true) { open(.artists) },
                    Item(title: "Albums", chevron: true) { open(.albums) },
                    Item(title: "Songs", chevron: true) { open(.songs) },
                    Item(title: "Search", icon: "magnifyingglass") { toggleSearch() },
                    Item(title: "Now Playing", chevron: true) { open(.nowPlaying) },
                    Item(title: "Playing Next", detail: player.upNext.isEmpty ? "" : "\(player.upNext.count)", chevron: true) { open(.upNext) },
                    Item(title: "Settings", chevron: true) { open(.settings) }]
        case .songs: return songItems(library.tracks)
        case .playlists:
            return [Item(title: "+ New Playlist") { renaming = nil; name = ""; naming = true }]
                + library.sortedPlaylists.map { p in
                    let t = Target.playlist(p.id)
                    return Item(title: p.name, art: art(t, library.tracks(in: p.id).first), more: t, chevron: true) { open(.playlist(p.id)) }
                }
        case .playlist(let id): return songItems(library.tracks(in: id))
        case .addSongs(let id):
            let chosen = Set(library.playlists.first { $0.id == id }?.trackIDs ?? [])
            return [Item(title: "+ Import Music") { importMusic(into: id) }] + library.tracks.map { t in
                Item(title: t.title, detail: chosen.contains(t.id) ? "✓" : "", art: ArtRef(track: t)) { library.toggle(t, in: id) }
            }
        case .artists:
            let first = Dictionary(grouping: library.tracks, by: \.artist)
            return library.artists.map { n in
                let t = Target.artist(n)
                return Item(title: n, art: art(t, first[n]?.first), more: t, chevron: true) { open(.artist(n)) }
            }
        case .artist(let n): return songItems(library.tracks.filter { $0.artist == n })
        case .albums:
            let first = Dictionary(grouping: library.tracks, by: \.album)
            return library.albums.map { n in
                let t = Target.album(n)
                return Item(title: n, art: art(t, first[n]?.first), more: t, chevron: true) { open(.album(n)) }
            }
        case .album(let n): return songItems(library.tracks.filter { $0.album == n })
        case .settings:
            return [Item(title: "Volume Boost", detail: "+\(Int(player.boost)) dB", chevron: true) { open(.boost) },
                    Item(title: "Wheel Controls", detail: player.wheelUsesSystem ? "iPhone" : "App") { player.wheelUsesSystem.toggle() },
                    Item(title: "Repeat", detail: player.repeatName) { player.cycleRepeat() },
                    Item(title: "Normalization", detail: player.normalize ? "On" : "Off") { player.normalize.toggle() },
                    Item(title: "Gapless", detail: player.gapless ? "On" : "Off") { player.gapless.toggle() },
                    Item(title: "Colors") { editingTheme = true },
                    Item(title: "Carousel Covers", detail: wall.customCount > 0 ? "\(wall.customCount)/16" : "Random") { editingCovers = true },
                    Item(title: "Import Music") { importMusic() },
                    Item(title: "Refresh Library") { Task { await library.scan() } }]
        case .boost:
            return [Item(title: "Increase 1 dB") { if player.boost < 18 { player.boost = min(18, player.boost + 1) } },
                    Item(title: "Decrease 1 dB") { if player.boost > 0 { player.boost = max(0, player.boost - 1) } },
                    Item(title: "Remove Boost") { if player.boost != 0 { player.boost = 0 } }]
        case .nowPlaying: return []
        case .upNext:
            return player.upNext.compactMap { slot in
                guard let tag = slot.tag else { return nil }
                return Item(title: slot.track.title, art: ArtRef(track: slot.track), more: .queued(tag), duration: slot.track.duration) { player.playQueued(tag) }
            }
        }
    }

    private func turn(_ step: Int) {
        if page == .nowPlaying {
            player.changeVolume(step)
            volumeStamp += 1
            return
        }
        if page == .root, searchOpen, !results.isEmpty {
            resultSel = min(results.count - 1, max(0, resultSel + step))
            return
        }
        guard !items.isEmpty else { return }
        stack[stack.count - 1].selection = min(items.count - 1, max(0, selection + step))
    }

    private func select() {
        if page == .root, searchOpen, !results.isEmpty { playResult(resultSel); return }
        if page == .nowPlaying { showLyrics.toggle() }
        else if items.indices.contains(selection) { items[selection].action() }
    }

    // MARK: - Búsqueda (panel dividido en el menú principal)

    private func toggleSearch() {
        if searchOpen { searchFocused = true; return }   // con el panel abierto, la fila Search abre el teclado; se cierra con MENU
        query = ""; results = []; resultSel = 0
        withAnimation(.easeInOut(duration: Move.duration)) { searchOpen = true }
    }

    private func closeSearch() {
        searchFocused = false
        withAnimation(.easeInOut(duration: Move.duration)) { searchOpen = false }
    }

    private func playResult(_ i: Int) {
        guard results.indices.contains(i) else { return }
        let t = results[i]
        searchFocused = false
        if player.current?.id == t.id { open(.nowPlaying) }
        else { player.start(results, at: i); showLyrics = false }
    }

    /// Menú a la izquierda (se recorta hasta donde termina "Now Playing") y, a la derecha, la carátula o el panel de búsqueda.
    private func rootSplit(_ list: [Item], _ sel: Int) -> some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let big = w * 0.55
            let small = max(w * 0.43, 125)
            ZStack(alignment: .topLeading) {
                CoverCarousel(images: wall.images, current: player.current, paused: !player.playing || (searchOpen && searchCovered), background: Color(hex: carousel))
                    .frame(width: w * 0.45, height: h)
                    .clipped()
                    .allowsHitTesting(false)
                    .frame(width: w, height: h, alignment: .trailing)
                menuList(list, sel)
                    .frame(width: big, height: h, alignment: .leading)
                searchPanel(width: w - small, height: h)
                    .offset(x: searchOpen ? small : w)
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .clipped()
        }
    }

    private func searchPanel(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .semibold)).opacity(0.6)
                TextField("Search", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 16))
                    .onSubmit { searchFocused = false }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").opacity(0.5) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).frame(height: 40)
            .background(Color(hex: text).opacity(0.08))
            if results.isEmpty {
                Text(query.trimmingCharacters(in: .whitespaces).isEmpty ? "Type to search" : "No results")
                    .font(.system(size: 14)).opacity(0.6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(results.enumerated()), id: \.offset) { i, t in
                                searchRow(i, t).id(i)
                            }
                        }
                    }
                    .onChange(of: resultSel) { _, v in proxy.scrollTo(v) }
                }
            }
        }
        .frame(width: width, height: height)
        .background(Color(hex: screen))
        .overlay(alignment: .leading) { Rectangle().fill(Color.black.opacity(0.25)).frame(width: 1) }
        .contentShape(Rectangle())
        .allowsHitTesting(searchOpen)
    }

    private func searchRow(_ i: Int, _ t: Track) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(t.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Text(t.artist).font(.system(size: 12)).lineLimit(1).opacity(0.7)
            }
            Spacer(minLength: 0)
            if player.current?.id == t.id { EqualizerBars(playing: player.playing) }
        }
        .padding(.horizontal, 10).frame(height: 48)
        .contentShape(Rectangle())
        .onTapGesture { resultSel = i; playResult(i) }
        .foregroundStyle(i == resultSel ? Color.white : Color(hex: text))
        .background { rowBackground(i, resultSel) }
    }

    private func savePlaylist() {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        if let id = renaming, let i = library.playlists.firstIndex(where: { $0.id == id }) { library.playlists[i].name = clean }
        else { library.playlists.append(Playlist(name: clean)) }
    }

    private var display: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Group {
                    if stack.count > 1 {
                        Button(action: back) {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left").font(.system(size: 12, weight: .bold))
                                Text(title).font(.system(size: 12)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(barInk)
                    } else {
                        Text(title).font(.system(size: 12)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.trailing, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("Kevin's iPod").font(.system(size: 15)).lineLimit(1).fixedSize()
                HStack(spacing: 2) {
                    if page != .nowPlaying, page != .root, player.current != nil {
                        Button { open(.nowPlaying) } label: {
                            SpinningDisc(track: player.current, playing: player.playing)
                                .offset(y: 0.75)
                                .frame(width: 34, height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if let t = pageTarget {
                        Button { options(t) } label: { Image(systemName: "ellipsis").frame(width: 32, height: 22, alignment: .trailing).foregroundStyle(barInk) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 10).frame(height: 26)
            .foregroundStyle(barInk)
            .background(barBackground)
            stage
        }
        .foregroundStyle(Color(hex: text))
    }

    private var barInk: Color {
        topBar.isEmpty ? Color(hex: text) : (Color(hex: topBar).isLight ? .black : .white)
    }

    @ViewBuilder private var barBackground: some View {
        if topBar.isEmpty {
            LinearGradient(colors: Color(hex: screen).isLight ? [.black.opacity(0.22), .black.opacity(0.42)] : [.black.opacity(0.10), .black.opacity(0.30)], startPoint: .top, endPoint: .bottom)
        } else {
            ZStack {
                Color(hex: topBar)
                LinearGradient(colors: [.white.opacity(0.10), .black.opacity(0.12)], startPoint: .top, endPoint: .bottom)
            }
        }
    }

    // MARK: - Páginas y transiciones

    private var layers: [Layer] {
        let current = Layer(id: stack.count, level: stack.last!, role: .current)
        guard let l = leaving else { return [current] }
        let old = Layer(id: l.depth, level: l.level, role: .leaving)
        switch l.move {
        case .expand, .slideIn: return [old, current]      // la nueva queda encima
        case .squash, .slideOut: return [current, old]     // la que sale queda encima
        }
    }

    private func progress(at date: Date) -> CGFloat {
        guard let start = leaving?.start else { return 1 }
        let x = min(1, max(0, date.timeIntervalSince(start) / Move.duration))
        return CGFloat(x * x * (3 - 2 * x))   // suave al inicio y al final
    }

    /// 1 = totalmente visible, 0 = oculta (solo la página que entra o sale se anima).
    private func visibility(_ layer: Layer, _ p: CGFloat) -> CGFloat {
        guard let l = leaving else { return 1 }
        switch (l.move, layer.role) {
        case (.expand, .current), (.slideIn, .current): return p
        case (.squash, .leaving), (.slideOut, .leaving): return 1 - p
        default: return 1
        }
    }

    @ViewBuilder private func layerView(_ layer: Layer, p: CGFloat, width: CGFloat) -> some View {
        let v = visibility(layer, p)
        let slide = leaving?.move.isSlide ?? false
        pageView(layer.level)
            .scaleEffect(x: slide ? 1 : max(0.001, v), y: 1, anchor: .center)
            .offset(x: slide ? (1 - v) * width : 0)
            .allowsHitTesting(layer.role == .current)
    }

    private var stage: some View {
        GeometryReader { geo in
            TimelineView(.animation(paused: leaving == nil)) { ctx in
                let p = progress(at: ctx.date)
                ZStack {
                    ForEach(layers) { layer in
                        layerView(layer, p: p, width: geo.size.width)
                    }
                }
            }
        }
        .clipped()
        .task(id: leaving?.start) {
            guard let start = leaving?.start else { return }
            let rest = Move.duration - Date().timeIntervalSince(start)
            try? await Task.sleep(nanoseconds: UInt64(max(0, rest + 0.05) * 1_000_000_000))
            if !Task.isCancelled, leaving?.start == start { leaving = nil }
        }
    }

    @ViewBuilder private func pageView(_ level: Level) -> some View {
        let list = makeItems(for: level.page)
        let sel = min(level.selection, max(0, list.count - 1))
        Group {
            if level.page == .nowPlaying {
                NowPlayingView(showLyrics: showLyrics, accent: Color(hex: accent),
                               ink: Color(hex: screen).isLight ? .black : .white, showVolume: showVolume)
            } else if level.page == .root {
                rootSplit(list, sel)
            } else if list.isEmpty {
                Text(level.page == .upNext ? "Hold the center button on a song to add it." : target(for: level.page) == nil ? "Nothing here yet" : "No songs. Tap ⋯ above.")
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                menuList(list, sel)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                Color(hex: screen)
                if level.page == .nowPlaying { nowPlayingSheen }
            }
        )
    }

    /// Brillo suave en la esquina superior izquierda y sombra leve abajo a la derecha, según la pantalla sea clara u oscura.
    private var nowPlayingSheen: some View {
        let light = Color(hex: screen).isLight
        return ZStack {
            RadialGradient(colors: [.white.opacity(light ? 0.55 : 0.14), .clear], center: .topLeading, startRadius: 0, endRadius: 330)
            LinearGradient(colors: [.clear, .black.opacity(light ? 0.07 : 0.22)], startPoint: .center, endPoint: .bottomTrailing)
        }
        .allowsHitTesting(false)
    }

    private func menuList(_ list: [Item], _ sel: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.offset) { i, item in
                        row(i, item, sel).id(i)
                    }
                }
            }
            .onChange(of: sel) { _, value in proxy.scrollTo(value) }
            .onAppear { proxy.scrollTo(sel) }
        }
    }

    private func row(_ i: Int, _ item: Item, _ sel: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                if let ref = item.art {
                    Art(ref: ref).frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Text(item.title).font(.system(size: 18)).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Text(item.detail).font(.caption)
                if item.current { EqualizerBars(playing: player.playing) }
                if let d = item.duration, d > 0 {
                    Text(durationText(d)).font(.caption).monospacedDigit().opacity(i == sel ? 1 : 0.65)
                }
                if let icon = item.icon {
                    Image(systemName: icon).font(.system(size: 14, weight: .bold))
                        .opacity(i == sel ? 1 : 0.35)
                }
                if item.chevron {
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold))
                        .opacity(i == sel ? 1 : 0.35)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { stack[stack.count - 1].selection = i; item.action() }
            if let t = item.more {
                Button { options(t) } label: { Image(systemName: "ellipsis").frame(width: 36, height: 40) }
            }
        }
        .fontWeight(.semibold)
        .padding(.horizontal, 10).frame(height: 48)
        .foregroundStyle(i == sel ? Color.white : Color(hex: text))
        .background { rowBackground(i, sel) }
    }

    /// Selected row: accent gradient. Others alternate between a lighter and a darker band.
    @ViewBuilder private func rowBackground(_ i: Int, _ sel: Int) -> some View {
        if i == sel {
            ZStack {
                Color(hex: accent)
                LinearGradient(colors: [.white.opacity(0.28), .black.opacity(0.12)], startPoint: .top, endPoint: .bottom)
            }
        } else {
            let light = Color(hex: screen).isLight
            let lighter = i % 2 == 0
            ZStack {
                if light {
                    (lighter ? Color.black.opacity(0.035) : Color.black.opacity(0.07))
                } else {
                    (lighter ? Color.black.opacity(0.07) : Color.black.opacity(0.18))
                }
                LinearGradient(colors: [.white.opacity(0.05), .black.opacity(0.05)], startPoint: .top, endPoint: .bottom)
            }
        }
    }
}

struct ClickWheel: View {
    let color: Color, label: Color, center: Color
    let turn: (Int) -> Void
    let select: () -> Void
    let hold: () -> Void
    let menu: () -> Void
    let next: () -> Void
    let previous: () -> Void
    let play: () -> Void
    @State private var last: Double?
    @State private var total: Double = 0

    var body: some View {
        GeometryReader { geo in
            let size = geo.size.width
            ZStack {
                Circle().fill(color)
                    .overlay(Circle().fill(LinearGradient(colors: [.white.opacity(0.10), .black.opacity(0.06)], startPoint: .top, endPoint: .bottom)))
                    .shadow(color: .black.opacity(0.35), radius: 5, y: 3)
                    .gesture(DragGesture(minimumDistance: 6)
                        .onChanged { v in
                            let angle = atan2(v.location.y - size / 2, v.location.x - size / 2)
                            if let last {
                                var d = angle - last
                                if d > .pi { d -= 2 * .pi }
                                if d < -.pi { d += 2 * .pi }
                                total += d
                                let steps = Int(total / 0.35)
                                if steps != 0 {
                                    total -= Double(steps) * 0.35
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    turn(steps)
                                }
                            }
                            last = angle
                        }
                        .onEnded { _ in last = nil; total = 0 })
                button(Text("MENU"), menu).offset(y: -size * 0.37)
                button(Image(systemName: "forward.end.alt.fill"), next).offset(x: size * 0.37)
                button(Image(systemName: "backward.end.alt.fill"), previous).offset(x: -size * 0.37)
                button(Image(systemName: "playpause.fill"), play).offset(y: size * 0.37)
                Circle().fill(center)
                    .overlay(Circle().fill(LinearGradient(colors: [.black.opacity(0.08), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom)))
                    .frame(width: size * 0.35, height: size * 0.35)
                    .contentShape(Circle())
                    .onTapGesture(perform: select)
                    .onLongPressGesture(minimumDuration: 0.45, perform: hold)
                    .accessibilityAddTraits(.isButton)
            }
        }
    }

    private func button<V: View>(_ content: V, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { content.font(.system(size: 14, weight: .bold)).foregroundStyle(label).frame(width: 64, height: 54) }
    }
}

/// Lista de playlists para agregar una canción.
struct PlaylistPicker: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    let track: Track

    var body: some View {
        NavigationStack {
            List {
                if library.playlists.isEmpty { Text("No playlists yet. Create one in Playlists.") }
                ForEach(library.sortedPlaylists) { p in
                    let has = p.trackIDs.contains(track.id)
                    Button {
                        library.toggle(track, in: p.id)
                        dismiss()
                    } label: {
                        HStack {
                            Text(p.name)
                            Spacer()
                            if has { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(has)
                }
            }
            .navigationTitle("Add to Playlist")
            .toolbar { Button("Cancel") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}
