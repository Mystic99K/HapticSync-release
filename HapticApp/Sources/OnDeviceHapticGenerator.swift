import Foundation
import AVFoundation
import Accelerate

final class GenerationCancellation {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

/// Streaming PCM decoding: only a few thousand audio samples are resident.
/// Generated events are cached as a compact, standard AHAP beside the audio.
enum OnDeviceHapticGenerator {
    static func generate(audio: URL, output: URL, cancellation: GenerationCancellation,
                         progress: (Double) -> Void = { _ in }) throws {
        if cancellation.isCancelled { throw Failure.cancelled }
        let asset = AVURLAsset(url: audio)
        guard let track = asset.tracks(withMediaType: .audio).first else { throw Failure.invalidAudio }
        let duration = CMTimeGetSeconds(asset.duration)
        guard duration.isFinite && duration > 0 else { throw Failure.invalidAudio }
        let reader = try AVAssetReader(asset: asset)
        let outputTrack = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        outputTrack.alwaysCopiesSampleData = false
        guard reader.canAdd(outputTrack) else { throw Failure.invalidAudio }
        reader.add(outputTrack)
        guard reader.startReading() else { throw reader.error ?? Failure.invalidAudio }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let processor = try BassStreamAnalyzer()
        var lastProgress = -1.0
        var decodedFrames = 0
        while true {
            let received: Bool = try autoreleasepool {
                guard let sample = outputTrack.copyNextSampleBuffer() else { return false }
                if cancellation.isCancelled { throw Failure.cancelled }
                guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure.invalidAudio }
                let bytes = CMBlockBufferGetDataLength(block)
                guard bytes % MemoryLayout<Float>.size == 0 else { throw Failure.invalidAudio }
                // Bound our PCM copy even if a codec hands back a large block.
                for offset in stride(from: 0, to: bytes, by: 4096 * MemoryLayout<Float>.size) {
                    if cancellation.isCancelled { throw Failure.cancelled }
                    let count = min(4096 * MemoryLayout<Float>.size, bytes-offset)
                    var values = [Float](repeating: 0, count: count / MemoryLayout<Float>.size)
                    let status = values.withUnsafeMutableBytes { destination in
                        CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: count, destination: destination.baseAddress!)
                    }
                    guard status == kCMBlockBufferNoErr else { throw Failure.invalidAudio }
                    processor.append(values)
                    decodedFrames += values.count
                }
                let fraction = min(0.99, Double(decodedFrames) / (duration * 8000))
                if fraction - lastProgress >= 0.01 { progress(fraction); lastProgress = fraction }
                return true
            }
            if !received { break }
        }
        if cancellation.isCancelled { throw Failure.cancelled }
        guard reader.status == .completed else { throw reader.error ?? Failure.invalidAudio }
        // Never silently cache a truncated decode. Small codec padding is normal.
        guard Double(decodedFrames) >= max(1, duration * 8000 - 800) else { throw Failure.invalidAudio }
        let events = processor.finish(duration: min(duration, Double(decodedFrames) / 8000))
        let data = try encode(events)
        if cancellation.isCancelled { throw Failure.cancelled }
        try data.write(to: output, options: .atomic)
        progress(1)
    }

    static func encode(_ events: [HapticEventSpec]) throws -> Data {
        let sorted = events.sorted { $0.time < $1.time }
        let pattern: [[String: Any]] = sorted.map { event in
            var value: [String: Any] = ["Time": event.time, "EventType": event.isTransient ? "HapticTransient" : "HapticContinuous",
                "EventParameters": [["ParameterID": "HapticIntensity", "ParameterValue": event.intensity],
                                    ["ParameterID": "HapticSharpness", "ParameterValue": event.sharpness]]]
            if !event.isTransient { value["EventDuration"] = event.duration }
            return ["Event": value]
        }
        return try JSONSerialization.data(withJSONObject: ["Version": 1,
            "Metadata": ["Generator": "on-device-stream-v1", "PulseMaxHz": 80, "DirectMaxHz": 230,
                "KickEventTimes": sorted.filter { $0.isKick }.map { $0.time },
                "KickEventIndices": sorted.indices.filter { sorted[$0].isKick }], "Pattern": pattern])
    }

    enum Failure: LocalizedError {
        case invalidAudio, cancelled, fft
        var errorDescription: String? {
            switch self {
            case .invalidAudio: return "This audio could not be decoded. Try a WAV, MP3 or M4A file."
            case .cancelled: return "Generation cancelled. No incomplete song was imported."
            case .fft: return "The bass analyzer could not start."
            }
        }
    }
}

