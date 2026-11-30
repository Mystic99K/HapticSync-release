import SwiftUI
import CoreMotion
import CoreHaptics

struct LabView: View {
    @ObservedObject var player: HapticAudioPlayer
    @StateObject private var calibration = LabCalibration()
    @State private var name = ""
    @State private var sharing: [URL] = []
    @State private var showShare = false
    @State private var exporting=false
    @Environment(\.presentationMode) private var presentation
    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Compare the same passage")) {
                    HStack {
                        Button("A · Original") { player.compare(true) }
                        Spacer()
                        Button("B · Experimental") { player.compare(false) }
                    }
                    Text("Active: \(player.options.detector.title)")
                    Button(player.loopStart == nil ? "Loop the next 10 seconds" : "End comparison loop") {
                        player.loopStart = player.loopStart == nil ? min(player.currentTime,max(0,player.duration-10)) : nil
                    }.disabled(!player.isReady)
                    Picker("Listen to",selection:$player.options.solo) {
                        ForEach(LabSolo.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Text("First use analyzes each version. Cached versions switch without analyzing again. A/B changes the detector and playback mapping; your magnitude settings stay the same.").font(.caption)
                }
                Section(header:Text("Experimental playback")) {
                    Toggle("Soft limiter",isOn:$player.options.softLimiter)
                    Toggle("Reserve background headroom",isOn:$player.options.sharedHeadroom)
                    Toggle("Rounded kick body",isOn:$player.options.kickBody)
                    Picker("Rapid thuds",selection:$player.options.pulseMapping) {
                        ForEach(LabPulseMapping.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                Section(header:Text("Presets")) {
                    TextField("Preset name",text:$name)
                    Button("Save current settings") { player.savePreset(name); name="" }.disabled(name.trimmingCharacters(in:.whitespaces).isEmpty)
                    ForEach(player.presets) { preset in Button(preset.name) { player.apply(preset) } }
                    Button("Use these settings for this song") { player.saveForSong() }.disabled(!player.isReady)
                    Button("Remove song override") { player.clearSongPreset() }.disabled(!player.isReady)
                }
                Section(header:Text("Output timing"),footer:Text("Saved separately for each audio route. Positive values delay haptics; negative values lead the music. Tune by ear and touch with a rhythmic passage.")) {
                    Text(String(format:"Haptic offset: %.0f ms",player.timingOffset))
                    Slider(value:$player.timingOffset,in:-300...300,step:5)
                    Button("Reset timing") { player.timingOffset=0 }
                }
                Section(header:Text("Generation and diagnostics")) {
                    Text(player.isBuffering ? "Buffering haptics…" : "Ready")
                    ProgressView(value:min(1,player.metrics.generatedAudioSeconds/max(0.01,player.duration)))
                    Text(String(format:"Analyzed %.1f s in %.2f s%@",player.metrics.generatedAudioSeconds,player.metrics.generationSeconds,player.metrics.cacheHit ? " · cached" : ""))
                    Text(String(format:"Memory %.1f MB · cache %.1f MB",player.metrics.residentMegabytes,Double(player.metrics.cacheBytes)/1_000_000))
                    Text(String(format:"Late chunks %d · longest build %.1f ms",player.metrics.schedulingMisses,player.metrics.longestBuildMilliseconds))
                    Text("Thermal state: \(player.metrics.thermalState) · battery: \(player.metrics.batteryLevel < 0 ? "unavailable" : String(format:"%.0f%%",player.metrics.batteryLevel*100))")
                    Button("Clear generated cache (stops playback)") { player.clearAnalysisCache() }
                    Button("Cancel generation") { player.cancelGeneration() }.disabled(!player.isGenerating)
                    if exporting { ProgressView("Exporting…") }
                    Button("Export diagnostics and current AHAP") {
                        exporting=true
                        player.exportLab { result in
                            exporting=false
                            switch result {
                            case .success(let urls): sharing=urls; showShare=true
                            case .failure(let error): player.hapticError=error.localizedDescription
                            }
                        }
                    }
                }
                Section(header:Text("Phone measurement experiment"),footer:Text("Set the phone on a stable surface. Captures acceleration and requested haptic timestamps at several sharpness values. Sensor sample rate may be too low to measure the motor carrier; this does not verify an 80–230 Hz hardware range.")) {
                    Text(calibration.status)
                    Button(calibration.running ? "Stop capture" : "Capture an 8-second response") {
                        if calibration.running { calibration.stop() } else { player.pause(); calibration.start() }
                    }
                    if let file=calibration.file { Button("Export acceleration CSV") { sharing=[file]; showShare=true } }
                }
            }.navigationTitle("Haptic Lab")
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { presentation.wrappedValue.dismiss() } } }
        }.sheet(isPresented:$showShare) { LabShare(urls:sharing) }
        .onDisappear { calibration.stop() }
    }
}
struct LabShare: UIViewControllerRepresentable {
    let urls:[URL]
    func makeUIViewController(context:Context) -> UIActivityViewController { UIActivityViewController(activityItems:urls,applicationActivities:nil) }
    func updateUIViewController(_ controller:UIActivityViewController,context:Context) {}
}
final class LabCalibration: ObservableObject {
    @Published var status="Ready to capture"
    @Published var running=false
    @Published var file:URL?
    private let motion=CMMotionManager()
    private var engine:CHHapticEngine?
    private var pattern:CHHapticPatternPlayer?
    private var rows:[String]=[]
    private var stopWork:DispatchWorkItem?
    private var firstTimestamp:Double?
    private var lastTimestamp=0.0
    private var sampleCount=0
    func start() {
        guard motion.isAccelerometerAvailable,CHHapticEngine.capabilitiesForHardware().supportsHaptics else { status="Requires an iPhone with haptics and an accelerometer."; return }
        do {
            let engine=try CHHapticEngine(); try engine.start(); self.engine=engine
            let start=engine.currentTime+0.3
            let host=ProcessInfo.processInfo.systemUptime+0.3
            var events:[CHHapticEvent]=[]
            rows=["kind,host_seconds,x_g,y_g,z_g,sharpness"]
            for i in 0..<6 {
                let t=Double(i)+1, sharpness=Float(i)/5
                events.append(CHHapticEvent(eventType:.hapticContinuous,parameters:[.init(parameterID:.hapticIntensity,value:0.8),.init(parameterID:.hapticSharpness,value:sharpness)],relativeTime:t,duration:0.15))
                rows.append("request,\(host+t),,,,\(sharpness)")
            }
            pattern=try engine.makePlayer(with:CHHapticPattern(events:events,parameters:[]))
            try pattern?.start(atTime:start)
            firstTimestamp=nil; sampleCount=0; file=nil; running=true; status="Capturing… keep the phone still"
            motion.accelerometerUpdateInterval=0.0025
            motion.startAccelerometerUpdates(to:.main) { [weak self] data,error in
                guard let self=self,self.running else { return }
                if let error=error { self.status=error.localizedDescription; self.stop(); return }
                guard let d=data else { return }
                if self.firstTimestamp == nil { self.firstTimestamp=d.timestamp }
                self.lastTimestamp=d.timestamp; self.sampleCount += 1
                self.rows.append("sample,\(d.timestamp),\(d.acceleration.x),\(d.acceleration.y),\(d.acceleration.z),")
            }
            let work=DispatchWorkItem { [weak self] in self?.stop() }; stopWork=work
            DispatchQueue.main.asyncAfter(deadline:.now()+8.3,execute:work)
        } catch { status=error.localizedDescription; stop() }
    }
    func stop() {
        guard running else { return }
        running=false; stopWork?.cancel(); motion.stopAccelerometerUpdates(); try? pattern?.stop(atTime:CHHapticTimeImmediate); engine?.stop(completionHandler:nil)
        let rate=Double(max(0,sampleCount-1))/max(0.001,lastTimestamp-(firstTimestamp ?? lastTimestamp))
        do {
            let url=FileManager.default.temporaryDirectory.appendingPathComponent("acceleration-\(UUID().uuidString).csv")
            try rows.joined(separator:"\n").write(to:url,atomically:true,encoding:.utf8); file=url
            status=String(format:"Captured %d samples · measured %.1f samples/s",sampleCount,rate)
        } catch { status=error.localizedDescription }
        rows=[]; pattern=nil; engine=nil
    }
    deinit { motion.stopAccelerometerUpdates(); stopWork?.cancel() }
}
