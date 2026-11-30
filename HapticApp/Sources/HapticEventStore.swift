import Foundation
import CryptoKit

protocol HapticWindowSource: AnyObject {
    var availableUntil: Double { get }
    var isComplete: Bool { get }
    func window(from: Double, to: Double) throws -> HapticEnvelopeSource
}
final class MemoryHapticSource: HapticWindowSource {
    let source: HapticEnvelopeSource
    let availableUntil: Double
    var isComplete: Bool { true }
    init(_ source: HapticEnvelopeSource, duration: Double) { self.source = source; availableUntil = duration }
    func window(from: Double, to: Double) throws -> HapticEnvelopeSource { source }
}

/// Small binary event pages plus a compact index. Playback opens only pages
/// intersecting its lookahead; full AHAP JSON is decoded only during conversion.
final class HapticEventStore: HapticWindowSource {
    struct Page: Codable { let start: Double; let end: Double; let name: String }
    struct Index: Codable {
        var version = 1
        var identity: String
        var duration: Double
        var complete = false
        var available = 0.0
        var pages: [Page] = []
    }
    private let lock = NSLock()
    private var folder: URL
    private var index: Index
    private var cached: [String: [HapticEventSpec]] = [:]
    private var cacheOrder: [String] = []
    var availableUntil: Double { lock.lock(); defer { lock.unlock() }; return index.available }
    var isComplete: Bool { lock.lock(); defer { lock.unlock() }; return index.complete }
    var byteCount: Int64 {
        lock.lock(); defer { lock.unlock() }
        let files = (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
    }
    init(folder: URL, identity: String, duration: Double) throws {
        self.folder = folder
        index = Index(identity:identity,duration:duration)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    }
    init(existing folder: URL, identity: String) throws {
        self.folder = folder
        index = try JSONDecoder().decode(Index.self,from:Data(contentsOf:folder.appendingPathComponent("index.json")))
        guard index.version == 1 && index.identity == identity && index.complete,
              index.pages.allSatisfy({ FileManager.default.fileExists(atPath:folder.appendingPathComponent($0.name).path) }) else { throw StoreError.invalid }
    }
    func append(_ events: [HapticEventSpec], through: Double) throws {
        lock.lock(); defer { lock.unlock() }
        // Caller drains chronologically, but continuous events can overlap a
        // page boundary. The index includes their entire lifetime.
        if !events.isEmpty {
            let sorted = events.sorted { $0.time < $1.time }
            let name = String(format:"%06d.events",index.pages.count)
            let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
            try encoder.encode(sorted).write(to:folder.appendingPathComponent(name),options:.atomic)
            index.pages.append(.init(start:sorted[0].time,
                end:sorted.map { $0.time + max($0.duration,0.22) }.max()!,name:name))
        }
        index.available = max(index.available,min(through,index.duration))
    }
    func finish(at destination: URL) throws {
        lock.lock(); defer { lock.unlock() }
        var committed=false
        defer { if !committed { index.complete=false } }
        index.complete = true; index.available = index.duration
        try JSONEncoder().encode(index).write(to:folder.appendingPathComponent("index.json"),options:.atomic)
        let fm = FileManager.default
        if fm.fileExists(atPath:destination.path) {
            // An independently completed copy with the same content key is
            // equivalent; never replace a cache being used by another player.
            if (try? HapticEventStore(existing:destination,identity:index.identity)) != nil {
                try fm.removeItem(at:folder); folder = destination; committed=true; return
            }
            try fm.removeItem(at:destination)
        }
        try fm.moveItem(at:folder,to:destination); folder = destination; committed=true
    }
    func discardIncomplete() {
        lock.lock(); defer { lock.unlock() }
        if !index.complete { try? FileManager.default.removeItem(at:folder) }
    }
    func window(from: Double, to: Double) throws -> HapticEnvelopeSource {
        lock.lock(); defer { lock.unlock() }
        // Context preserves cycle-period inference and slow envelopes on seeks.
        let start = max(0,from-1.5), end = to+1.5
        let matching = index.pages.filter { $0.end >= start && $0.start <= end }
        var events: [HapticEventSpec] = []
        for page in matching {
            let values: [HapticEventSpec]
            if let hit = cached[page.name] { values = hit }
            else {
                values = try PropertyListDecoder().decode([HapticEventSpec].self,from:Data(contentsOf:folder.appendingPathComponent(page.name)))
                cached[page.name] = values; cacheOrder.append(page.name)
                while cacheOrder.count > 8 { cached.removeValue(forKey:cacheOrder.removeFirst()) }
            }
            events += values.filter { $0.time + max(0.22,$0.duration) >= start && $0.time <= end }
        }
        return HapticEnvelopeSource(events:events)
    }
    func exportAHAP(to url: URL) throws {
        lock.lock()
        let snapshot=index, directory=folder
        lock.unlock()
        guard snapshot.complete else { throw StoreError.incomplete }
        var events: [HapticEventSpec] = []
        for page in snapshot.pages {
            events += try PropertyListDecoder().decode([HapticEventSpec].self,from:Data(contentsOf:directory.appendingPathComponent(page.name)))
        }
        try OnDeviceHapticGenerator.encode(events).write(to:url,options:.atomic)
    }
    static func identity(audio: URL, companion: URL?, detector: LabDetector, cancellation: GenerationCancellation) throws -> String {
        var hash = SHA256()
        for file in [audio,companion].compactMap({ $0 }) {
            let handle = try FileHandle(forReadingFrom:file); defer { try? handle.close() }
            while true {
                if cancellation.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                let block = try handle.read(upToCount:1024*1024) ?? Data()
                if block.isEmpty { break }; hash.update(data:block)
            }
        }
        hash.update(data:Data(("event-store-v1-"+detector.version).utf8))
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }
    enum StoreError: LocalizedError {
        case invalid, incomplete
        var errorDescription: String? { self == .invalid ? "The haptic cache is invalid and must be rebuilt." : "Wait for generation to finish before exporting." }
    }
}