final class Spectrum {
    let size: Int
    private let maximumHz: Double
    private let setup: vDSP_DFT_Setup
    private let window: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var outputReal: [Float]
    private var outputImaginary: [Float]
    init(_ size: Int, maximumHz: Double = 650) throws {
        self.size = size
        self.maximumHz = maximumHz
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD) else { throw OnDeviceHapticGenerator.Failure.fft }
        self.setup = setup
        window = (0..<size).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(size))) }
        real = .init(repeating: 0, count: size); imaginary = real; outputReal = real; outputImaginary = real
    }
    deinit { vDSP_DFT_DestroySetup(setup) }
    func power(_ samples: [Float]) -> [Double] {
        for i in 0..<size { real[i] = samples[i] * window[i] }
        vDSP_DFT_Execute(setup, real, imaginary, &outputReal, &outputImaginary)
        let scale = 2 / (Double(size * size) * 0.375)
        return (0...Int(maximumHz * Double(size) / 8000)).map { i in
            let value = Double(outputReal[i]) * Double(outputReal[i]) + Double(outputImaginary[i]) * Double(outputImaginary[i])
            return value * scale * (i == 0 ? 0.5 : 1)
        }
    }
}

struct LoudnessTracker {
    private var history: [Double] = []
    private var cursor = 0
    private var ordered: [Double] = []
    private var reference = 0.025
    mutating func strength(_ energy: Double) -> Double {
        func insertion(_ value: Double) -> Int {
            var lo = 0, hi = ordered.count
            while lo < hi { let mid = (lo+hi)/2; if ordered[mid] < value { lo = mid+1 } else { hi = mid } }
            return lo
        }
        if history.count < 200 { history.append(energy) }
        else {
            ordered.remove(at: insertion(history[cursor]))
            history[cursor] = energy; cursor = (cursor+1)%200
        }
        ordered.insert(energy, at: insertion(energy))
        let sorted = ordered
        let rank = Double(sorted.count - 1) * 0.6
        let i = Int(rank)
        let percentile = sorted[i] + (sorted[min(i + 1, sorted.count - 1)] - sorted[i]) * (rank - Double(i))
        let target = max(0.025, percentile)
        if history.count == 1 { reference = target }
        reference += (1 - exp(-0.02 / (target > reference ? 0.5 : 1))) * (target - reference)
        let floor = max(0.0015, 0.02 * reference)
        let gate = min(1, max(0, (energy - floor) / floor))
        return 0.72 * (1 - exp(-0.8 * pow(max(0, energy) / reference, 0.9))) * gate
    }
}

struct LowPass {
    let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    private var z1 = 0.0, z2 = 0.0
    init(hz: Double) {
        let w = 2 * Double.pi * hz / 8000, c = cos(w), alpha = sin(w) / sqrt(2)
        b0 = (1-c)/2/(1+alpha); b1 = (1-c)/(1+alpha); b2 = b0
        a1 = -2*c/(1+alpha); a2 = (1-alpha)/(1+alpha)
    }
    mutating func next(_ input: Double) -> Double {
        let y = b0 * input + z1
        z1 = b1 * input - a1 * y + z2; z2 = b2 * input - a2 * y
        return y
    }
}

