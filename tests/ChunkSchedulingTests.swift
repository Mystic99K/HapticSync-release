import Foundation

@main struct ChunkSchedulingTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(),message) }
    static func main() throws {
        var timeline = HapticChunkTimeline(offset:3,duration:20,engineStart:100)
        let first = timeline.windows(engineNow:99.85)
        check(first.count == 3 && first[0].start == 3 && first[0].deadline == 100,"Initial lookahead incorrect")
        check(timeline.windows(engineNow:99.9).isEmpty,"Rescheduled a queued window")
        let late = timeline.windows(engineNow:111)
        check(late.first!.start >= 14 && late.first!.deadline > 111,"Underrun replayed past attacks")
        check(late.last!.end == 20,"Scheduled beyond song duration")
        check(timeline.windows(engineNow:130).isEmpty,"Ended song keeps scheduling")
        let source = HapticEnvelopeSource(events:[
            .init(time:0,duration:8,intensity:0.4,sharpness:0.2,isTransient:false),
            .init(time:1.9,duration:0,intensity:0.5,sharpness:0,isTransient:true),
            .init(time:2.9,duration:0,intensity:0.6,sharpness:0,isTransient:true),
            .init(time:2,duration:0,intensity:0.9,sharpness:0.1,isTransient:true,isKick:true),
            .init(time:4,duration:0,intensity:0.8,sharpness:0.1,isTransient:true,isKick:true)
        ])
        var joinedKicks: [Double] = []
        var totalBed = 0.0
        for start in stride(from:0.0,to:8,by:2) {
            let p = source.render(waveform:.thuds,offset:start,duration:8,gain:1,windowEnd:start+2)
            joinedKicks += p.kicks.events.map { $0.time+start }
            totalBed += p.bass.events.reduce(0) { $0+$1.duration }
            for e in p.bass.events+p.pulses.events+p.impacts.events+p.kicks.events {
                check(e.time >= 0 && e.time < 2 && e.time+e.duration <= 2.000001,"Event escaped chunk")
            }
        }
        check(joinedKicks == [2,4],"Boundary attacks duplicated or lost")
        check(abs(totalBed-8) < 1e-9,"Continuous bed has gaps or overlap")
        let continuation = source.render(waveform:.thuds,offset:2,duration:8,gain:1,windowEnd:4)
        check(continuation.pulses.events.first!.time == 0,"Slow pulse lost its continuation")
        let expected = source.render(waveform:.thuds,offset:2,duration:8,gain:1)
        check(continuation.pulses.curves.first!.points.first!.value == expected.pulses.curves.first!.points.first!.value,"Slow envelope phase reset at boundary")
        print("PASS: bounded lookahead, underrun skip, half-open boundaries, continuous bed coverage and slow-pulse phase")
    }
}
