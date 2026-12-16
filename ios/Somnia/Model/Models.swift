import CoreData
import Foundation

// Base de datos con Core Data (disponible en iOS 15; SwiftData exige iOS 17).
// El modelo se define en código (SomniaStore.model), sin .xcdatamodeld: no hay
// editor de Xcode en este proyecto (se compila en CI desde Linux).

/// Una noche (o siesta) de monitoreo.
@objc(SleepSession)
final class SleepSession: NSManagedObject {
    @NSManaged var id: UUID
    @NSManaged var start: Date
    @NSManaged var end: Date?
    @NSManaged var calibrationOffset: Double
    @NSManaged var batteryStartNumber: NSNumber?
    @NSManaged var batteryEndNumber: NSNumber?
    @NSManaged var minutesSet: NSSet?
    @NSManaged var eventsSet: NSSet?

    convenience init(context: NSManagedObjectContext, start: Date, batteryStart: Int?) {
        self.init(context: context)
        id = UUID()
        self.start = start
        self.batteryStart = batteryStart
        calibrationOffset = DbMeter.calibrationOffset
    }

    var batteryStart: Int? {
        get { batteryStartNumber?.intValue }
        set { batteryStartNumber = newValue.map { NSNumber(value: $0) } }
    }

    var batteryEnd: Int? {
        get { batteryEndNumber?.intValue }
        set { batteryEndNumber = newValue.map { NSNumber(value: $0) } }
    }

    var minutes: [NoiseMinute] { (minutesSet as? Set<NoiseMinute>).map(Array.init) ?? [] }
    var events: [SoundEventRecord] { (eventsSet as? Set<SoundEventRecord>).map(Array.init) ?? [] }

    var durationMinutes: Int? {
        end.map { Int($0.timeIntervalSince(start) / 60) }
    }

    var sortedMinutes: [NoiseMinute] { minutes.sorted { $0.minuteIndex < $1.minuteIndex } }
    var sortedEvents: [SoundEventRecord] { events.sorted { $0.start < $1.start } }

    var summary: NightSummary { NightSummary.of(events.map(\.snapshot)) }
}

/// Serie de ruido: dBFS por minuto (sin audio).
@objc(NoiseMinute)
final class NoiseMinute: NSManagedObject {
    @NSManaged var minuteIndex: Int
    @NSManaged var dbMin: Double
    @NSManaged var dbAvg: Double
    @NSManaged var dbMax: Double
    @NSManaged var session: SleepSession?

    convenience init(context: NSManagedObjectContext, stats: MinuteStats) {
        self.init(context: context)
        minuteIndex = stats.minuteIndex
        dbMin = stats.dbMin
        dbAvg = stats.dbAvg
        dbMax = stats.dbMax
    }
}

/// Un evento de sonido detectado. El clip vive como archivo (ver ClipStore).
@objc(SoundEventRecord)
final class SoundEventRecord: NSManagedObject {
    @NSManaged var id: UUID
    @NSManaged var start: Date
    @NSManaged var end: Date
    @NSManaged var dbPeak: Double
    @NSManaged var dbAvg: Double
    @NSManaged var category: String
    @NSManaged var confidenceNumber: NSNumber?
    @NSManaged var rawLabel: String?
    @NSManaged var clipFile: String?
    /// Reetiquetado manual; tiene prioridad sobre `category`.
    @NSManaged var manualLabel: String?
    @NSManaged var session: SleepSession?

    convenience init(context: NSManagedObjectContext, start: Date, end: Date, dbPeak: Double, dbAvg: Double,
                     category: String, confidence: Double?, rawLabel: String?, clipFile: String?) {
        self.init(context: context)
        id = UUID()
        self.start = start
        self.end = end
        self.dbPeak = dbPeak
        self.dbAvg = dbAvg
        self.category = category
        self.confidence = confidence
        self.rawLabel = rawLabel
        self.clipFile = clipFile
    }

    var confidence: Double? {
        get { confidenceNumber?.doubleValue }
        set { confidenceNumber = newValue.map { NSNumber(value: $0) } }
    }

    var effectiveCategory: SomniaCategory {
        SomniaCategory(rawValue: manualLabel ?? category) ?? .other
    }

    var duration: TimeInterval { end.timeIntervalSince(start) }

    var snapshot: EventSnapshot {
        EventSnapshot(start: start, end: end, dbPeak: dbPeak, category: effectiveCategory)
    }
}

/// El modelo y el contenedor de Core Data.
enum SomniaStore {

