import AVFoundation
import AudioToolbox

enum RepeatMode: Int { case off, all, one }

/// Un lugar en la fila de reproducción. `tag` solo lo tienen las canciones agregadas a "Playing Next".
struct Slot { let track: Track; var tag: UUID? = nil }

/// Motor de audio: convierte todo a un mismo formato y encadena bloques (gapless).
/// La ganancia y el limitador se aplican directamente a las muestras.
final class Engine {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    private let queue = DispatchQueue(label: "mipod.audio")
    private var boost: Float = 1
    private var envelope: Float = 1
    private var mode = RepeatMode.off
    private var opened = 0
    private var produced = false

    private struct Segment { let index: Int; let start: AVAudioFramePosition; let offset: Double; let duration: Double }
    private var items: [Slot] = []
    private var token = 0          // identifica la última carga pedida
    private var revision = 0       // cambia cuando cambia la fila
    private var waiting: Set<UUID> = []
    private var looped = false
    private var segments: [Segment] = []
    private var next = 0
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var level: Float = 1
    private var applied: Float?   // última ganancia usada, para cambiar de volumen sin saltos
    private var measuring: Set<String> = []
    private let analysis = DispatchQueue(label: "mipod.loudness", qos: .userInitiated)
    private var scheduled: AVAudioFramePosition = 0
    private var pending = 0
    private var generation = 0
    private var lastSample: AVAudioFramePosition = 0
    private var normalize = true
    private var gapless = true
    private var loudness: [String: Float] = UserDefaults.standard.dictionary(forKey: "loudness") as? [String: Float] ?? [:]

