import Foundation
import CoreHaptics

@main struct HapticEnvelopeTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func validate(_ layer: RenderedHaptics) throws {
        var previous = -1.0
        for e in layer.events {
            check(e.time >= previous && e.time.isFinite && e.duration >= 0, "Invalid event timing")
            check((0...1).contains(e.intensity) && (0...1).contains(e.sharpness), "Invalid parameters")
            previous = e.time
        }
        for c in layer.curves {
            check((2...16).contains(c.points.count), "Invalid control point count")
            for i in c.points.indices {
                check((0...1).contains(c.points[i].value), "Invalid envelope value")
                if i > 0 { check(c.points[i].time > c.points[i-1].time, "Non-increasing curve time") }
            }
        }
    }
    static func native(_ layer: RenderedHaptics) throws {
        guard !layer.events.isEmpty else { return }
        let events = layer.events.map { CHHapticEvent(eventType: $0.isTransient ? .hapticTransient : .hapticContinuous,
            parameters: [.init(parameterID: .hapticIntensity, value: Float($0.intensity)), .init(parameterID: .hapticSharpness, value: Float($0.sharpness))], relativeTime: $0.time, duration: $0.duration) }
        if layer.curves.isEmpty { _ = try CHHapticPattern(events: events, parameters: []) }
        else {
            let curves = layer.curves.map { CHHapticParameterCurve(parameterID: .hapticIntensityControl,
                controlPoints: $0.points.map { .init(relativeTime: $0.time, value: Float($0.value)) }, relativeTime: $0.time) }
            _ = try CHHapticPattern(events: events, parameterCurves: curves)
        }
    }
    static func validate(_ plan: HapticPlaybackPlan) throws {
        check(plan.bass.curves.isEmpty && plan.impacts.curves.isEmpty && plan.kicks.curves.isEmpty, "Layers must not inherit slow envelope controls")
        for layer in [plan.bass, plan.impacts, plan.kicks, plan.pulses] { try validate(layer) }
    }
    static func main() throws {
        let drive = (0...100).map { HapticEnvelopeSource.thudIntensity(Double($0)/100) }
        check(drive[0] == 0 && drive.last! <= 0.95, "Thud mapping must preserve silence and headroom")
        for i in 1..<drive.count { check(drive[i] > drive[i-1], "Thud dynamics clipped flat") }
        check(drive[40] > 0.75 && drive[25] > 0.60, "Typical sweep thuds need stronger drive")
        let collision = """
        {"Version":1,"Metadata":{"KickEventTimes":[1],"KickEventIndices":[1]},"Pattern":[
          {"Event":{"Time":1,"EventType":"HapticTransient","EventParameters":[{"ParameterID":"HapticIntensity","ParameterValue":0.4}]}},
          {"Event":{"Time":1,"EventType":"HapticTransient","EventParameters":[{"ParameterID":"HapticIntensity","ParameterValue":0.9}]}}
        ]}
        """
        let decoded = try HapticEnvelopeSource(data: Data(collision.utf8))
        check(decoded.events.count == 1 && decoded.kickEvents.count == 1, "Coincident cycle and kick must remain separate")
        let source = HapticEnvelopeSource(events: [
            .init(time: 0, duration: 3, intensity: 0.4, sharpness: 0.3, isTransient: false),
            .init(time: 1, duration: 0, intensity: 0.85, sharpness: 0.1, isTransient: true, isKick: true),
            .init(time: 0.98, duration: 0, intensity: 0.35, sharpness: 0, isTransient: true),
            .init(time: 1.02, duration: 0, intensity: 0.5, sharpness: 0, isTransient: true)
        ])
        let plan = source.render(waveform: .thuds, offset: 0, duration: 3, gain: 1, tuning: HapticTuning(thuds: 1, vibration: 1, kicks: 1, dynamicRange: 1))
        try validate(plan)
        check(plan.bass.events.count == 1 && plan.bass.events[0].intensity == 0.4 && plan.bass.events[0].duration == 3, "Kicks must not split, mute or duck the background")
        check(plan.impacts.events.map { $0.time } == [0.98, 1.02], "Kicks must not suppress nearby thuds")
        check(plan.impacts.events.map { $0.intensity } == [0.35, 0.5].map(HapticEnvelopeSource.thudIntensity), "Thuds must retain dynamic differences without hard clipping")
        check(plan.kicks.events.count == 1 && plan.kicks.events[0].time == 1, "Kick timing changed")
        let sought = source.render(waveform: .thuds, offset: 1.01, duration: 3, gain: 0.5, tuning: HapticTuning(thuds: 1, vibration: 1, kicks: 1, dynamicRange: 1))
        check(sought.kicks.events.isEmpty && sought.impacts.events.count == 1, "Seek must not replay past attacks")
        check(sought.bass.events[0].intensity == 0.2, "Seek must preserve background gain")
        for frequency in [1.0,2,2.1,2.2,3,5,10,25,40,60,80] {
            let events = (0..<Int(frequency * 4)).map { i in HapticEventSpec(time: Double(i)/frequency, duration: 0, intensity: 0.4, sharpness: 0, isTransient: true) }
            let pulse = HapticEnvelopeSource(events: events)
            for offset in [0.0,0.11,1.03,2.99] {
                let rendered = pulse.render(waveform: .thuds, offset: offset, duration: 4, gain: 1, tuning: HapticTuning(thuds: 1, vibration: 1, kicks: 1, dynamicRange: 1))
                try validate(rendered)
                for layer in [rendered.pulses,rendered.impacts] { try native(layer) }
                if frequency >= 5 {
                    check(rendered.pulses.events.isEmpty, "Fast thuds must use native transients")
                    check(rendered.impacts.events.count == events.filter { $0.time >= offset }.count, "Lost high-rate thuds")
                    check(rendered.impacts.events.allSatisfy { abs($0.intensity - HapticEnvelopeSource.thudIntensity(0.4)) < 1e-9 }, "High-rate thuds lost dynamics")
                }
                if frequency >= 2.2 { check(rendered.impacts.events.allSatisfy { abs($0.intensity - HapticEnvelopeSource.thudIntensity(0.4)) < 1e-9 }, "Weak 8–15 second transition returned") }
            }
        }
        let slow = HapticEnvelopeSource(events: [.init(time:0,duration:0,intensity:0.4,sharpness:0,isTransient:true), .init(time:1,duration:0,intensity:0.4,sharpness:0,isTransient:true)])
        let slowSeek = slow.render(waveform:.thuds,offset:0.0352,duration:2,gain:0.5,tuning:HapticTuning(thuds:1,vibration:1,kicks:1,dynamicRange:1))
        check(abs(slowSeek.pulses.curves[0].points[0].value - 1) < 1e-8, "Slow envelope seek lost its phase")
        check(slowSeek.pulses.events[0].intensity == HapticEnvelopeSource.thudIntensity(0.4) * 0.5, "Slow thuds must preserve gain")
        let muted = source.render(waveform:.thuds,offset:0,duration:3,gain:0)
        check((muted.bass.events + muted.kicks.events + muted.impacts.events + muted.pulses.events).allSatisfy { $0.intensity == 0 }, "Mute failed")
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("HapticApp/Resources")
        let files = try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil).filter { $0.pathExtension == "ahap" }
        var count = 0
        for file in files {
            let input = try HapticEnvelopeSource(data:Data(contentsOf:file))
            let duration = max(input.events.map { $0.time + $0.duration }.max() ?? 0, input.kickEvents.last?.time ?? 0) + 1
            let whole = input.render(waveform:.thuds,offset:0,duration:duration,gain:1)
            try validate(whole)
            check(whole.kicks.events.count == input.kickEvents.count, "Missing kick accents")
            count += input.kickEvents.count
            if file.lastPathComponent.hasPrefix("Test - Frequency Sweep") {
                for layer in [whole.bass,whole.pulses,whole.impacts,whole.kicks] { try native(layer) }
                check(whole.impacts.events.contains { (40...41).contains($0.time) }, "Sweep must have thuds until 80 Hz")
                check(whole.bass.events.contains { (44...51).contains($0.time) }, "Sweep needs continuous upper bass")
                check(!(whole.bass.events + whole.impacts.events + whole.kicks.events).contains { $0.time > 53.5 }, "Sweep must end haptics above 230 Hz")
                let earlyTaps = whole.impacts.events.filter { (8...40).contains($0.time) }
                check(!earlyTaps.isEmpty && earlyTaps.allSatisfy { $0.intensity > 0.6 }, "Sweep thuds before 40 seconds are under-driven")
                for offset in [0.1,10,31,42.4,45,55] {
                    let seek = input.render(waveform:.thuds,offset:offset,duration:duration,gain:1)
                    try validate(seek)
                    let expected = whole.impacts.events.filter { $0.time >= offset }
                    check(seek.impacts.events.count == expected.count, "Seek changed pulse count")
                    for (a,b) in zip(seek.impacts.events,expected) { check(abs(a.time + offset - b.time) < 1e-8 && a.intensity == b.intensity, "Seek changed pulse strength or timing") }
                }
            }
        }
        print("PASS: overlay without gaps, independent layers, dynamic strength, 1–80 Hz cadence, seek, mute, native patterns, \(files.count) AHAPs and \(count) kick accents")
    }
}
