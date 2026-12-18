import AVFoundation
import Foundation
import SoundAnalysis

/// Captura continua del micrófono, convertida a 16 kHz mono Float. Usa el modo
/// `.measurement` (sin control automático de ganancia) para que los dB sean
/// comparables entre noches. Con el modo de fondo "audio" sigue grabando con
/// la pantalla apagada. Se re-arma sola tras interrupciones (llamadas, Siri).
final class AudioCapture {

    var onSamples: (([Float]) -> Void)?
    var onFailure: ((Error) -> Void)?

    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                       sampleRate: Double(AudioPipeline.sampleRate),
                                       channels: 1, interleaved: false)!
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning = false

    func start() throws {
        // Primero la configuración ideal (.record + .measurement). Si el iPhone la
        // rechaza (pasa en algunos modelos con iOS 15), se reintenta con la
        // configuración más compatible antes de rendirse.
        do {
            try configure(category: .record, mode: .measurement)
            try startEngine()
        } catch let first {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine = AVAudioEngine()
            do {
                try configure(category: .playAndRecord, mode: .default)
                try startEngine()
            } catch {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                try? AVAudioSession.sharedInstance().setActive(false)
                throw Self.describe(first, then: error)
            }
        }
        isRunning = true
        observeInterruptions()
    }

    private func configure(category: AVAudioSession.Category, mode: AVAudioSession.Mode) throws {
        let session = AVAudioSession.sharedInstance()
        do { try session.setCategory(category, mode: mode, options: []) }
        catch { throw Step("category", error) }
        do { try session.setActive(true) }
        catch { throw Step("activate", error) }
    }

    /// Paso donde falló el audio, para que el mensaje diga algo útil.
    private struct Step: Error {
        let name: String
        let error: Error
        init(_ name: String, _ error: Error) { self.name = name; self.error = error }
        var code: String {
            let ns = error as NSError
            let c = UInt32(bitPattern: Int32(truncatingIfNeeded: ns.code))
            let bytes = [24, 16, 8, 0].map { UInt8((c >> UInt32($0)) & 0xFF) }
            if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) {
                return "\(ns.code) '\(String(decoding: bytes, as: UTF8.self))'"
            }
            return "\(ns.code)"
        }
    }

    private static func describe(_ first: Error, then second: Error) -> NSError {
        func tag(_ e: Error) -> String {
            if let s = e as? Step { return "\(s.name) \(s.code)" }
            return "\((e as NSError).code)"
        }
        let msg = String(localized: "The microphone could not be started.")
        return NSError(domain: "Somnia", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "\(msg) [\(tag(first)) / \(tag(second))]"])
    }

    func stop() {
        isRunning = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Reabre el micrófono (tras una interrupción o si el watchdog detecta silencio).
    func restart() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try startEngine()
        } catch {
            onFailure?(error)
        }
    }

    private func startEngine() throws {
        let input = engine.inputNode
        // El formato real del hardware (inputFormat) es el único que el tap acepta
        // sin error; outputFormat puede quedar desfasado tras cambiar la sesión.
        let inFormat = input.inputFormat(forBus: 0)
        // Recién concedido el permiso, algunos iPhone reportan el micrófono sin
        // canales por un instante: instalar el tap así hace que AVAudioEngine truene.
        guard inFormat.channelCount > 0, inFormat.sampleRate > 0 else {
            throw NSError(domain: "Somnia", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The microphone isn’t available. Try again in a moment.")])
        }
        converter = AVAudioConverter(from: inFormat, to: target)
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            self?.convert(buffer)
        }
        engine.prepare()
        do { try engine.start() }
        catch { throw Step("engine", error) }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var delivered = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if delivered {
                status.pointee = .noDataNow
                return nil
            }
            delivered = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData, out.frameLength > 0 else { return }
        onSamples?(Array(UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength))))
    }

    private func observeInterruptions() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.restart()
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            self?.restart()
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: engine, queue: .main) { [weak self] _ in
            self?.restart()
        })
    }
}

/// Clasificación on-device con el clasificador de sonidos integrado de Apple
/// (SoundAnalysis, ~300 clases). Toma el máximo por clase entre ventanas y
/// decide con ScoreDecoder. Nada sale del teléfono.
final class SoundClassifier {

    struct Result {
        let label: String
        let score: Double
        let category: SomniaCategory
    }

    private final class Collector: NSObject, SNResultsObserving {
        var maxScores: [String: Double] = [:]
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let r = result as? SNClassificationResult else { return }
            for c in r.classifications {
                maxScores[c.identifier] = max(maxScores[c.identifier] ?? 0, c.confidence)
            }
        }
    }

    func classify(_ pcm: [Float], sampleRate: Double = Double(AudioPipeline.sampleRate)) -> Result? {
        guard !pcm.isEmpty,
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1),
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
        else { return nil }
        request.overlapFactor = 0.5

        // Un evento más corto que la ventana del modelo se rellena con silencio.
        var samples = pcm
        let minFrames = Int(request.windowDuration.seconds * sampleRate) + 1
        if samples.count < minFrames {
            samples += [Float](repeating: 0, count: minFrames - samples.count)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel[0].update(from: $0.baseAddress!, count: samples.count) }

        let analyzer = SNAudioStreamAnalyzer(format: format)
        let collector = Collector()
        do {
            try analyzer.add(request, withObserver: collector)
        } catch {
            return nil
        }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()

        let d = ScoreDecoder.decide(collector.maxScores)
        return Result(label: d.label, score: d.score, category: d.category)
    }
}

/// Archivos de clips: `Application Support/clips/<sesión>/<evento>.m4a`.
/// La carpeta se excluye de los respaldos de iCloud: el audio no sale del teléfono.
enum ClipStore {

    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = base.appendingPathComponent("clips", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    static func url(for file: String) -> URL { root.appendingPathComponent(file) }

    static func deleteSession(_ id: UUID) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    /// Pico objetivo de los clips guardados. Se graban muy bajos (~-45 dBFS);
    /// se normalizan al guardar para que se escuchen bien al reproducirlos o
    /// enviarlos. El nivel real queda en `dbPeak` del evento.
    static let targetPeak: Float = 0.7
    static let maxGain: Float = 100 // +40 dB

    /// Guarda el PCM como AAC/M4A (16 kHz mono). Devuelve el nombre relativo.
    static func write(_ pcm: [Float], session: UUID, name: String) -> String? {
        let relative = "\(session.uuidString)/\(name).m4a"
        let url = url(for: relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let peak = pcm.map(abs).max() ?? 0
        let gain = peak > 0 ? min(maxGain, targetPeak / peak) : 1
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioPipeline.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                frameCapacity: AVAudioFrameCount(pcm.count)),
                  let channel = buffer.floatChannelData else { return nil }
            buffer.frameLength = AVAudioFrameCount(pcm.count)
            for i in 0..<pcm.count { channel[0][i] = pcm[i] * gain }
            try file.write(from: buffer)
            return relative
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }
}