/// Stateful analysis at 8 kHz. FFTs, loudness histories and cycle tracking
/// continue across decoder buffers, avoiding per-chunk gain or phase resets.
final class BassStreamAnalyzer {
    private let spectrum: Spectrum
    private let kickSpectrum: Spectrum
    private var samples = [Float](repeating: 0, count: 2048)
    private var kickSamples = [Float](repeating: 0, count: 512)
    private var sampleRing = SampleRing(capacity: 2048)
    private var kickRing = SampleRing(capacity: 512)
    private var sampleCount = 0
    private var frame = 0, kickFrame = 0
    private var lowTracker = LoudnessTracker(), highTracker = LoudnessTracker()
    private var lowPasses = [LowPass(hz: 80), LowPass(hz: 80), LowPass(hz: 80)]
    private let dcRetention = exp(-2 * Double.pi / 8000)
    private var previousInput = 0.0, previousHigh = 0.0, previousLow = 0.0
    private var crossings: [Double] = []
    private var previousCrossing: Double?
    private var cycleRate = 0.0
    private var inferredPhase = 0.0
    private var kickHistory: [[Double]] = []
    private var priorScore = 0.0, beforeScore = 0.0, lastKick = -1.0
    private var events: [HapticEventSpec] = []
    private var lastPulse = -1.0
    private var lastTexture: Int?
    init() throws {
        spectrum = try Spectrum(2048); kickSpectrum = try Spectrum(512)
        for _ in 0..<1024 { sampleRing.append(0) }
        for _ in 0..<256 { kickRing.append(0) }
    }

    func append(_ input: [Float]) {
        for value in input {
            let x = Double(value.isFinite ? value : 0)
            // DC blocker; initialization avoids a constant offset producing a hit.
            if sampleCount == 0 { previousInput = x }
            let high = x - previousInput + dcRetention * previousHigh
            previousInput = x; previousHigh = high
            var low = high
            for i in lowPasses.indices { low = lowPasses[i].next(low) }
            if previousLow <= 0 && low > 0 {
                let t = (Double(sampleCount - 1) + (-previousLow)/(low - previousLow)) / 8000
                if t >= 0 { crossings.append(t) }
            }
            previousLow = low; sampleCount += 1
            sampleRing.append(Float(high)); kickRing.append(Float(high))
            if sampleCount >= 1024 && (sampleCount-1024)%160 == 0 { sampleRing.copy(into: &samples); analyzeFrame() }
            if sampleCount >= 256 && (sampleCount-256)%40 == 0 { kickRing.copy(into: &kickSamples); analyzeKick() }
        }
    }

