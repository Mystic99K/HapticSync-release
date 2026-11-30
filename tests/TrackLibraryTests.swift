import Foundation
import AVFoundation

@main struct TrackLibraryTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(),message) }
    static func wait(_ test: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !test() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        check(test(),"Library operation timed out")
    }
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("LibraryTests-" + UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let docs = root.appendingPathComponent("Documents")
        let input = root.appendingPathComponent("Input")
        try fm.createDirectory(at:input,withIntermediateDirectories:true)
        try fm.createDirectory(at:docs,withIntermediateDirectories:true)
        let audio = input.appendingPathComponent("Song.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate:8000,channels:1)!
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:8000)!
        buffer.frameLength = 8000
        for i in 0..<8000 { buffer.floatChannelData![0][i] = Float(sin(Double(i)*2*Double.pi*60/8000)*0.1) }
        do { let file = try AVAudioFile(forWriting:audio,settings:format.settings); try file.write(from:buffer) }
        let haptic = input.appendingPathComponent("Song_haptic.ahap")
        try Data("{\"Version\":1,\"Pattern\":[]}".utf8).write(to:haptic)
        let library = TrackLibrary(documents:docs,bundledURLs:[audio])
        check(library.tracks.count == 1,"Bundled song missing")
        let bundle = library.tracks[0]
        try library.rename(bundle,to:"New title")
        let reloaded = TrackLibrary(documents:docs,bundledURLs:[audio])
        check(reloaded.tracks[0].name == "New title","Rename must persist")
        try library.delete(bundle)
        check(library.tracks.isEmpty && fm.fileExists(atPath:audio.path),"Bundled deletion must not alter bundle files")
        try library.restoreBundled()
        check(library.tracks.count == 1,"Restore failed")
        for _ in 0..<2 {
            var done = false
            library.importFiles([audio,haptic]) { done = true }
            wait { done }
            check(library.error == nil,"Valid pair import failed")
        }
        check(library.tracks.count == 3,"Same-named imports must coexist")
        let imported = library.tracks.filter { !$0.bundled }
        check(imported[0].audioURL != imported[1].audioURL && imported.allSatisfy { $0.hapticURL != nil },"Import pairing/collision failure")
        try library.rename(imported[0],to:"A / new title")
        let renamed = library.tracks.first { $0.id == imported[0].id }!
        var exported: [URL]? = nil
        library.export(renamed) { exported = $0 }
        wait { exported != nil || library.error != nil }
        check(exported?.count == 2,"Export must include audio and haptics")
        check(exported![0].deletingPathExtension().lastPathComponent + "_haptic" == exported![1].deletingPathExtension().lastPathComponent,"Export rename broke pairing")
        let exportedData = try Data(contentsOf:exported![0])
        let originalData = try Data(contentsOf:audio)
        check(exportedData == originalData,"Export altered audio")
        try? fm.removeItem(at:exported![0].deletingLastPathComponent())
        try library.delete(renamed)
        check(!fm.fileExists(atPath:renamed.audioURL.path) && !fm.fileExists(atPath:renamed.hapticURL!.path),"Imported files were not deleted")
        check(fm.fileExists(atPath:imported[1].audioURL.path),"Deleting one import damaged its duplicate")
        let bad = input.appendingPathComponent("Bad.ahap")
        try Data("invalid".utf8).write(to:bad)
        let before = library.tracks.count
        var done = false
        library.importFiles([audio,bad]) { done = true }
        wait { done }
        check(library.error != nil && library.tracks.count == before,"Unmatched/invalid AHAP must fail without partial imports")
        try Data("invalid".utf8).write(to:haptic)
        done = false
        library.importFiles([audio,haptic]) { done = true }
        wait { done }
        check(library.error != nil && library.tracks.count == before,"Malformed paired AHAP must roll back")
        done = false
        library.importFiles([audio]) { done = true }
        wait { done }
        check(library.error == nil,"Audio-only import failed")
        let generatedTrack = library.tracks.first { !$0.bundled && $0.id != imported[1].id }!
        check(generatedTrack.hapticURL == nil,"Import should defer generation until playback")
        let regeneratedLibrary = TrackLibrary(documents:docs,bundledURLs:[audio])
        check(regeneratedLibrary.tracks.contains { $0.id == generatedTrack.id }, "Audio import did not survive reload")
        let beforeCancel = library.tracks.count
        done = false
        library.importFiles([audio]) { done = true }
        library.cancelWork()
        wait { done }
        check(library.error != nil && library.tracks.count == beforeCancel, "Cancelled import left a partial song")
        // A bundled audio-only song can use a writable generated cache.
        try fm.removeItem(at:haptic)
        library.reload()
        let audioOnlyBundle = library.tracks.first { $0.bundled }!
        check(audioOnlyBundle.hapticURL == nil,"Fixture should be audio-only")
        library.generateHaptics(for:audioOnlyBundle)
        wait { !library.busy }
        check(library.error == nil && library.tracks.first { $0.bundled }!.hapticURL != nil, "Bundled audio-only generation failed")
        let cached = library.tracks.first { $0.bundled }!.hapticURL!
        library.generateHaptics(for: library.tracks.first { $0.bundled }!)
        check(!library.busy && cached == library.tracks.first { $0.bundled }!.hapticURL!, "Existing cache should be reused")
        print("PASS: persistent rename, bundle removal/restore, paired imports, duplicate names, export, imported deletion and malformed import rollback")
    }
}
