import Foundation

@main struct HapticTuningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func main() throws {
        let source = HapticEnvelopeSource(events: [
            .init(time:0,duration:4,intensity:0.4,sharpness:0.3,isTransient:false),
            .init(time:0,duration:0,intensity:0.3,sharpness:0,isTransient:true),
            .init(time:1,duration:0,intensity:0.5,sharpness:0,isTransient:true),
            .init(time:2,duration:0,intensity:0.4,sharpness:0,isTransient:true),
            .init(time:2.04,duration:0,intensity:0.5,sharpness:0,isTransient:true),
            .init(time:2,duration:0,intensity:0.8,sharpness:0.1,isTransient:true,isKick:true)
        ])
        func plan(_ tuning: HapticTuning) -> HapticPlaybackPlan { source.render(waveform:.thuds,offset:0,duration:4,gain:1,tuning:tuning) }
        let baseline = plan(HapticTuning())
        let defaults = HapticTuning()
        check(defaults.thuds == 1.25 && defaults.vibration == 2 && defaults.kicks == 2.25 && defaults.dynamicRange == 1.75, "Requested defaults changed")
        check(abs(baseline.bass.events[0].intensity - pow(0.4, 1.75) * 2) < 1e-9 && baseline.kicks.events[0].intensity == 1, "Default playback scaling is wrong")
        check(abs(defaults.intensity(0.4,magnitude:3,gain:1) - pow(0.4, 1.75) * 3) < 1e-9, "300% magnitude drive is capped below its requested range")
        check(defaults.intensity(0.8,magnitude:3,gain:0.5) == 0.5, "General intensity must scale the final clipped layer")
        for layer in 0..<3 {
            var tuning = HapticTuning()
            if layer == 0 { tuning.thuds = 0 }
            if layer == 1 { tuning.vibration = 0 }
            if layer == 2 { tuning.kicks = 0 }
            let p = plan(tuning)
            let actual = [p.pulses.events+p.impacts.events,p.bass.events,p.kicks.events]
            let original = [baseline.pulses.events+baseline.impacts.events,baseline.bass.events,baseline.kicks.events]
            for i in 0..<3 {
                check(actual[i].map { $0.time } == original[i].map { $0.time },"Tuning moved event times")
                check(actual[i].map { $0.intensity } == (i == layer ? original[i].map { _ in 0.0 } : original[i].map { $0.intensity }),"Layer control affected another layer")
            }
        }
        let flat = HapticTuning(dynamicRange:0)
        check(flat.intensity(0.1,magnitude:1,gain:1) == flat.intensity(0.8,magnitude:1,gain:1),"Minimum range must equalize non-silent levels")
        check(flat.intensity(0,magnitude:1,gain:1) == 0,"Dynamic range turned silence into vibration")
        let expanded = HapticTuning(dynamicRange:2)
        check(expanded.intensity(0.8,magnitude:1,gain:1)/expanded.intensity(0.2,magnitude:1,gain:1) > 4,"Expanded range failed to increase contrast")
        check(expanded.intensity(0.8,magnitude:2,gain:1) == 1,"Boost must respect hardware intensity bounds")
        check(expanded.intensity(0.8,magnitude:2,gain:0) == 0,"Master mute failed")
        check(abs(HapticTuning(dynamicRange:3).intensity(0.5,magnitude:3,gain:1) - 0.375) < 1e-9, "3x dynamic range was capped")
        check(HapticTuning(dynamicRange:4).intensity(0.5,magnitude:4,gain:1) == 0.375, "Old above-range values must be capped at 3")
        let tuned = HapticTuning(thuds:0.8,vibration:0.4,kicks:1.5,dynamicRange:1.7)
        let restored = try JSONDecoder().decode(HapticTuning.self,from:JSONEncoder().encode(tuned))
        check(restored == tuned,"Saved tuning did not round-trip")
        let seek = source.render(waveform:.thuds,offset:2,duration:4,gain:1,windowEnd:3,tuning:tuned)
        check(seek.kicks.events[0].intensity == plan(tuned).kicks.events[0].intensity,"Seeking lost tuning")
        print("PASS: independent sliders, default levels, silence/mute, dynamic contrast, intensity bounds, persistence and seek")
    }
}
