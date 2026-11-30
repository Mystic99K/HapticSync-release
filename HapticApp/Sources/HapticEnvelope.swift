import Foundation

enum HapticWaveform: String, CaseIterable, Identifiable {
    case thuds = "Thuds"
    var id: String { rawValue }
    var points: [EnvelopePoint] {
        [.init(time: 0, value: 0), .init(time: 0.06, value: 0.35),
         .init(time: 0.16, value: 1), .init(time: 0.35, value: 0.95),
         .init(time: 0.60, value: 0.6), .init(time: 0.82, value: 0.2),
         .init(time: 1, value: 0)]
    }
}

/// Playback-only calibration: cached analysis and event timing stay intact.
struct HapticTuning: Codable, Equatable {
    var thuds: Double = 1.25
    var vibration: Double = 2
    var kicks: Double = 2.25
    var dynamicRange: Double = 1.75

    func intensity(_ value: Double, magnitude: Double, gain: Double, soft: Bool = false) -> Double {
        guard value > 0, magnitude > 0, gain > 0 else { return 0 }
        let contrast = pow(min(1, value), min(3, max(0, dynamicRange)))
        let x = contrast * min(3, magnitude)
        let limited = soft && x > 0.65 ? 0.65 + 0.35 * (1-exp(-(x-0.65)/0.35)) : min(1,x)
        return limited * min(1, gain)
    }
}

struct EnvelopePoint {
    var time: Double
    var value: Double
}

struct HapticEventSpec: Codable {
    var time: Double
    var duration: Double
    var intensity: Double
    var sharpness: Double
    var isTransient: Bool
    var isKick: Bool = false
}

struct EnvelopeCurve {
    var time: Double
    var points: [EnvelopePoint]
}

struct RenderedHaptics {
    var events: [HapticEventSpec] = []
    var curves: [EnvelopeCurve] = []
}

/// Separate patterns prevent player-wide pulse curves from affecting normal bass.
struct HapticPlaybackPlan {
    var pulses = RenderedHaptics()
    // Native fast taps have their own player: slow envelopes ending at zero
    // must never attenuate them, just as they must not attenuate normal bass.
    var impacts = RenderedHaptics()
    var kicks = RenderedHaptics()
    var bass = RenderedHaptics()
    var kickBodies = RenderedHaptics()
}

struct HapticEnvelopeSource {
    let events: [HapticEventSpec]
    let kickEvents: [HapticEventSpec]
    private let cycleTimes: [Double]
    private let prefixEnds: [Double]

    enum SourceError: LocalizedError {
        case unsupported
        var errorDescription: String? { "This haptic file is not a supported bass pattern." }
    }

    init(events: [HapticEventSpec]) {
        self.cycleTimes = events.filter { $0.isTransient && !$0.isKick }.map { $0.time }.sorted()
        self.events = events.filter { !$0.isKick }.sorted { $0.time < $1.time }
        self.kickEvents = events.filter { $0.isKick }.sorted { $0.time < $1.time }
        var end = 0.0
        self.prefixEnds = self.events.map {
            end = max(end, $0.time + ($0.isTransient ? 0.22 : $0.duration))
            return end
        }
    }

