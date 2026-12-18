import AVFoundation
import Combine
import CoreData
import Foundation
import UIKit

/// Orquesta una noche de monitoreo: micrófono -> pipeline (en una cola de
/// audio) -> minutos y eventos guardados en Core Data (en el hilo principal).
/// Los eventos se clasifican y codifican en una cola aparte, de uno en uno.
@MainActor
final class MonitorController: ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var currentDbfs: Double?
    @Published private(set) var minutesSaved = 0
    @Published private(set) var eventsDetected = 0
    @Published var permissionDenied = false
    @Published var lastError: String?

    private var capture: AudioCapture?
    private var pipeline: AudioPipeline?
    private var aggregator = NoiseAggregator()
    private var session: SleepSession?
    private var context: NSManagedObjectContext?
    private var pipelineStart = Date()
    private var lastReading = Date()
    private var lastAudible = Date()
    private var watchdog: Timer?
    private let audioQueue = DispatchQueue(label: "somnia.audio", qos: .userInitiated)
    private let eventQueue = DispatchQueue(label: "somnia.events", qos: .utility)
    private let classifier = SoundClassifier()

    static let maxClipsPerNight = 1000
    private static let staleAfter: TimeInterval = 120
    private static let mutedAfter: TimeInterval = 180

    /// Margen del detector (dB sobre el fondo); se lee de Ajustes al iniciar.
    static let marginKey = "openMarginDb"

    // MARK: - Iniciar / detener

    func start(context: NSManagedObjectContext) async {
        guard !isRunning else { return }
        let granted = await Self.requestMicrophone()
        guard granted else {
            permissionDenied = true
            return
        }

        // Primero el micrófono: la noche solo se crea si la captura arrancó
        // (crearla y borrarla al fallar dejaba a la pantalla con un objeto borrado).
        let capture = AudioCapture()
        capture.onSamples = { [weak self] samples in
            self?.audioQueue.async { self?.pipeline?.feed(samples) }
        }
        capture.onFailure = { [weak self] error in
            Task { @MainActor in self?.lastError = error.localizedDescription }
        }
        do {
            try capture.start()
        } catch {
            capture.stop()
            lastError = error.localizedDescription
            return
        }
        lastError = nil

        UIDevice.current.isBatteryMonitoringEnabled = true
        let now = Date()
        let night = SleepSession(context: context, start: now, batteryStart: batteryPercent())
        try? context.save()
        self.context = context
        self.session = night

        aggregator = NoiseAggregator()
        minutesSaved = 0
        eventsDetected = 0
        startedAt = now
        newPipeline()

        self.capture = capture
        lastReading = Date()
        lastAudible = Date()
        isRunning = true
        startWatchdog()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        watchdog?.invalidate()
        watchdog = nil
        capture?.stop()
        capture = nil

        // Que el audio pendiente y el último evento alcancen a guardarse.
        audioQueue.sync {}
        eventQueue.sync {}
        if let pending = aggregator.flush() { saveMinute(pending) }
        session?.end = Date()
        session?.batteryEnd = batteryPercent()
        try? context?.save()
        session = nil
        pipeline = nil
        startedAt = nil
        currentDbfs = nil
    }

    /// Cierra noches que quedaron abiertas porque iOS terminó la app a media
    /// grabación: el fin es el último minuto realmente grabado.
    static func closeDanglingSessions(in context: NSManagedObjectContext) {
        let open = SomniaStore.fetchSessions(context, predicate: NSPredicate(format: "end == nil"))
        for night in open {
            let last = night.minutes.map(\.minuteIndex).max()
            night.end = night.start.addingTimeInterval(TimeInterval(((last ?? -1) + 1) * 60))
        }
        if !open.isEmpty { try? context.save() }
    }

    // MARK: - Pipeline

    private func newPipeline() {
        let margin = UserDefaults.standard.object(forKey: Self.marginKey) as? Double ?? 12
        var config = EventDetector.Config()
        config.openMarginDb = margin
        let base = Date()
        pipelineStart = base
        // Los eventos se guardan en ESTA noche aunque se detenga antes de que terminen.
        guard let night = session, let context else { return }
        pipeline = AudioPipeline(
            detector: EventDetector(config: config),
            onSecond: { [weak self] db in
                Task { @MainActor in self?.onSecond(db) }
            },
            onEvent: { [weak self] capture in
                self?.eventQueue.async { self?.processEvent(capture, base: base, night: night, context: context) }
            }
        )
    }

    private func onSecond(_ dbfs: Double) {
        lastReading = Date()
        if dbfs > DbMeter.floorDbfs + 1 { lastAudible = lastReading }
        currentDbfs = dbfs
        if let minute = aggregator.add(dbfs) { saveMinute(minute) }
    }

    private func saveMinute(_ stats: MinuteStats) {
        guard let session, let context else { return }
        let m = NoiseMinute(context: context, stats: stats)
        m.session = session
        minutesSaved = stats.minuteIndex + 1
        try? context.save()
    }

    /// En la cola de eventos: clasificar y guardar el clip; luego registrar en la BD.
    nonisolated private func processEvent(_ capture: EventCapture, base: Date,
                                          night session: SleepSession, context: NSManagedObjectContext) {
        let start = base.addingTimeInterval(TimeInterval(capture.startOffsetMs) / 1000)
        let end = base.addingTimeInterval(TimeInterval(capture.endOffsetMs) / 1000)
        let result = classifier.classify(capture.pcm)
        Task { @MainActor in
            var clip: String?
            if session.events.filter({ $0.clipFile != nil }).count < Self.maxClipsPerNight {
                let name = "evt_\(Int(start.timeIntervalSince(session.start) * 1000))"
                let id = session.id
                clip = await Task.detached { ClipStore.write(capture.pcm, session: id, name: name) }.value
            }
            let event = SoundEventRecord(
                context: context, start: start, end: end,
                dbPeak: capture.peakDbfs, dbAvg: capture.avgDbfs,
                category: result?.category.rawValue ?? SomniaCategory.other.rawValue,
                confidence: result?.score, rawLabel: result?.label, clipFile: clip
            )
            event.session = session
            if self.session === session { self.eventsDetected += 1 }
            try? context.save()
        }
    }

    // MARK: - Watchdog

    /// Si dejan de llegar lecturas, o solo llegan ceros (micrófono bloqueado),
    /// reabre la captura y empieza un pipeline nuevo alineado con el reloj.
    private func startWatchdog() {
        watchdog = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkHealth() }
        }
    }

    private func checkHealth() {
        guard isRunning, let session else { return }
        let now = Date()
        let stale = now.timeIntervalSince(lastReading) > Self.staleAfter
        let muted = now.timeIntervalSince(lastAudible) > Self.mutedAfter
        guard stale || muted else { return }
        audioQueue.sync {}
        let minute = Int(now.timeIntervalSince(session.start) / 60)
        if let pending = aggregator.resume(at: minute) { saveMinute(pending) }
        newPipeline()
        lastReading = now
        lastAudible = now
        capture?.restart()
    }

    /// Permiso del micrófono (AVAudioSession, disponible en iOS 15).
    private static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private func batteryPercent() -> Int? {
        let level = UIDevice.current.batteryLevel
        return level >= 0 ? Int((level * 100).rounded()) : nil
    }
}
