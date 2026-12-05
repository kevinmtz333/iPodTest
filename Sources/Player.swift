import AVFoundation
import MediaPlayer

@MainActor
final class Player: ObservableObject {
    @Published var queue: [Track] = []
    @Published var index = 0
    @Published var playing = false
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var boost: Double = UserDefaults.standard.double(forKey: "boost") { didSet { options() } }
    @Published var normalize = UserDefaults.standard.object(forKey: "normalize") as? Bool ?? true { didSet { options() } }
    @Published var gapless = UserDefaults.standard.object(forKey: "gapless") as? Bool ?? true { didSet { options() } }
    @Published var mode = RepeatMode(rawValue: UserDefaults.standard.integer(forKey: "repeat")) ?? .off { didSet { options() } }
    @Published var wheelUsesSystem = UserDefaults.standard.object(forKey: "wheelSystem") as? Bool ?? true {
        didSet { UserDefaults.standard.set(wheelUsesSystem, forKey: "wheelSystem"); applyVolume() }
    }
    @Published var appVolume: Double = UserDefaults.standard.object(forKey: "appVolume") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(appVolume, forKey: "appVolume"); applyVolume() }
    }
    @Published var shownVolume: Double = 1
    let system = SystemVolume()

    private let engine = Engine()
    private var timer: Timer?
    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        sendOptions()
        applyVolume()
        remote()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let should = AVAudioSession.InterruptionOptions(rawValue: raw).contains(.shouldResume)
            if type == AVAudioSession.InterruptionType.began.rawValue {
                Task { @MainActor in self?.interrupted() }
            } else if type == AVAudioSession.InterruptionType.ended.rawValue, should {
                Task { @MainActor in await self?.resumeAfterInterruption() }
            }
        }
        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let lost = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            if lost { Task { @MainActor in self?.pause() } }
        }
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
    }

    /// true solo si la música sonaba cuando entró la llamada y nadie la ha pausado o cambiado después.
    private var wasInterrupted = false

    private func interrupted() {
        guard playing else { return }
        pause()
        wasInterrupted = true
    }

    /// Al colgar, iOS puede tardar un momento en devolver el audio: se intenta varias veces.
    private func resumeAfterInterruption() async {
        for _ in 0..<5 {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard wasInterrupted else { return }
            if (try? AVAudioSession.sharedInstance().setActive(true)) != nil {
                wasInterrupted = false
                playing = true
                reload(); publish()
                return
            }
        }
    }

    private func sendOptions() {
        engine.setOptions(boostDB: Float(boost), normalize: normalize, gapless: gapless, mode: mode)
    }

    private func options() {
        UserDefaults.standard.set(boost, forKey: "boost")
        UserDefaults.standard.set(normalize, forKey: "normalize")
        UserDefaults.standard.set(gapless, forKey: "gapless")
        UserDefaults.standard.set(mode.rawValue, forKey: "repeat")
        sendOptions()   // sin recargar la canción: el motor aplica los cambios sobre la marcha
    }

    private func applyVolume() { engine.setVolume(wheelUsesSystem ? 1 : Float(appVolume)) }

    func changeVolume(_ steps: Int) {
        let delta = Double(steps) * 0.04
        if wheelUsesSystem {
            shownVolume = system.change(by: delta)
        } else {
            appVolume = min(1, max(0, appVolume + delta))
            shownVolume = appVolume
        }
    }

    func cycleRepeat() { mode = RepeatMode(rawValue: (mode.rawValue + 1) % 3) ?? .off }
    var repeatName: String { ["Off", "All", "One"][mode.rawValue] }

    func start(_ list: [Track], at i: Int) {
        wasInterrupted = false
        queue = list; index = i; time = 0; playing = true
        try? AVAudioSession.sharedInstance().setActive(true)
        engine.load(list.map(\.url), at: i)
        publish()
    }

    private func reload() {
        guard current != nil else { return }
        engine.load(queue.map(\.url), at: index, offset: time, autoplay: playing)
    }

    func toggle() { playing ? pause() : resume() }
    func pause() {
        wasInterrupted = false
        guard playing else { return }
        playing = false; engine.pause(); publish()
    }
    func resume() {
        guard current != nil else { return }
        wasInterrupted = false
        playing = true
        try? AVAudioSession.sharedInstance().setActive(true)
        engine.play(); publish()
    }
    func next() {
        if index + 1 < queue.count { start(queue, at: index + 1) }
        else if mode == .all && !queue.isEmpty { start(queue, at: 0) }
    }
    func previous() { if current != nil { start(queue, at: time > 3 ? index : max(0, index - 1)) } }
    func seek(_ t: Double) {
        guard current != nil else { return }
        time = t; reload(); publish()
    }

    private func tick() {
        guard playing, let s = engine.status() else { return }
        let changed = s.index != index || abs(s.duration - duration) > 0.1
        index = s.index; time = s.time; duration = s.duration
        if s.finished { playing = false; time = 0; engine.load(queue.map(\.url), at: 0, autoplay: false); index = 0 }
        if changed || s.finished { publish() }
    }

    /// Carátula de la canción actual ya lista para el sistema: se lee una sola vez por canción, así pausar o mover el tiempo no la borra.
    private var lockArt: (id: String, art: MPMediaItemArtwork)?
    private var lockArtTried: String?

    private func publish() {
        guard let t = current else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info(t)   // incluye la carátula si ya está lista
        guard lockArtTried != t.id else { return }
        lockArtTried = t.id
        Task {
            guard let image = await Artwork.load(custom: nil, track: t), current?.id == t.id else { return }
            lockArt = (t.id, Artwork.lockScreen(image))
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info(t)
        }
    }

    private func info(_ t: Track) -> [String: Any] {
        var d: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyAlbumTitle: t.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
        if let a = lockArt, a.id == t.id { d[MPMediaItemPropertyArtwork] = a.art }
        return d
    }

    private func remote() {
        let c = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (Player) -> Void) {
            command.addTarget { [weak self] _ in
                Task { @MainActor in if let self { action(self) } }
                return .success
            }
        }
        on(c.playCommand) { $0.resume() }
        on(c.pauseCommand) { $0.pause() }
        on(c.togglePlayPauseCommand) { $0.toggle() }
        on(c.nextTrackCommand) { $0.next() }
        on(c.previousTrackCommand) { $0.previous() }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in self?.seek(t) }
            return .success
        }
    }
}