    init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pattern = root["Pattern"] as? [[String: Any]] else { throw SourceError.unsupported }
        var parsed: [HapticEventSpec] = []
        let metadata = root["Metadata"] as? [String: Any]
        let kickTimes = Set(metadata?["KickEventTimes"] as? [Double] ?? [])
        guard kickTimes.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw SourceError.unsupported }
        let kickIndices = (metadata?["KickEventIndices"] as? [Int]).map { Set($0) }
        if let indices = kickIndices {
            guard indices.allSatisfy({ pattern.indices.contains($0) }) else { throw SourceError.unsupported }
        }
        for (index, entry) in pattern.enumerated() {
            guard let event = entry["Event"] as? [String: Any],
                  let type = event["EventType"] as? String,
                  ["HapticTransient", "HapticContinuous"].contains(type),
                  let time = event["Time"] as? Double, time.isFinite, time >= 0,
                  let parameters = event["EventParameters"] as? [[String: Any]] else {
                throw SourceError.unsupported
            }
            let transient = type == "HapticTransient"
            let duration = event["EventDuration"] as? Double ?? 0
            guard transient || (duration.isFinite && duration > 0) else { throw SourceError.unsupported }
            func value(_ name: String, fallback: Double) throws -> Double {
                let value = parameters.first { $0["ParameterID"] as? String == name }?["ParameterValue"] as? Double ?? fallback
                guard value.isFinite && (0...1).contains(value) else { throw SourceError.unsupported }
                return value
            }
            parsed.append(HapticEventSpec(time: time, duration: duration,
                intensity: try value("HapticIntensity", fallback: 1),
                sharpness: try value("HapticSharpness", fallback: 0), isTransient: transient,
                isKick: transient && (kickIndices?.contains(index) ?? kickTimes.contains(time))))
        }
        if let indices = kickIndices {
            guard parsed.filter({ $0.isKick }).count == indices.count else { throw SourceError.unsupported }
        }
        guard Set(parsed.filter { $0.isKick }.map { $0.time }) == kickTimes else { throw SourceError.unsupported }
        self.init(events: parsed)
    }

    /// Recover cycle length from neighboring thuds, without extending through
    /// the next continuous event or filling a long gap between bass passages.
    private func period(at index: Int) -> Double {
        let time = events[index].time
        // Binary search keeps long high-rate patterns linearithmic to render.
        var lo = 0, hi = cycleTimes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cycleTimes[mid] < time { lo = mid + 1 } else { hi = mid }
        }
        if lo + 1 < cycleTimes.count {
            let gap = cycleTimes[lo + 1] - time
            if (0.011...1.25).contains(gap) { return gap }
        }
        if lo > 0 {
            let gap = time - cycleTimes[lo - 1]
            if (0.011...1.25).contains(gap) { return gap }
        }
        return 0.1 // Isolated thud: brief shaped pulse, not a long invented note.
    }

    /// Thuds need more drive than the continuous bed at the same analysis
    /// level. A smooth, strictly increasing curve restores their presence
    /// without the old 3x hard clipping. Apply user gain AFTER this mapping.
    static func thudIntensity(_ level: Double) -> Double {
        let level = min(1, max(0, level))
        return 0.95 * (1 - exp(-4 * level)) / (1 - exp(-4))
    }

    func render(waveform: HapticWaveform, offset: Double, duration: Double, gain: Double, windowEnd: Double? = nil, tuning: HapticTuning = HapticTuning(), options: LabPlaybackOptions = .legacy) -> HapticPlaybackPlan {
        var result = HapticPlaybackPlan()
        let gain = min(1, max(0, gain))
        let endTime = min(duration, windowEnd ?? duration)
        var low = 0, high = prefixEnds.count
        while low < high {
            let mid = (low + high) / 2
            if prefixEnds[mid] <= offset { low = mid + 1 } else { high = mid }
        }
        for index in low..<events.count {
            let source = events[index]
            if source.time >= endTime { break }
            let shaped = source.isTransient
            let smoothThud = shaped && waveform == .thuds
            let cycleLength = shaped ? period(at: index) : source.duration
            if shaped && options.pulseMapping == .reduced && cycleLength < 0.05 {
                let rate = min(30, 20 + 5 * log2(1 / cycleLength / 20))
                if floor(source.time * rate) == floor((source.time-cycleLength) * rate) { continue }
            }
            // Fade the smooth tail between 2 and 5 Hz, but bring native taps
            // to full strength by 2.2 Hz. Sharing the long crossfade weakened
            // both components in the sweep's 8–15 second region.
            let rawImpactMix = smoothThud ? min(1, max(0, (1 / cycleLength - 2) / 3)) : 0
            let impactMix = rawImpactMix > 1 - 1e-9 ? 1 : (rawImpactMix < 1e-9 ? 0 : rawImpactMix)
            let nativeImpactGain = min(1, impactMix * 15)
            let envelopeLength = smoothThud ? min(0.22, cycleLength * 0.22) : cycleLength
            let nextTime = source.time + cycleLength
            let cycleEnd = shaped ? min(source.time + envelopeLength, nextTime, endTime) : min(source.time + cycleLength, endTime)
            let end = cycleEnd
            let start = max(source.time, offset)
            let drive = smoothThud ? Self.thudIntensity(source.intensity) : source.intensity
            let intensity = tuning.intensity(drive, magnitude: shaped ? tuning.thuds : tuning.vibration, gain: gain, soft: options.softLimiter)
            if impactMix > 0 && source.time >= offset {
                result.impacts.events.append(HapticEventSpec(time: source.time - offset, duration: 0,
                    intensity: intensity * nativeImpactGain, sharpness: 0, isTransient: true))
            }
            // Native impacts are instantaneous requests: their physical shape
            // is supplied by Core Haptics instead of an 8–40 ms custom curve.
            if impactMix >= 1 { continue }
            guard end - start > 0.00001 else { continue }
            let event = HapticEventSpec(time: start - offset, duration: end - start,
                intensity: intensity * (1 - impactMix), sharpness: smoothThud ? 0 : source.sharpness, isTransient: false)
            if shaped {
                result.pulses.events.append(event)
            } else {
                result.bass.events.append(event)
            }
            if shaped {
                let base = waveform.points
                func value(at phase: Double) -> Double {
                    let phase = min(1, max(0, phase))
                    for i in 1..<base.count where phase <= base[i].time {
                        let a = base[i - 1], b = base[i]
                        return a.value + (b.value - a.value) * (phase - a.time) / (b.time - a.time)
                    }
                    return base.last!.value
                }
                let startPhase = (start - source.time) / envelopeLength
                let endPhase = (end - source.time) / envelopeLength
                // Leave a real scheduling margin, not a one-microsecond gap
                // that can collapse when the engine quantizes timestamps.
                let curveEnd = end - start - min(0.001, (end - start) * 0.05)
                var points = [EnvelopePoint(time: 0, value: value(at: startPhase))]
                for point in base where point.time > startPhase && source.time + point.time * envelopeLength < start + curveEnd {
                    points.append(EnvelopePoint(time: source.time + point.time * envelopeLength - start, value: point.value))
                }
                points.append(EnvelopePoint(time: curveEnd, value: value(at: endPhase)))
                result.pulses.curves.append(EnvelopeCurve(time: start - offset, points: points))

            }
        }
        low = 0; high = kickEvents.count
        while low < high {
            let mid = (low + high) / 2
            if kickEvents[mid].time < offset { low = mid + 1 } else { high = mid }
        }
        for index in low..<kickEvents.count {
            let source = kickEvents[index]
            if source.time >= endTime { break }
            var kick = source
            kick.time -= offset
            kick.intensity = tuning.intensity(source.intensity, magnitude: tuning.kicks, gain: gain, soft: options.softLimiter)
            result.kicks.events.append(kick)
        }
        if options.kickBody {
            for source in kickEvents where source.time + 0.08 > offset && source.time < endTime {
                let start = max(offset,source.time), end = min(endTime,source.time+0.08)
                guard end-start > 0.001 else { continue }
                let level = tuning.intensity(source.intensity,magnitude:tuning.kicks,gain:gain,soft:options.softLimiter)*0.35
                func envelope(_ t:Double) -> Double { t < 0.012 ? max(0,t/0.012) : max(0,(0.08-t)/0.068) }
                var points = [EnvelopePoint(time:0,value:envelope(start-source.time))]
                if start < source.time+0.012 && end > source.time+0.012 { points.append(.init(time:source.time+0.012-start,value:1)) }
                points.append(.init(time:end-start-0.0001,value:envelope(end-source.time)))
                result.kickBodies.events.append(.init(time:start-offset,duration:end-start,intensity:level,sharpness:0,isTransient:false))
                result.kickBodies.curves.append(.init(time:start-offset,points:points))
            }
        }
        // Reserve continuous headroom, without gating or gaps around attacks.
        if options.sharedHeadroom {
            result.bass.events = result.bass.events.map { var e=$0; e.intensity *= 0.65; return e }
            result.pulses.events = result.pulses.events.map { var e=$0; e.intensity *= 0.8; return e }
            result.impacts.events = result.impacts.events.map { var e=$0; e.intensity *= 0.8; return e }
        }
        if options.solo != .all {
            if options.solo != .thuds { result.pulses = .init(); result.impacts = .init() }
            if options.solo != .vibration { result.bass = .init() }
            if options.solo != .kicks { result.kicks = .init(); result.kickBodies = .init() }
        }
        // Kick accents overlay the bed. Never pre-mute, duck or remove nearby
        // cycle taps: those gaps are perceptible as a stop/start around the hit.
        return result
    }
}
