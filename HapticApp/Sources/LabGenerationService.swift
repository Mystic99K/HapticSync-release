import Foundation
import AVFoundation

/// A generation job publishes immutable disk pages while analysis proceeds.
/// A cancelled job never replaces the completed, content-addressed cache.
enum LabGenerationService {
    static func prepare(audio: URL, companion: URL?, detector: LabDetector,
                        duration: Double, cancellation: GenerationCancellation, cacheRoot: URL? = nil,
                        ready: (HapticEventStore, Bool) -> Void,
                        progress: (Double, Double) -> Void) throws {
        let began = Date()
        let companion = detector == .baseline ? companion : nil
        let identity = try HapticEventStore.identity(audio:audio,companion:companion,detector:detector,cancellation:cancellation)
        let root = cacheRoot ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("HapticLabCache")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let destination = root.appendingPathComponent(identity)
        if let cached = try? HapticEventStore(existing:destination,identity:identity) {
            ready(cached,true); progress(duration,Date().timeIntervalSince(began)); return
        }
        let store = try HapticEventStore(folder:root.appendingPathComponent("partial-"+UUID().uuidString),identity:identity,duration:duration)
        ready(store,false)
        do {
            if let companion = companion {
                let source = try HapticEnvelopeSource(data:Data(contentsOf:companion))
                let events = (source.events+source.kickEvents).sorted { $0.time < $1.time }
                var position = 0
                for start in stride(from:0.0,to:duration,by:2) {
                    if cancellation.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                    let end = min(duration,start+2)
                    let first = position
                    while position < events.count && events[position].time < end { position += 1 }
                    try store.append(Array(events[first..<position]),through:end)
                    progress(end,Date().timeIntervalSince(began))
                }
            } else {
                let baseline = detector == .baseline ? try BassStreamAnalyzer() : nil
                let experiment = detector == .experimental ? try ExperimentalBassAnalyzer() : nil
                var published = 0.0
                try decode(audio:audio,cancellation:cancellation) { samples in
                    baseline?.append(samples); experiment?.append(samples)
                    let stable = baseline?.stableTime ?? experiment!.stableTime
                    let end = floor(stable/2)*2
                    if end >= published+2 {
                        let events = baseline?.drain(before:end) ?? experiment!.drain(before:end)
                        try store.append(events,through:end)
                        published = end
                        progress(end,Date().timeIntervalSince(began))
                    }
                }
                let tail = baseline?.finish(duration:duration) ?? experiment!.finish(duration:duration)
                try store.append(tail,through:duration)
            }
            if cancellation.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
            try store.finish(at:destination)
            progress(duration,Date().timeIntervalSince(began))
        } catch { store.discardIncomplete(); throw error }
    }

    static func decode(audio: URL, cancellation: GenerationCancellation, samples: ([Float]) throws -> Void) throws {
        let asset = AVURLAsset(url:audio)
        guard let track = asset.tracks(withMediaType:.audio).first else { throw OnDeviceHapticGenerator.Failure.invalidAudio }
        let reader = try AVAssetReader(asset:asset)
        let output = AVAssetReaderTrackOutput(track:track,outputSettings:[
            AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:8000, AVNumberOfChannelsKey:1,
            AVLinearPCMBitDepthKey:32, AVLinearPCMIsFloatKey:true,
            AVLinearPCMIsBigEndianKey:false, AVLinearPCMIsNonInterleaved:false])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw OnDeviceHapticGenerator.Failure.invalidAudio }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? OnDeviceHapticGenerator.Failure.invalidAudio }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var frames = 0
        while true {
            let found: Bool = try autoreleasepool {
                if cancellation.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                guard let buffer = output.copyNextSampleBuffer() else { return false }
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { throw OnDeviceHapticGenerator.Failure.invalidAudio }
                let bytes = CMBlockBufferGetDataLength(block)
                guard bytes%4 == 0 else { throw OnDeviceHapticGenerator.Failure.invalidAudio }
                for offset in stride(from:0,to:bytes,by:16384) {
                    if cancellation.isCancelled { throw OnDeviceHapticGenerator.Failure.cancelled }
                    let count = min(16384,bytes-offset)
                    var values = [Float](repeating:0,count:count/4)
                    let result = values.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block,atOffset:offset,dataLength:count,destination:$0.baseAddress!) }
                    guard result == kCMBlockBufferNoErr else { throw OnDeviceHapticGenerator.Failure.invalidAudio }
                    try samples(values); frames += values.count
                }
                return true
            }
            if !found { break }
        }
        guard reader.status == .completed else { throw reader.error ?? OnDeviceHapticGenerator.Failure.invalidAudio }
        let expected = CMTimeGetSeconds(asset.duration)*8000
        guard expected.isFinite && Double(frames) >= max(1,expected-800) else { throw OnDeviceHapticGenerator.Failure.invalidAudio }
    }
}