    /// Modelo construido en código. Cambiarlo (agregar campos) es una migración:
    /// los campos nuevos deben ser opcionales o tener valor por defecto para que
    /// la migración ligera automática funcione.
    static let model: NSManagedObjectModel = {
        func attr(_ name: String, _ type: NSAttributeType, optional: Bool = false,
                  default value: Any? = nil) -> NSAttributeDescription {
            let a = NSAttributeDescription()
            a.name = name
            a.attributeType = type
            a.isOptional = optional
            a.defaultValue = value
            return a
        }

        let session = NSEntityDescription()
        session.name = "SleepSession"
        session.managedObjectClassName = NSStringFromClass(SleepSession.self)

        let minute = NSEntityDescription()
        minute.name = "NoiseMinute"
        minute.managedObjectClassName = NSStringFromClass(NoiseMinute.self)

        let event = NSEntityDescription()
        event.name = "SoundEventRecord"
        event.managedObjectClassName = NSStringFromClass(SoundEventRecord.self)

        // Relaciones: una noche tiene muchos minutos y eventos; se borran con ella.
        func toMany(_ name: String, _ dest: NSEntityDescription) -> NSRelationshipDescription {
            let r = NSRelationshipDescription()
            r.name = name
            r.destinationEntity = dest
            r.minCount = 0
            r.maxCount = 0
            r.isOptional = true
            r.deleteRule = .cascadeDeleteRule
            return r
        }
        func toOne(_ dest: NSEntityDescription) -> NSRelationshipDescription {
            let r = NSRelationshipDescription()
            r.name = "session"
            r.destinationEntity = dest
            r.minCount = 0
            r.maxCount = 1
            r.isOptional = true
            r.deleteRule = .nullifyDeleteRule
            return r
        }
        let minutes = toMany("minutesSet", minute)
        let events = toMany("eventsSet", event)
        let minuteSession = toOne(session)
        let eventSession = toOne(session)
        minutes.inverseRelationship = minuteSession
        minuteSession.inverseRelationship = minutes
        events.inverseRelationship = eventSession
        eventSession.inverseRelationship = events

        session.properties = [
            attr("id", .UUIDAttributeType),
            attr("start", .dateAttributeType),
            attr("end", .dateAttributeType, optional: true),
            attr("calibrationOffset", .doubleAttributeType, default: DbMeter.calibrationOffset),
            attr("batteryStartNumber", .integer64AttributeType, optional: true),
            attr("batteryEndNumber", .integer64AttributeType, optional: true),
            minutes, events,
        ]
        minute.properties = [
            attr("minuteIndex", .integer64AttributeType, default: 0),
            attr("dbMin", .doubleAttributeType, default: 0.0),
            attr("dbAvg", .doubleAttributeType, default: 0.0),
            attr("dbMax", .doubleAttributeType, default: 0.0),
            minuteSession,
        ]
        event.properties = [
            attr("id", .UUIDAttributeType),
            attr("start", .dateAttributeType),
            attr("end", .dateAttributeType),
            attr("dbPeak", .doubleAttributeType, default: 0.0),
            attr("dbAvg", .doubleAttributeType, default: 0.0),
            attr("category", .stringAttributeType, default: SomniaCategory.other.rawValue),
            attr("confidenceNumber", .doubleAttributeType, optional: true),
            attr("rawLabel", .stringAttributeType, optional: true),
            attr("clipFile", .stringAttributeType, optional: true),
            attr("manualLabel", .stringAttributeType, optional: true),
            eventSession,
        ]

        let model = NSManagedObjectModel()
        model.entities = [session, minute, event]
        return model
    }()

    /// [inMemory] = base temporal (modo demostración de las capturas).
    static func container(inMemory: Bool = false) throws -> NSPersistentContainer {
        let container = NSPersistentContainer(name: "Somnia", managedObjectModel: model)
        if inMemory {
            container.persistentStoreDescriptions.first?.url = URL(fileURLWithPath: "/dev/null")
        }
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        container.viewContext.automaticallyMergesChangesFromParent = true
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return container
    }

    static func fetchSessions(_ context: NSManagedObjectContext, predicate: NSPredicate? = nil) -> [SleepSession] {
        let request = NSFetchRequest<SleepSession>(entityName: "SleepSession")
        request.predicate = predicate
        request.sortDescriptors = [NSSortDescriptor(key: "start", ascending: false)]
        return (try? context.fetch(request)) ?? []
    }
}
