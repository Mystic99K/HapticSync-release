import Foundation
import AVFoundation

@main struct PhoneGenerationTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func analyze(_ values: [Float], block: Int = 4096) throws -> [HapticEventSpec] {
        let analyzer = try BassStreamAnalyzer()
        for start in stride(from: 0, to: values.count, by: block) { analyzer.append(Array(values[start..<min(values.count,start+block)])) }
        return analyzer.finish(duration: Double(values.count)/8000)
    }
    static func tone(_ hz: Double, amplitude: Double = 0.08, seconds: Int = 6) -> [Float] {
        (0..<seconds*8000).map { Float(amplitude * sin(2 * .pi * hz * Double($0)/8000)) }
    }
    static func main() throws {
        setbuf(stdout, nil)
        for hz in [1.0,5,20,40,70] {
            let events = try analyze(tone(hz)).filter { $0.time > 2 && $0.time < 5 && !$0.isKick }
            let taps = events.filter { $0.isTransient }
            print("frequency",hz,"taps",taps.count)
            check(abs(Double(taps.count) - 3*hz) < 4, "Lost low-frequency cadence at \(hz)")
            check(!events.contains { !$0.isTransient && $0.intensity > 0.05 }, "Low tone leaked into upper bed")
        }
        for hz in [100.0,160,220] {
            let events = try analyze(tone(hz)).filter { $0.time > 2 && $0.time < 5 && !$0.isKick }
            check(events.contains { !$0.isTransient && $0.intensity > 0.2 }, "Missing upper-band texture")
            check(!events.contains { $0.isTransient }, "Upper tone became thuds")
        }
        for values in [tone(300),tone(500),[Float](repeating:0,count:48000),[Float](repeating:0.1,count:48000)] {
            let rejected = try analyze(values).filter { $0.time > 2 && $0.time < 5 }
            check(rejected.isEmpty, "Silence/DC/out-of-band vibration")
        }
        let low = tone(40)
        let upper = tone(160,amplitude:0.5)
        let mixed = zip(low,upper).map(+)
        let events = try analyze(mixed)
        let ref = try analyze(low).filter { $0.isTransient && !$0.isKick && $0.time > 2 && $0.time < 5 }
        let taps = events.filter { $0.isTransient && !$0.isKick && $0.time > 2 && $0.time < 5 }
        check(taps.count > 110, "Upper band masked thuds")
        check(abs(taps.map { $0.intensity }.reduce(0,+)/Double(taps.count) - ref.map { $0.intensity }.reduce(0,+)/Double(ref.count)) < 0.03,"Upper band changed low loudness")
        let differentlyBlocked = try analyze(mixed,block:137)
        check(events.count == differentlyBlocked.count, "Decoder buffer size changed events")
        for (a,b) in zip(events,differentlyBlocked) { check(a.time == b.time && a.intensity == b.intensity,"Analysis state reset across buffers") }
        let harmonic = zip(tone(120),tone(180)).map(+)
        let inferred = try analyze(harmonic)
        check(inferred.contains { $0.isTransient && !$0.isKick && $0.time > 2 },"Missing fundamental inference failed")
        var drums = tone(100,amplitude:0.05,seconds:8)
        for onset in 1...6 {
            for i in 0..<3200 {
                let t = Double(i)/8000
                drums[onset*8000+i] += Float(0.3*(1-exp(-t/0.002))*exp(-t/0.09)*sin(2 * .pi * (48*t+85*0.025*(1-exp(-t/0.025)))))
            }
        }
        let kicks = try analyze(drums).filter { $0.isKick && $0.time > 0.5 }
        print("kick times",kicks.map { $0.time })
        check(kicks.count == 6,"Kick detection missed or duplicated attacks")
        for (i,kick) in kicks.enumerated() { check(abs(kick.time-Double(i+1)) < 0.04,"Kick timing drifted") }
        // Exercise actual file decoding, resampling, writing and cancellation.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneGeneration-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let audio = root.appendingPathComponent("test.wav"), output = root.appendingPathComponent("test.ahap")
        let format = AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:48000*3)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { for c in 0..<2 { buffer.floatChannelData![c][i] = Float(0.1*sin(2 * .pi * 60*Double(i)/48000)) } }
        print("Writing stereo fixture")
        do { let file = try AVAudioFile(forWriting:audio,settings:format.settings); try file.write(from:buffer) }
        print("Generating from stereo file")
        var progress: [Double] = []
        try OnDeviceHapticGenerator.generate(audio:audio,output:output,cancellation:GenerationCancellation()) { progress.append($0) }
        let generated = try HapticEnvelopeSource(data:Data(contentsOf:output))
        check(generated.events.count > 100,"File generation produced no haptics")
        check(progress.last == 1 && progress == progress.sorted(),"Progress must be monotonic")
        let cacheRoot=root.appendingPathComponent("lab-cache")
        var published:[Double]=[], store:HapticEventStore?
        try LabGenerationService.prepare(audio:audio,companion:nil,detector:.experimental,duration:3,cancellation:GenerationCancellation(),cacheRoot:cacheRoot,ready:{ value,hit in
            check(!hit && !value.isComplete,"First generation unexpectedly cached")
            store=value
        },progress:{ time,_ in published.append(time) })
        check(store?.isComplete == true && published.last == 3 && published == published.sorted(),"Progressive generation did not complete monotonically")
        check(published.contains { $0 < 3 },"No page published before completion")
        try LabGenerationService.prepare(audio:audio,companion:nil,detector:.experimental,duration:3,cancellation:GenerationCancellation(),cacheRoot:cacheRoot,ready:{ _,hit in check(hit,"Completed cache not reused") },progress:{ _,_ in })
        let cancel=GenerationCancellation()
        do {
            try LabGenerationService.prepare(audio:audio,companion:nil,detector:.baseline,duration:3,cancellation:cancel,cacheRoot:cacheRoot,ready:{ _,_ in },progress:{ _,_ in cancel.cancel() })
            preconditionFailure("Progressive cancellation succeeded")
        } catch OnDeviceHapticGenerator.Failure.cancelled {}
        let entries=try FileManager.default.contentsOfDirectory(at:cacheRoot,includingPropertiesForKeys:nil)
        check(!entries.contains { $0.lastPathComponent.hasPrefix("partial-") },"Cancelled job left temporary cache")
        let original = try Data(contentsOf:output)
        let cancelled = GenerationCancellation(); cancelled.cancel()
        do { try OnDeviceHapticGenerator.generate(audio:audio,output:output,cancellation:cancelled); preconditionFailure("Cancelled generation succeeded") }
        catch OnDeviceHapticGenerator.Failure.cancelled {}
        let after = try Data(contentsOf:output)
        check(after == original,"Cancellation damaged an existing cache")
        print("PASS: streaming cadence, multiband dynamics, harmonic inference, kicks, buffer invariance, stereo resampling, cache and cancellation")
    }
}
