import Foundation
import AVFoundation
import Combine
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

struct TrackItem: Identifiable, Hashable {
    let id: String
    var name: String
    let audioURL: URL
    let hapticURL: URL?
    let bundled: Bool
}

final class TrackLibrary: ObservableObject {
    @Published private(set) var tracks: [TrackItem] = []
    @Published private(set) var busy = false
    @Published var error: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var operation = "Updating library…"
    private var cancellation = GenerationCancellation()
    #if canImport(UIKit)
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    func cancelWork() { cancellation.cancel() }
    private func beginWork(_ name: String) -> GenerationCancellation {
        busy = true; error = nil; progress = 0; operation = name
        cancellation = GenerationCancellation()
        #if canImport(UIKit)
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Prepare haptics") { [weak self] in
            self?.cancellation.cancel()
            self?.endBackgroundWork()
        }
        #endif
        return cancellation
    }
    private func endBackgroundWork() {
        #if canImport(UIKit)
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        #endif
    }
    private func finishWork() { busy = false; endBackgroundWork() }
    private func generatedURL(for id: String) -> URL {
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return documents.appendingPathComponent("GeneratedHaptics").appendingPathComponent(key + ".ahap")
    }

    private struct Catalog: Codable {
        var names: [String: String] = [:]
        var hidden: Set<String> = []
    }
    private let documents: URL
    private let bundledURLs: [URL]
    private let queue = DispatchQueue(label: "HapticSync.library", qos: .userInitiated)
    private var catalog: Catalog
    private var catalogURL: URL { documents.appendingPathComponent("library.json") }
    private static let audioExtensions = ["mp3", "wav", "m4a", "aif", "aiff", "caf"]

    init(documents: URL? = nil, bundledURLs: [URL]? = nil) {
        self.documents = documents ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.bundledURLs = bundledURLs ?? Self.audioExtensions.flatMap {
            Bundle.main.urls(forResourcesWithExtension: $0, subdirectory: nil) ?? []
        }
        let url = self.documents.appendingPathComponent("library.json")
        catalog = (try? JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))) ?? Catalog()
        reload()
    }

    private func save(_ next: Catalog) throws {
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: catalogURL, options: .atomic)
        catalog = next
    }

    func reload() {
        let fm = FileManager.default
        let rootFiles = (try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []
        let imports = documents.appendingPathComponent("Imported", isDirectory: true)
        let folders = (try? fm.contentsOfDirectory(at: imports, includingPropertiesForKeys: nil)) ?? []
        let local = rootFiles + folders.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        var seen = Set<String>()
        tracks = (bundledURLs.sorted { $0.path < $1.path }.map { ($0, true) } + local.map { ($0, false) }).compactMap { url, bundled in
            guard Self.audioExtensions.contains(url.pathExtension.lowercased()) else { return nil }
            let base = url.deletingPathExtension().lastPathComponent
            let id = bundled ? "bundle_\(base)" : "local_\(url.path.replacingOccurrences(of: documents.path + "/", with: ""))"
            guard seen.insert(id).inserted, !catalog.hidden.contains(id) else { return nil }
            let parent = url.deletingLastPathComponent()
            let haptic = ([base + "_haptic.ahap", base + ".ahap"].map { parent.appendingPathComponent($0) } + [generatedURL(for: id)]).first { fm.fileExists(atPath: $0.path) }
            return TrackItem(id: id, name: catalog.names[id] ?? base.replacingOccurrences(of: "_", with: " "),
                             audioURL: url, hapticURL: haptic, bundled: bundled)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func rename(_ track: TrackItem, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryError.message("Enter a song name.") }
        var next = catalog
        next.names[track.id] = name
        try save(next)
        reload()
    }

    func delete(_ track: TrackItem) throws {
        if track.bundled {
            var next = catalog
            next.hidden.insert(track.id)
            try save(next)
        } else {
            // Stage the complete pair before deletion; rollback if either move fails.
            let fm = FileManager.default
            let trash = documents.appendingPathComponent(".delete-" + UUID().uuidString)
            try fm.createDirectory(at: trash, withIntermediateDirectories: true)
            var moved: [(URL, URL)] = []
            do {
                let sharedHaptic = tracks.contains { $0.id != track.id && $0.hapticURL != nil && $0.hapticURL == track.hapticURL }
                for source in [track.audioURL, sharedHaptic ? nil : track.hapticURL].compactMap({ $0 }) {
                    let target = trash.appendingPathComponent(source.lastPathComponent)
                    try fm.moveItem(at: source, to: target)
                    moved.append((source, target))
                }
            } catch {
                for (source, target) in moved.reversed() { try? fm.moveItem(at: target, to: source) }
                try? fm.removeItem(at: trash)
                throw error
            }
            try? fm.removeItem(at: trash)
        }
        reload()
    }

    func restoreBundled() throws {
        var next = catalog
        next.hidden = []
        try save(next)
        reload()
    }

    /// Files picker copies security-scoped inputs before releasing access.
    /// Pair import is transactional; same-named songs live in separate UUID folders.
    func importFiles(_ urls: [URL], completion: @escaping () -> Void) {
        guard !busy else { return }
        let token = beginWork("Importing songs…")
        queue.async {
            let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }
            var failure: Error?
            let fm = FileManager.default
            let staging = self.documents.appendingPathComponent(".import-" + UUID().uuidString)
            var committed: [URL] = []
            do {
                let audios = urls.filter { Self.audioExtensions.contains($0.pathExtension.lowercased()) }
                let haptics = urls.filter { $0.pathExtension.lowercased() == "ahap" }
                guard !audios.isEmpty else { throw LibraryError.message("Select audio and its matching AHAP together. Audio alone can also be imported.") }
                guard urls.count == audios.count + haptics.count else { throw LibraryError.message("Choose supported audio files and AHAP files only.") }
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)
                var used = Set<URL>()
                for (audioIndex, audio) in audios.enumerated() {
                    if token.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                    let base = audio.deletingPathExtension().lastPathComponent
                    let matches = haptics.filter { [base, base + "_haptic"].contains($0.deletingPathExtension().lastPathComponent) }
                    guard matches.count <= 1 else { throw LibraryError.message("More than one AHAP matches \(base). Select one matching pattern.") }
                    let folder = staging.appendingPathComponent(UUID().uuidString)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    let copiedAudio = folder.appendingPathComponent(base + "." + audio.pathExtension.lowercased())
                    try fm.copyItem(at: audio, to: copiedAudio)
                    let probe = try AVAudioPlayer(contentsOf: copiedAudio)
                    guard probe.duration > 0 else { throw LibraryError.message("The audio file is empty.") }
                    if let haptic = matches.first {
                        _ = try HapticEnvelopeSource(data: Data(contentsOf: haptic))
                        try fm.copyItem(at: haptic, to: folder.appendingPathComponent(base + "_haptic.ahap"))
                        used.insert(haptic)
                    }
                    DispatchQueue.main.async { self.progress=Double(audioIndex+1)/Double(audios.count) }
                }
                guard used.count == haptics.count else { throw LibraryError.message("An AHAP has no matching audio. Use Song.mp3 with Song_haptic.ahap or Song.ahap.") }
                if token.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                let imports = self.documents.appendingPathComponent("Imported", isDirectory: true)
                try fm.createDirectory(at: imports, withIntermediateDirectories: true)
                for folder in try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
                    let target = imports.appendingPathComponent(folder.lastPathComponent)
                    try fm.moveItem(at: folder, to: target)
                    committed.append(target)
                }
            } catch {
                failure = error
                committed.forEach { try? fm.removeItem(at: $0) }
            }
            try? fm.removeItem(at: staging)
            let message = failure?.localizedDescription
            DispatchQueue.main.async {
                self.finishWork()
                self.error = message
                self.reload()
                completion()
            }
        }
    }

    /// Existing audio-only tracks get a persistent cache, including bundled audio.
    func generateHaptics(for track: TrackItem) {
        guard !busy, track.hapticURL == nil else { return }
        let token = beginWork("Generating haptics · \(track.name)")
        let output = generatedURL(for: track.id)
        queue.async {
            do {
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try OnDeviceHapticGenerator.generate(audio: track.audioURL, output: output, cancellation: token) { fraction in
                    DispatchQueue.main.async { self.progress = fraction }
                }
                DispatchQueue.main.async { self.finishWork(); self.reload() }
            } catch {
                DispatchQueue.main.async { self.finishWork(); self.error = error.localizedDescription }
            }
        }
    }

    func export(_ track: TrackItem, completion: @escaping ([URL]) -> Void) {
        guard !busy else { return }
        let token = beginWork("Preparing export…")
        queue.async {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Export-" + UUID().uuidString)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let safe = track.name.components(separatedBy: CharacterSet(charactersIn: "/\\:\n\r")).joined(separator: "-")
                let base = String(safe.prefix(120))
                var output: [URL] = []
                for source in [track.audioURL, track.hapticURL].compactMap({ $0 }) {
                    if token.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                    let filename = base + (source.pathExtension.lowercased() == "ahap" ? "_haptic.ahap" : "." + source.pathExtension)
                    let target = folder.appendingPathComponent(filename)
                    try FileManager.default.copyItem(at: source, to: target)
                    output.append(target)
                }
                if token.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                DispatchQueue.main.async { self.finishWork(); completion(output) }
            } catch {
                try? FileManager.default.removeItem(at: folder)
                DispatchQueue.main.async { self.finishWork(); self.error = error.localizedDescription }
            }
        }
    }

    enum LibraryError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
    }
}