    private func analyzeFrame() {
        let time = Double(frame) * 0.02
        let power = spectrum.power(samples)
        let binHz = 8000.0 / 2048
        var lowPower = 0.0, highPower = 0.0, highWeighted = 0.0
        for i in power.indices {
            let hz = Double(i) * binHz
            if hz < 80 { lowPower += power[i] }
            else if hz <= 230 { highPower += power[i]; highWeighted += power[i] * hz }
        }
        // Require second AND third harmonic peaks, rejecting a single treble tone.
        var peaks = [Double](repeating: 0, count: power.count)
        for i in power.indices {
            let neighborhood = Array(power[max(0,i-4)...min(power.count-1,i+4)]).sorted()
            peaks[i] = max(0, power[i] - 2 * neighborhood[neighborhood.count/2])
        }
        func peak(_ hz: Double) -> Double {
            let bin = Int((hz / binHz).rounded())
            return peaks[max(0,bin-1)...min(peaks.count-1,bin+1)].max() ?? 0
        }
        var evidence = 0.0, fundamental = 0.0
        for hz in stride(from: 30.0, through: 150.0, by: 2) {
            let base = 2 * sqrt(peak(hz * 2) * peak(hz * 3))
            let score = base + min(base * 0.25, peak(hz * 4))
            if score > evidence { evidence = score; fundamental = hz }
        }
        let inferred = fundamental < 80 && evidence > max(0.00002, max(lowPower * 1.5, (lowPower + highPower) * 0.35))
        if fundamental < 80 { lowPower = max(lowPower, evidence) }
        else { highPower = max(highPower, evidence) }
        let lowStrength = lowTracker.strength(sqrt(lowPower))
        var highStrength = highTracker.strength(sqrt(highPower))
        let ready = crossings.prefix { $0 < time + 0.02 }
        let pulseTimes = Array(ready)
        crossings.removeFirst(pulseTimes.count)
        var pulses: [Double] = []
        for t in pulseTimes {
            if let previous = previousCrossing { cycleRate = 1 / max(0.000001, t - previous) }
            previousCrossing = t
            if cycleRate >= 0.8 && cycleRate <= 80.5 { pulses.append(t) }
        }
        if inferred && fundamental < 80 {
            let start = inferredPhase
            inferredPhase += fundamental * 0.02
            pulses = []
            if Int(inferredPhase) > Int(start) {
                for cycle in (Int(start)+1)...Int(inferredPhase) { pulses.append(time + (Double(cycle)-start)/fundamental) }
            }
        } else { inferredPhase = 0 }
        if lowStrength > 0.005 && (cycleRate <= 80.5 || inferred) {
            highStrength *= 1 - 0.4 * lowStrength / 0.72
            for t in pulses where t - lastPulse >= 1 / 84.0 {
                events.append(.init(time: t, duration: 0, intensity: lowStrength, sharpness: 0, isTransient: true))
                lastPulse = t
            }
        }
        if highStrength > 0.005 {
            let centroid = highWeighted / max(highPower, 1e-12)
            let sharpness = min(1, max(0, (centroid - 80) / 150))
            if let index = lastTexture,
               abs(events[index].time + events[index].duration - time) < 0.00001,
               events[index].duration < 0.48,
               abs(events[index].intensity - highStrength) < 0.005,
               abs(events[index].sharpness - sharpness) < 0.01 {
                events[index].duration += 0.02
            } else {
                lastTexture = events.count
                events.append(.init(time: time, duration: 0.02, intensity: highStrength, sharpness: sharpness, isTransient: false))
            }
        }
        frame += 1
    }

    private func analyzeKick() {
        let p = kickSpectrum.power(kickSamples)
        let low = (2...11).map { sqrt(max(0,p[$0])) }
        let neighborhood = low.indices.map { i in low[max(0,i-1)...min(low.count-1,i+1)].max()! }
        var reference = neighborhood
        if kickHistory.count >= 4 {
            reference = [Double](repeating: 0, count: low.count)
            for row in kickHistory.prefix(kickHistory.count-3).suffix(25) {
                for i in reference.indices { reference[i] = max(reference[i], row[i]) }
            }
        }
        let novelty = sqrt(zip(low,reference).reduce(0) { $0 + pow(max(0,$1.0-$1.1),2) })
        let baseline = sqrt(reference.reduce(0) { $0 + $1*$1 })
        let score = novelty >= 0.008 ? novelty / max(baseline,0.015) : 0
        let time = Double(kickFrame-1) * 0.005
        if priorScore > 0.25 && priorScore > beforeScore && priorScore >= score && time-lastKick >= 0.12 && time >= 0 {
            events.append(.init(time: time, duration: 0, intensity: 0.45 + 0.5 * (1-exp(-priorScore/1.5)), sharpness: 0.1, isTransient: true, isKick: true))
            lastKick = time
        }
        beforeScore = priorScore; priorScore = score
        kickHistory.append(neighborhood)
        if kickHistory.count > 29 { kickHistory.removeFirst() }
        kickFrame += 1
    }

    var stableTime: Double { max(0, Double(frame) * 0.02 - 0.6) }
    func drain(before time: Double) -> [HapticEventSpec] {
        let output = events.filter { $0.time < time }.sorted { $0.time < $1.time }
        events.removeAll { $0.time < time }
        lastTexture = nil
        return output
    }

    func finish(duration: Double) -> [HapticEventSpec] {
        // Flush centered FFT windows without retaining the entire decoded song.
        append([Float](repeating: 0, count: 1024))
        return events.filter { $0.time < duration }.map { event in
            var e = event
            if !e.isTransient { e.duration = min(e.duration, duration-e.time) }
            return e
        }.sorted { $0.time < $1.time }
    }
}
