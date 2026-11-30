import Foundation

/// Causal HPSS masks for harmonic tracking; a short-window multi-band onset
/// detector evaluates attack, decay and spectral change independently.
/// This separates characteristics, not instruments. Confidence remains explicit.
final class ExperimentalBassAnalyzer {
    private let fft: Spectrum
    private let onsetFFT: Spectrum
    private var ring = SampleRing(capacity: 2048)
    private var shortRing = SampleRing(capacity: 512)
    private var pitchRing = SampleRing(capacity: 2048)
    private var pitchSamples = [Float](repeating:0,count:2048)
    private var samples = [Float](repeating: 0, count: 2048)
    private var shortSamples = [Float](repeating: 0, count: 512)
    private var history: [[Double]] = []
    private var historyCursor = 0
    private var count = 0
    private var frame = 0
    private var oldInput = 0.0, high = 0.0
    private var lowFilters = [LowPass(hz: 80),LowPass(hz: 80),LowPass(hz: 80)]
    private var oldLow = 0.0, crossing = 0.0, slowRate = 0.0
    private var periods: [Double] = []
    private var phase = 0.0, trackedPitch = 0.0
    private var lowTracker = LoudnessTracker(), highTracker = LoudnessTracker()
    private var events: [HapticEventSpec] = []
    private var onsetRawHistory: [[Double]] = []
    private var onsetHistory: [[Double]] = []
    private var fluxHistory: [Double] = []
    private var lastOnset = -1.0
    private struct Candidate { let time: Double; let score: Double; let energy: Double; let click: Double }
    private var candidate: Candidate?
    private var finishing=false
    init() throws {
        fft = try Spectrum(2048)
        onsetFFT = try Spectrum(512, maximumHz: 3500)
        for _ in 0..<1024 { ring.append(0); pitchRing.append(0) }
        for _ in 0..<256 { shortRing.append(0) }
    }
    func append(_ input: [Float]) {
        for value in input {
            let x = Double(value.isFinite ? value : 0)
            if count == 0 { oldInput = x }
            high = x-oldInput + 0.9992149109*high; oldInput = x
            var low = high
            for i in lowFilters.indices { low = lowFilters[i].next(low) }
            if oldLow <= 0 && low > 0 {
                let t = (Double(count-1) + (-oldLow)/(low-oldLow))/8000
                if t > crossing {
                    let period = t-crossing
                    if (0.012...1.25).contains(period) {
                        periods.append(period); if periods.count > 5 { periods.removeFirst() }
                        slowRate = 1/(periods.sorted()[periods.count/2])
                    }
                    crossing = t
                }
            }
            oldLow = low
            ring.append(Float(high)); pitchRing.append(Float(low)); shortRing.append(Float(high)); count += 1
            if count >= 1024 && (count-1024) % 160 == 0 {
                ring.copy(into: &samples); pitchRing.copy(into:&pitchSamples); analyzeFrame(time:Double(frame)*0.02); frame += 1
            }
            if count >= 256 && (count-256) % 40 == 0 {
                shortRing.copy(into: &shortSamples); analyzeOnset(time:Double(count-256)/8000)
            }
        }
    }
    private func median(_ x: [Double]) -> Double { let s = x.sorted(); return s[s.count/2] }
    private func analyzeFrame(time: Double) {
        let power = fft.power(samples)
        if history.count < 11 { history.append(power) }
        else { history[historyCursor] = power; historyCursor = (historyCursor+1)%11 }
        var harmonic = power
        for i in power.indices {
            let horizontal = median(history.map { $0[i] })
            let vertical = median(Array(power[max(0,i-4)...min(power.count-1,i+4)]))
            let mask = horizontal*horizontal/(horizontal*horizontal+vertical*vertical+1e-20)
            harmonic[i] = power[i] * mask
        }
        let hzPerBin = 8000.0/2048
        // Interpolated spectral peaks avoid a flat ±1-bin search choosing
        // the lowest candidate in a tie (and locking onto an octave error).
        var peaks: [(hz:Double,power:Double)] = []
        for i in 1..<(harmonic.count-1) where harmonic[i] > harmonic[i-1] && harmonic[i] >= harmonic[i+1] {
            let left=log(max(1e-20,harmonic[i-1])), center=log(max(1e-20,harmonic[i])), right=log(max(1e-20,harmonic[i+1]))
            let denominator=left-2*center+right
            let delta=abs(denominator)>1e-12 ? max(-0.5,min(0.5,0.5*(left-right)/denominator)) : 0
            peaks.append(((Double(i)+delta)*hzPerBin,harmonic[i]))
        }
        func energy(_ hz:Double) -> Double {
            peaks.filter { abs($0.hz-hz) < max(2,hz*0.025) }.map { $0.power }.max() ?? 0
        }
        var bestHz = 0.0, bestScore = 0.0
        var candidates: [Double] = []
        for peak in peaks {
            for divisor in 1...3 {
                let frequency = peak.hz / Double(divisor)
                if frequency >= 19 && frequency < 80 { candidates.append(frequency) }
            }
        }
        for hz in candidates {
            let direct=energy(hz), inferred=2*sqrt(energy(2*hz)*energy(3*hz))
            let score=direct+inferred
            if score > bestScore { bestScore=score; bestHz=hz }
        }
        // Verify periodicity in the waveform; ambiguity reduces confidence.
        var correlation = 0.0
        if bestHz >= 20 {
            let lag = Int((8000/bestHz).rounded())
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in stride(from:lag,to:samples.count,by:4) {
                let a = Double(pitchSamples[i]), b = Double(pitchSamples[i-lag])
                xy += a*b; xx += a*a; yy += b*b
            }
            correlation = max(0,xy/sqrt(max(1e-20,xx*yy)))
        }
        let confidence = min(1,max(0,correlation))
        let lowRaw = power.enumerated().filter { Double($0.offset)*hzPerBin < 80 }.reduce(0) { $0+$1.element }
        let upperRaw = power.enumerated().filter { (80...230).contains(Double($0.offset)*hzPerBin) }.reduce(0) { $0+$1.element }
        let lowEstimate = max(lowRaw, bestScore * confidence)
        let lowStrength = lowTracker.strength(sqrt(lowEstimate))
        var upperStrength = highTracker.strength(sqrt(upperRaw))
        var pitch = 0.0, pitchConfidence = confidence
        if slowRate >= 0.8 && slowRate < 20 && lowRaw > upperRaw * 0.5 {
            pitch = slowRate; pitchConfidence = 1
        } else if confidence > 0.45 && bestScore > 0.00001 && lowStrength > 0.02 {
            pitch = bestHz
        }
        if pitch > 0 && lowStrength > 0.005 {
            if trackedPitch == 0 { trackedPitch = pitch }
            trackedPitch += 0.35*(pitch-trackedPitch)
            let startPhase = phase
            phase += trackedPitch*0.02
            if Int(phase) > Int(startPhase) {
                for cycle in (Int(startPhase)+1)...Int(phase) {
                    let t = time + (Double(cycle)-startPhase)/trackedPitch
                    events.append(.init(time:t,duration:0,intensity:lowStrength*(0.55+0.45*pitchConfidence),sharpness:0,isTransient:true))
                }
            }
            upperStrength *= 1-0.25*min(1,lowStrength/0.72)
        } else { phase = 0; trackedPitch = 0 }
        if upperStrength > 0.005 {
            let weighted = power.enumerated().filter { (80...230).contains(Double($0.offset)*hzPerBin) }.reduce(0) { $0+$1.element*Double($1.offset)*hzPerBin }
            let sharpness = min(1,max(0,(weighted/max(upperRaw,1e-12)-80)/150))
            events.append(.init(time:time,duration:0.02,intensity:upperStrength,sharpness:sharpness,isTransient:false))
        }
    }
    private func analyzeOnset(time: Double) {
        let p = onsetFFT.power(shortSamples)
        let bass = sqrt(p[2...14].reduce(0,+)) // 31–219 Hz body
        let click = sqrt(p[32...min(p.count-1,192)].reduce(0,+)) // 500–3000 Hz attack evidence
        let raw = Array(p[2...14]).map { sqrt($0) }
        onsetRawHistory.append(raw); if onsetRawHistory.count > 31 { onsetRawHistory.removeFirst() }
        let bins = raw.indices.map { i -> Double in
            let horizontal = median(onsetRawHistory.map { $0[i] })
            let vertical = median(Array(raw[max(0,i-3)...min(raw.count-1,i+3)]))
            let percussiveMask = vertical*vertical/(horizontal*horizontal+vertical*vertical+1e-20)
            return raw[i]*sqrt(percussiveMask)
        }
        var reference = bins
        if onsetHistory.count >= 4 {
            reference = bins.indices.map { i in
                onsetHistory.dropLast(3).suffix(25).map { row in row[max(0,i-1)...min(row.count-1,i+1)].max()! }.max() ?? bins[i]
            }
        }
        let novelty = sqrt(zip(bins,reference).reduce(0) { $0+pow(max(0,$1.0-$1.1),2) })
        let score = novelty/max(0.015,sqrt(reference.reduce(0) { $0+$1*$1 }))
        let floor = fluxHistory.isEmpty ? 0.0 : median(fluxHistory)
        let threshold = max(0.22,floor*3)
        if let hit = candidate, time-hit.time >= 0.035 {
            let decay = max(0,min(1,(hit.energy-bass)/max(hit.energy,0.001)))
            let clickEvidence = min(1,hit.click/max(hit.energy,0.001))
            let confidence = min(1,0.45+0.30*min(1,hit.score)+0.15*decay+0.10*clickEvidence)
            events.append(.init(time:hit.time,duration:0,intensity:(0.4+0.5*(1-exp(-hit.score/1.5)))*confidence,sharpness:0.1,isTransient:true,isKick:true))
            candidate = nil
        }
        if !finishing && novelty > 0.008 && score > threshold && candidate == nil && time-lastOnset >= 0.10 {
            candidate = Candidate(time:time,score:score,energy:bass,click:click)
            lastOnset = time
        }
        onsetHistory.append(bins); if onsetHistory.count > 29 { onsetHistory.removeFirst() }
        fluxHistory.append(score); if fluxHistory.count > 200 { fluxHistory.removeFirst() }
    }
    var stableTime: Double { max(0,Double(frame)*0.02-0.6) }
    func drain(before time: Double) -> [HapticEventSpec] {
        let out = events.filter { $0.time < time }.sorted { $0.time < $1.time }
        events.removeAll { $0.time < time }; return out
    }
    func finish(duration: Double) -> [HapticEventSpec] {
        finishing=true
        append([Float](repeating:0,count:1024))
        return events.filter { $0.time < duration }.map { e in
            var e = e; if !e.isTransient { e.duration = min(e.duration,duration-e.time) }; return e
        }.sorted { $0.time < $1.time }
    }
}
