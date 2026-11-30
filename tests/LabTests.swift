import Foundation

@main struct LabTests {
    static func check(_ value: @autoclosure () -> Bool, _ message:String) { precondition(value(),message) }
    static func tone(_ hz:Double,_ seconds:Int=6) -> [Float] {
        var samples=[Float](); samples.reserveCapacity(seconds*8000)
        for i in 0..<seconds*8000 { samples.append(Float(0.08*sin(2 * Double.pi * hz * Double(i)/8000))) }
        return samples
    }
    static func analyze(_ x:[Float],block:Int=4096,drain:Bool=false) throws -> [HapticEventSpec] {
        let a=try ExperimentalBassAnalyzer(); var events:[HapticEventSpec]=[]
        for start in stride(from:0,to:x.count,by:block) {
            a.append(Array(x[start..<min(x.count,start+block)]))
            if drain { events += a.drain(before:floor(a.stableTime/2)*2) }
        }
        events += a.finish(duration:Double(x.count)/8000)
        return events.sorted { $0.time < $1.time }
    }
    static func main() throws {
        setbuf(stdout,nil)
        for hz in [1.0,5,20,40,60,70] {
            let events=try analyze(tone(hz)).filter { $0.time > 2 && $0.time < 5 }
            let n=events.filter { $0.isTransient && !$0.isKick }.count
            print("Lab tone",hz,"cycles",n)
            check(abs(Double(n)-hz*3)<6,"Pitch cadence incorrect")
            check(events.filter { $0.isKick }.isEmpty,"Held note creates kicks")
        }
        for hz in [100.0,160,220] {
            let events=try analyze(tone(hz)).filter { $0.time > 2 && $0.time < 5 }
            check(events.contains { !$0.isTransient },"Missing texture")
            check(!events.contains { $0.isTransient },"False thuds or kicks in upper tone")
        }
        for x in [tone(300),tone(500),[Float](repeating:0,count:48000),[Float](repeating:0.1,count:48000)] {
            let quiet = try analyze(x).filter { $0.time > 2 && $0.time < 5 }; check(quiet.isEmpty,"Out-of-band or silence creates events")
        }
        let sub=tone(35), loudUpper=tone(160).map { $0*6 }
        let mixed=try analyze(zip(sub,loudUpper).map(+)).filter { $0.time > 2 && $0.time < 5 && $0.isTransient && !$0.isKick }
        check(abs(Double(mixed.count)-105)<6,"Loud upper tone masks sub-bass pitch")
        let harmonic=zip(tone(120),tone(180)).map(+)
        let recovered=try analyze(harmonic).filter { $0.time > 2 && $0.time < 5 && $0.isTransient && !$0.isKick }
        check(abs(Double(recovered.count)-180)<6,"Missing fundamental not recovered")
        let whole=try analyze(harmonic), drained=try analyze(harmonic,block:137,drain:true)
        check(whole.count==drained.count,"Progressive drains changed event count")
        for (a,b) in zip(whole,drained) { check(a.time==b.time && a.intensity==b.intensity,"Buffer boundaries changed analysis") }
        var drums=tone(100,8)
        for onset in 1...6 {
            for i in 0..<3200 {
                let t=Double(i)/8000
                let phase=2 * Double.pi * (48*t+85*0.025*(1-exp(-t/0.025)))
                drums[onset*8000+i] += Float(0.3*(1-exp(-t/0.002))*exp(-t/0.09)*sin(phase))
            }
        }
        let kicks=try analyze(drums).filter { $0.isKick && $0.time > 0.5 }
        print("Lab kicks",kicks.map { $0.time })
        check(kicks.count==6,"Missed/duplicate kicks")
        for (i,k) in kicks.enumerated() { check(abs(k.time-Double(i+1))<0.05,"Kick timing error") }
        let tuning=HapticTuning(dynamicRange:1)
        check(tuning.intensity(0.8,magnitude:3,gain:1,soft:true)<tuning.intensity(0.9,magnitude:3,gain:1,soft:true),"Limiter flattens loud values")
        let source=HapticEnvelopeSource(events:[.init(time:0,duration:4,intensity:0.5,sharpness:0,isTransient:false),.init(time:1.98,duration:0,intensity:0.9,sharpness:0.1,isTransient:true,isKick:true)])
        let options=LabPlaybackOptions()
        let first=source.render(waveform:.thuds,offset:0,duration:4,gain:1,windowEnd:2,options:options)
        let second=source.render(waveform:.thuds,offset:2,duration:4,gain:1,windowEnd:4,options:options)
        check(first.bass.events[0].duration+second.bass.events[0].duration==4,"Kick creates a gap")
        check(first.kicks.events.count==1 && second.kicks.events.isEmpty,"Kick replayed on chunk boundary")
        check(!second.kickBodies.events.isEmpty,"Kick body tail lost")
        var solo=options; solo.solo = .kicks
        let isolated=source.render(waveform:.thuds,offset:0,duration:4,gain:1,options:solo)
        check(isolated.bass.events.isEmpty && !isolated.kicks.events.isEmpty,"Layer solo failed")
        let fm=FileManager.default, root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let store=try HapticEventStore(folder:root.appendingPathComponent("partial"),identity:"test",duration:4)
        try store.append(source.events+source.kickEvents,through:2)
        check(!store.isComplete && store.availableUntil==2,"Invalid progressive readiness")
        try store.finish(at:root.appendingPathComponent("complete"))
        let loaded=try HapticEventStore(existing:root.appendingPathComponent("complete"),identity:"test")
        let window=try loaded.window(from:2,to:4)
        check(window.events.count==1 && window.kickEvents.count==1,"Indexed window lost boundary context")
        let output=root.appendingPathComponent("export.ahap"); try loaded.exportAHAP(to:output)
        let decoded=try HapticEnvelopeSource(data:Data(contentsOf:output)); check(decoded.kickEvents.count==1,"Export metadata lost kicks")
        let audio=root.appendingPathComponent("audio"); try Data([1,2,3]).write(to:audio)
        let one=try HapticEventStore.identity(audio:audio,companion:nil,detector:.baseline,cancellation:GenerationCancellation())
        let two=try HapticEventStore.identity(audio:audio,companion:nil,detector:.experimental,cancellation:GenerationCancellation())
        check(one != two,"Detector change did not invalidate cache")
        try Data([1,2,4]).write(to:audio)
        let three=try HapticEventStore.identity(audio:audio,companion:nil,detector:.baseline,cancellation:GenerationCancellation())
        check(one != three,"Audio change did not invalidate cache")
        print("PASS: experimental pitch, harmonics, kicks, progressive invariance, limiter, overlays, solo, indexed cache and invalidation")
    }
}