    typealias Status = (index: Int, time: Double, duration: Double, finished: Bool, items: [Slot], token: Int, revision: Int)
    private let lock = NSLock()
    private var snapshot: Status?
    private var ticker: DispatchSourceTimer?

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        // Cada 0.1 s la cola de audio guarda una foto del estado; la interfaz solo lee esa foto y nunca se queda esperando.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let s = self.computeStatus()
            self.lock.lock(); self.snapshot = s; self.lock.unlock()
        }
        timer.resume()
        ticker = timer
    }

    private func clearSnapshot() { lock.lock(); snapshot = nil; lock.unlock() }

    func setVolume(_ v: Float) { queue.async { self.engine.mainMixerNode.outputVolume = v } }
    func setOptions(boostDB: Float, normalize: Bool, gapless: Bool, mode: RepeatMode) {
        queue.async {
            self.boost = pow(10, boostDB / 20)
            let normalizeChanged = self.normalize != normalize
            self.normalize = normalize; self.gapless = gapless; self.mode = mode
            if normalizeChanged { self.updateLevel() }
            self.prepareNext()
        }
    }

    func load(_ list: [Slot], queued: [Slot], at index: Int, token: Int, offset: Double = 0, autoplay: Bool = true) {
        clearSnapshot()   // hasta que la canción nueva esté lista, no hay estado que reportar
        queue.async {
            self.reset()
            self.items = list
            self.token = token
            self.next = index
            self.looped = false
            self.waiting = Set(queued.compactMap(\.tag))
            self.openNext(offset: offset)
            self.merge(queued)
            if self.file == nil { self.openNext() }
            self.fill()
            if autoplay { self.start() }
        }
    }

    /// Cambia las canciones de "Playing Next" sin cortar la que suena.
    func setQueued(_ queued: [Slot]) {
        queue.async {
            self.waiting = Set(queued.compactMap(\.tag))
            guard !self.segments.isEmpty else { return }
            self.merge(queued)
            if self.file == nil && self.next < self.items.count { self.openNext(); self.fill() }
            self.prepareNext()
        }
    }

    /// Lo ya abierto no se toca; después van las agregadas y luego el resto de la lista original.
    private func merge(_ queued: [Slot]) {
        let cut = min(next, items.count)
        let done = items[..<cut]
        let used = Set(done.compactMap(\.tag))
        let fresh = queued.filter { $0.tag.map { !used.contains($0) } ?? false }
        items = Array(done) + fresh + items[cut...].filter { $0.tag == nil }
        revision += 1
    }

    func play() { queue.async { self.start() } }
    func pause() { queue.async { _ = self.position(); self.node.pause(); self.engine.pause() } }
    func stop() { queue.async { self.reset(); self.items = [] } }

    /// (índice en la fila, segundos, duración, terminó, fila)
    func status() -> Status? {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    private func computeStatus() -> Status? {
        let sample = position()
        guard let s = segments.last(where: { $0.start <= sample }) ?? segments.first else { return nil }
        let time = s.offset + Double(max(0, sample - s.start)) / format.sampleRate
        return (s.index, min(time, s.duration), s.duration, pending == 0 && file == nil && next >= items.count, items, token, revision)
    }

    private func position() -> AVAudioFramePosition {
        if node.isPlaying, let t = node.lastRenderTime, let p = node.playerTime(forNodeTime: t) {
            lastSample = max(0, p.sampleTime)
        }
        return lastSample
    }

    private func start() {
        if !engine.isRunning { try? engine.start() }
        if engine.isRunning { node.play() }
    }

    private func reset() {
        generation += 1
        node.stop()
        file = nil; converter = nil; segments = []
        scheduled = 0; pending = 0; lastSample = 0; envelope = 1
    }

    private func openNext(offset: Double = 0) {
        file = nil; converter = nil
        while file == nil && next < items.count {
            let slot = items[next]
            let url = slot.track.url
            let index = next
            next += 1
            if looped, let tag = slot.tag, !waiting.contains(tag) { continue }   // ya sonó: no se repite con Repeat All
            guard let f = try? AVAudioFile(forReading: url),
                  let c = AVAudioConverter(from: f.processingFormat, to: format) else { continue }
            let rate = f.processingFormat.sampleRate
            level = normalize ? normalizationGain(url) : 1
            applied = nil
            opened = index; produced = false
            f.framePosition = min(f.length, AVAudioFramePosition(offset * rate))
            file = f; converter = c
            if segments.count > 40 { segments.removeFirst(20) }
            segments.append(Segment(index: index, start: scheduled, offset: offset, duration: Double(f.length) / rate))
        }
        prepareNext()
    }

    private func readChunk() -> AVAudioPCMBuffer? {
        guard let f = file, let c = converter,
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410) else { return nil }
        var error: NSError?
        let result = c.convert(to: out, error: &error) { count, state in
            guard f.framePosition < f.length,
                  let input = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: count),
                  (try? f.read(into: input)) != nil, input.frameLength > 0 else {
                state.pointee = .endOfStream
                return nil
            }
            state.pointee = .haveData
            return input
        }
        if result == .error || out.frameLength == 0 { return nil }
        if let data = out.floatChannelData { limit(data, frames: Int(out.frameLength)) }
        return out
    }

    /// Aplica la ganancia y evita que la señal pase del máximo: baja al instante y se recupera suave.
    private func limit(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        let target = level * boost
        let from = applied ?? target
        let step = (target - from) / Float(frames)
        applied = target
        let release: Float = 1 / (0.2 * 44100)
        let left = data[0], right = data[1]
        for i in 0..<frames {
            let gain = from + step * Float(i + 1)
            let l = left[i] * gain, r = right[i] * gain
            let peak = max(abs(l), abs(r))
            let needed: Float = peak > 0.97 ? 0.97 / peak : 1
            if needed < envelope { envelope = needed }
            else { envelope = min(needed, envelope + (1 - envelope) * release) }
            left[i] = l * envelope
            right[i] = r * envelope
        }
    }

    private func fill() {
        while pending < 5 && file != nil {
            if let buffer = readChunk() {
                produced = true
                schedule(buffer)
            } else {
                if produced && mode == .one { next = opened }
                else if produced && mode == .all && next >= items.count { next = 0; looped = true }
                if !gapless && next < items.count, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 66150) {
                    silence.frameLength = silence.frameCapacity
                    if let data = silence.floatChannelData {
                        for ch in 0..<2 { data[ch].initialize(repeating: 0, count: Int(silence.frameLength)) }
                    }
                    schedule(silence)
                }
                openNext()
            }
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        let current = generation
        pending += 1
        scheduled += AVAudioFramePosition(buffer.frameLength)
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.queue.async {
                guard let self, self.generation == current else { return }
                self.pending -= 1
                self.fill()
            }
        }
    }

    /// Ganancia de normalización. Si la canción aún no está medida, se mide en el momento.
    private func normalizationGain(_ url: URL) -> Float {
        let key = url.lastPathComponent
        if loudness[key] == nil, let db = Self.measure(url) { store(db, key) }
        return gain(for: loudness[key])
    }

    private func gain(for db: Float?) -> Float {
        guard let db else { return 1 }
        let correction = min(12, max(-12, -14 - db))   // objetivo: -14 dB RMS
        return pow(10, correction / 20)
    }

    private func store(_ db: Float, _ key: String) {
        loudness[key] = db
        UserDefaults.standard.set(loudness, forKey: "loudness")
    }

    /// Mide en segundo plano para no dejar sin audio a la canción que está sonando.
    private func measureLater(_ url: URL) {
        let key = url.lastPathComponent
        guard loudness[key] == nil, !measuring.contains(key) else { return }
        measuring.insert(key)
        analysis.async { [weak self] in
            let db = Self.measure(url)
            self?.queue.async {
                guard let self else { return }
                self.measuring.remove(key)
                guard let db else { return }
                self.store(db, key)
                if self.normalize, self.file?.url.lastPathComponent == key { self.level = self.gain(for: db) }
            }
        }
    }

    /// Al activar o desactivar Normalization con una canción sonando.
    private func updateLevel() {
        guard let url = file?.url else { return }
        if !normalize { level = 1 }
        else if let db = loudness[url.lastPathComponent] { level = gain(for: db) }
        else { measureLater(url) }
    }

    /// Deja medida de antemano la siguiente canción.
    private func prepareNext() {
        guard normalize, !items.isEmpty else { return }
        if next < items.count { measureLater(items[next].track.url) }
        else if mode == .all { measureLater(items[0].track.url) }
    }

    /// Volumen medio (RMS) de la canción, ignorando silencios. Se calcula una vez y se guarda.
    private static func measure(_ url: URL) -> Float? {
        guard let f = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 32768) else { return nil }
        var sum: Double = 0, count = 0
        while f.framePosition < f.length, (try? f.read(into: buffer)) != nil, buffer.frameLength > 0,
              let data = buffer.floatChannelData {
            var block: Double = 0
            let n = Int(buffer.frameLength)
            for i in 0..<n { block += Double(data[0][i] * data[0][i]) }
            if block / Double(n) > 0.00001 { sum += block; count += n }
        }
        return count > 0 ? Float(10 * log10(sum / Double(count))) : nil
    }
}
