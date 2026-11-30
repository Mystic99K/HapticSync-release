import Foundation
import AVFoundation
import CoreHaptics
import MediaPlayer
import UIKit

class HapticAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    
    private var audioPlayer: AVAudioPlayer?
    private var hapticEngine: CHHapticEngine?
    private let hapticScheduler = HapticChunkScheduler()
    private var hapticPlaybackID = UUID()
    private var hapticSource: HapticWindowSource?
    private var strengthRefresh: DispatchWorkItem?
    private var timer: Timer?
    private var hapticsEnabled: Bool = true
    
    private let generationQueue = DispatchQueue(label: "HapticLab.generation", qos: .userInitiated)
    private var generationCancellation = GenerationCancellation()
    private var generationID = UUID()
    private var currentAudioURL: URL?
    private var companionURL: URL?
    private var preparedSources: [LabDetector:HapticWindowSource] = [:]
    @Published private(set) var isGenerating=false
    private var trackKey = ""
    @Published var isBuffering = false
    @Published var metrics = LabMetrics()
    @Published var loopStart: Double?
    @Published var options = LabPlaybackOptions() {
        didSet { if options.detector != oldValue.detector { regenerate() } else { updateHapticMagnitude() } }
    }
    @Published var timingOffset: Double = 0 {
        didSet { UserDefaults.standard.set(timingOffset, forKey: "routeOffset."+routeKey); updateHapticMagnitude() }
    }
    var routeKey: String { AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.uid }.joined(separator:"|") }
    @Published var presets: [LabPreset] = {
        guard let d=UserDefaults.standard.data(forKey:"labPresets"), let p=try? JSONDecoder().decode([LabPreset].self,from:d) else { return [] }; return p
    }()
    func savePreset(_ name: String) {
        presets.append(.init(name:name,tuning:tuning,options:options))
        if let d=try? JSONEncoder().encode(presets) { UserDefaults.standard.set(d,forKey:"labPresets") }
    }
    func apply(_ preset: LabPreset) { tuning=preset.tuning; options=preset.options }
    func saveForSong() {
        if let d=try? JSONEncoder().encode(LabPreset(name:currentTrackName,tuning:tuning,options:options)) { UserDefaults.standard.set(d,forKey:"song."+trackKey) }
    }
    func compare(_ original: Bool) { options = original ? .legacy : LabPlaybackOptions() }
    func cancelGeneration() { generationCancellation.cancel(); generationID=UUID(); pause(); hapticSource=nil; isBuffering=false; isGenerating=false }
    func clearAnalysisCache() {
        stop(); preparedSources=[:]; hapticSource=nil
        let root=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("HapticLabCache")
        generationQueue.async { [weak self] in
            do { if FileManager.default.fileExists(atPath:root.path) { try FileManager.default.removeItem(at:root) } }
            catch { DispatchQueue.main.async { self?.hapticError=error.localizedDescription } }
        }
    }
    func clearSongPreset() { UserDefaults.standard.removeObject(forKey:"song."+trackKey) }
    func exportLab(completion: @escaping (Result<[URL],Error>) -> Void) {
        let snapshot=metrics, source=hapticSource as? HapticEventStore
        let base=currentAudioURL?.deletingPathExtension().lastPathComponent ?? "experiment"
        DispatchQueue.global(qos:.utility).async {
            do {
                let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Export-"+UUID().uuidString)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                let report=folder.appendingPathComponent("diagnostics.json")
                try JSONEncoder().encode(snapshot).write(to:report)
                var urls=[report]
                if let store=source, store.isComplete {
                    let ahap=folder.appendingPathComponent(base+"_haptic.ahap")
                    try store.exportAHAP(to:ahap); urls.append(ahap)
                }
                DispatchQueue.main.async { completion(.success(urls)) }
            } catch { DispatchQueue.main.async { completion(.failure(error)) } }
        }
    }
    private func regenerate() {
        guard let audio=currentAudioURL else { return }
        let resume=isPlaying || isStarting || playWhenLoaded
        pause(); playWhenLoaded=resume
        generationCancellation.cancel(); generationID=UUID()
        if let cached=preparedSources[options.detector] {
            hapticSource=cached; isBuffering=false; isGenerating=false; metrics.cacheHit=true
            metrics.generatedAudioSeconds=duration
            if resume { playWhenLoaded=false; play() }; return
        }
        generationCancellation=GenerationCancellation()
        let cancellation=generationCancellation, id=UUID(), detector=options.detector, length=duration
        generationID=id; hapticSource=nil; isBuffering=true; isGenerating=true; metrics=LabMetrics()
        let companion=companionURL
        generationQueue.async { [weak self] in
            do {
                try LabGenerationService.prepare(audio:audio,companion:companion,detector:detector,duration:length,cancellation:cancellation,ready:{ store,hit in
                    DispatchQueue.main.async {
                        guard let self=self,self.generationID==id else { return }
                        self.hapticSource=store; self.metrics.cacheHit=hit
                        self.metrics.batteryAtStart=UIDevice.current.batteryLevel
                    }
                },progress:{ available,elapsed in
                    DispatchQueue.main.async {
                        guard let self=self,self.generationID==id else { return }
                        if self.hapticSource?.isComplete == true {
                            self.isGenerating=false; self.preparedSources[detector]=self.hapticSource
                        }
                        self.metrics.generatedAudioSeconds=available; self.metrics.generationSeconds=elapsed
                        if let store=self.hapticSource as? HapticEventStore { self.metrics.cacheBytes=store.byteCount }
                        if self.bufferReady { self.isBuffering=false; if self.playWhenLoaded { self.playWhenLoaded=false; self.play() } }
                    }
                })
            } catch {
                DispatchQueue.main.async {
                    guard let self=self,self.generationID==id else { return }
                    self.isBuffering=false; self.isGenerating=false; self.playWhenLoaded=false
                    if !cancellation.isCancelled { self.hapticError="Generation failed: \(error.localizedDescription)" }
                }
            }
        }
    }
    private var bufferReady: Bool {
        guard let source=hapticSource else { return false }
        return source.isComplete || source.availableUntil >= min(duration,currentTime+8)
    }
    @Published var hapticError: String?
    private let sessionQueue = DispatchQueue(label: "HapticSync.audio-session", qos: .userInitiated)
    private var activationID = UUID()
    private let loadingQueue = DispatchQueue(label: "HapticSync.track-loading", qos: .userInitiated)
    private var loadingID = UUID()
    private var playWhenLoaded = false
    @Published private(set) var isLoading = false
    @Published private(set) var isStarting = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?

    @Published var isReady: Bool = false
    @Published var isPlaying: Bool = false
    @Published var currentTime: TimeInterval = 0.0
    @Published var duration: TimeInterval = 0.0
    @Published var tuning: HapticTuning = {
        guard let data = UserDefaults.standard.data(forKey: "hapticAdvancedTuningV2"),
              let value = try? JSONDecoder().decode(HapticTuning.self, from: data) else { return HapticTuning() }
        return value
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(tuning) { UserDefaults.standard.set(data, forKey: "hapticAdvancedTuningV2") }
            updateHapticMagnitude()
        }
    }

    @Published var hapticMagnitude: Float = 2.0 {
        didSet {
            updateHapticMagnitude()
        }
    }
    
    @Published var syncHapticWithVolume: Bool = false {
        didSet {
            if syncHapticWithVolume {
                hapticMagnitude = AVAudioSession.sharedInstance().outputVolume * 2.0
            }
        }
    }
    
    private var volumeObservation: NSKeyValueObservation?
    
    var onPlaybackFinished: (() -> Void)?
    var onNextTrack: (() -> Void)?
    var onPreviousTrack: (() -> Void)?
    var currentTrackName: String = "Haptic Sync"
    
    override init() {
        super.init()
        UIDevice.current.isBatteryMonitoringEnabled=true
        timingOffset=UserDefaults.standard.double(forKey:"routeOffset."+routeKey)
        setupSessionNotifications()
        setupRemoteCommandCenter()
        setupVolumeObservation()
    }
    
    private func setupVolumeObservation() {
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) { [weak self] session, _ in
            let volume = session.outputVolume
            DispatchQueue.main.async {
                guard let self = self, self.syncHapticWithVolume else { return }
                self.hapticMagnitude = volume * 2
            }
        }
    }

    private func setupSessionNotifications() {
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            self?.pause()
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            self?.timingOffset=UserDefaults.standard.double(forKey:"routeOffset."+(self?.routeKey ?? ""))
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            self?.pause()
        }
    }

    deinit {
        if let observer = interruptionObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = routeObserver { NotificationCenter.default.removeObserver(observer) }
        timer?.invalidate()
    }

    private func updateHapticMagnitude() {
        // Curves control the envelope; strength scales the underlying event.
        // Coalesce slider movement instead of rebuilding on every touch sample.
        strengthRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshHaptics() }
        strengthRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func stopHaptics() {
        hapticPlaybackID = UUID()
        hapticScheduler.stop()
    }

    private func scheduleHaptics(offset: Double, engineStart: Double) {
        guard hapticsEnabled, let source = hapticSource, let engine = hapticEngine else { return }
        guard hapticMagnitude > 0 else { stopHaptics(); return }
        let playbackID = UUID()
        hapticPlaybackID = playbackID
        var reportedMisses=0
        hapticScheduler.start(source: source, engine: engine, offset: offset, duration: duration,
                              engineStart: engineStart + timingOffset/1000, gain: Double(hapticMagnitude) / 2, tuning: tuning, options: options,
                              onMetrics: { [weak self] misses,build in
                                guard let self=self,self.hapticPlaybackID==playbackID else { return }
                                self.metrics.schedulingMisses += max(0,misses-reportedMisses); reportedMisses=misses
                                self.metrics.longestBuildMilliseconds=max(self.metrics.longestBuildMilliseconds,build)
                              },
                              onStarved: { [weak self] in guard let self=self,self.hapticPlaybackID==playbackID else { return }; self.pause(); self.isBuffering=true; self.playWhenLoaded=true; if self.bufferReady { self.isBuffering=false; self.playWhenLoaded=false; self.play() } }) { [weak self] message in
            guard let self = self, self.hapticPlaybackID == playbackID else { return }
            self.hapticError = message
        }
    }

    private func refreshHaptics() {
        guard isPlaying, hapticsEnabled, let audio = audioPlayer, let engine = hapticEngine else { return }
        do {
            try engine.start()
            let delay = 0.15 + max(0,-timingOffset/1000)
            scheduleHaptics(offset: audio.currentTime + delay, engineStart: engine.currentTime + delay)
        } catch { hapticError = "Couldn't update haptics: \(error.localizedDescription)" }
    }

    private func setupRemoteCommandCenter() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
        commandCenter.playCommand.addTarget { [weak self] event in
            DispatchQueue.main.async { self?.play() }
            return .success
        }
        
        commandCenter.pauseCommand.addTarget { [weak self] event in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        
        commandCenter.nextTrackCommand.addTarget { [weak self] event in
            DispatchQueue.main.async { self?.onNextTrack?() }
            return .success
        }
        
        commandCenter.previousTrackCommand.addTarget { [weak self] event in
            DispatchQueue.main.async { self?.onPreviousTrack?() }
            return .success
        }
        
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let event = event as? MPChangePlaybackPositionCommandEvent {
                let time = event.positionTime
                DispatchQueue.main.async { self?.seek(to: time) }
                return .success
            }
            return .commandFailed
        }
    }
    
    private func updateNowPlayingInfo() {
        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = currentTrackName
        
        if let audioPlayer = audioPlayer {
            nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = audioPlayer.currentTime
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = audioPlayer.duration
            nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = audioPlayer.isPlaying ? 1.0 : 0.0
        }
        
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
    
    /// Initializes the CoreHaptics engine
    private func setupHapticEngine() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else {
            print("Device does not support haptics.")
            return
        }
        
        do {
            let session = AVAudioSession.sharedInstance()
            hapticEngine = try CHHapticEngine(audioSession: session)
            
            // Disable auto shutdown to keep the engine alive in the background
            hapticEngine?.isAutoShutdownEnabled = false
            
            hapticEngine?.resetHandler = { [weak self] in
                DispatchQueue.main.async {
                    self?.stopHaptics()
                    self?.refreshHaptics()
                }
            }

            hapticEngine?.stoppedHandler = { reason in
                print("Haptic engine stopped for reason: \(reason.rawValue)")
            }
            
            try hapticEngine?.start()
        } catch {
            print("There was an error creating the haptic engine: \(error.localizedDescription)")
        }
    }
    
    /// Loads the main acoustic audio and the generated haptic AHAP file (if available).
    func loadTracks(audioURL: URL, hapticAudioURL: URL?, trackName: String, trackID: String = "") {
        stop()
        preparedSources=[:]
        isReady = false
        duration = 0
        hapticSource = nil
        hapticError = nil
        currentTrackName = trackName
        let request = UUID()
        loadingID = request
        isLoading = true
        loadingQueue.async { [weak self] in
            do {
                let audio = try AVAudioPlayer(contentsOf: audioURL)
                audio.prepareToPlay()
                DispatchQueue.main.async {
                    guard let self = self, self.loadingID == request else { return }
                    self.audioPlayer = audio
                    audio.delegate = self
                    self.currentAudioURL=audioURL
                    self.companionURL=hapticAudioURL
                    self.trackKey=trackID.isEmpty ? audioURL.path : trackID
                    self.duration = audio.duration
                    self.currentTime = 0
                    self.isReady = true
                    self.isLoading = false
                    self.updateNowPlayingInfo()
                    if let data=UserDefaults.standard.data(forKey:"song."+self.trackKey), let preset=try? JSONDecoder().decode(LabPreset.self,from:data) { self.tuning=preset.tuning; self.options=preset.options }
                    self.regenerate()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self, self.loadingID == request else { return }
                    self.audioPlayer = nil
                    self.isLoading = false
                    self.playWhenLoaded = false
                    self.hapticError = "Couldn't load audio: \(error.localizedDescription)"
                }
            }
        }
    }

    func updateHapticFile(_ url: URL?) {
        companionURL=url
        preparedSources=[:]
        regenerate()
    }

    func updateTrackName(_ name: String) {
        currentTrackName = name
        updateNowPlayingInfo()
    }

    func setHapticsEnabled(_ enabled: Bool) {
        hapticsEnabled = enabled
        if enabled {
            if isPlaying && !bufferReady { pause(); play() } else { refreshHaptics() }
        } else {
            strengthRefresh?.cancel()
            stopHaptics()
            if isBuffering && playWhenLoaded { isBuffering=false; playWhenLoaded=false; play() }
        }
    }

    /// Rebuild from the current offset so seeking into a long pulse preserves
    /// its smooth envelope phase.
    func play() {
        if isLoading { playWhenLoaded = true; return }
        guard isReady, !isPlaying, !isStarting else { return }
        if hapticsEnabled && !bufferReady { isBuffering=true; playWhenLoaded=true; if !isGenerating { regenerate() }; return }
        isStarting = true
        let request = UUID()
        activationID = request
        sessionQueue.async { [weak self] in
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
                DispatchQueue.main.async {
                    guard let self = self, self.activationID == request else { return }
                    self.isStarting = false
                    if self.hapticEngine == nil { self.setupHapticEngine() }
                    self.beginPlayback()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self, self.activationID == request else { return }
                    self.isStarting = false
                    self.hapticError = "Couldn't activate audio: \(error.localizedDescription)"
                }
            }
        }
    }

    private func beginPlayback() {
        guard isReady, !isPlaying, let audioPlayer = audioPlayer else { return }
        do { try hapticEngine?.start() }
        catch { hapticError = "Playing audio only: \(error.localizedDescription)" }
        let delay = 0.15 + max(0,-timingOffset/1000)
        let audioStart = audioPlayer.deviceCurrentTime + delay
        let engineStart = (hapticEngine?.currentTime ?? 0) + delay
        scheduleHaptics(offset: audioPlayer.currentTime, engineStart: engineStart)
        guard audioPlayer.play(atTime: audioStart) else { stopHaptics(); return }
        isPlaying = true
        startTimer()
        updateNowPlayingInfo()
    }

    /// Pauses playback
    func pause() {
        playWhenLoaded = false
        activationID = UUID()
        isStarting = false
        strengthRefresh?.cancel()
        audioPlayer?.pause()
        stopHaptics()
        isPlaying = false
        stopTimer()
        updateNowPlayingInfo()
    }
    
    /// Stops playback
    func stop() {
        generationCancellation.cancel(); generationID=UUID(); isBuffering=false; isGenerating=false; loopStart=nil
        loadingID = UUID()
        isLoading = false
        playWhenLoaded = false
        activationID = UUID()
        isStarting = false
        strengthRefresh?.cancel()
        audioPlayer?.stop()
        audioPlayer?.currentTime = 0
        stopHaptics()
        isPlaying = false
        self.currentTime = 0
        stopTimer()
        updateNowPlayingInfo()
    }
    
    /// Seeks to a specific time
    func seek(to time: TimeInterval) {
        guard let audioPlayer = audioPlayer else { return }
        
        let wasPlaying = isPlaying || isStarting || playWhenLoaded
        if wasPlaying {
            pause()
        }
        
        let clampedTime = max(0, min(time, duration))
        audioPlayer.currentTime = clampedTime
        
        // play() reconstructs the remaining pattern at this offset.

        self.currentTime = clampedTime
        updateNowPlayingInfo()
        
        if wasPlaying {
            play()
        }
    }
    
    private func startTimer() {
        timer?.invalidate()
        timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self, let audioPlayer = self.audioPlayer else { return }
            self.currentTime = audioPlayer.currentTime
            self.metrics.thermalState=ProcessInfo.processInfo.thermalState.rawValue
            self.metrics.route=self.routeKey
            var info=mach_task_basic_info()
            var count=mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size/MemoryLayout<natural_t>.size)
            let result=withUnsafeMutablePointer(to:&info) { pointer in
                pointer.withMemoryRebound(to:integer_t.self,capacity:Int(count)) { task_info(mach_task_self_,task_flavor_t(MACH_TASK_BASIC_INFO),$0,&count) }
            }
            if result == KERN_SUCCESS { self.metrics.residentMegabytes=Double(info.resident_size)/1_000_000 }
            self.metrics.batteryLevel=UIDevice.current.batteryLevel
            self.metrics.sessionSeconds += 0.1
            if let start=self.loopStart, self.currentTime >= min(self.duration,start+10) { self.seek(to:start) }
        }
        if let timer = timer { RunLoop.main.add(timer, forMode: .common) }
    }
    
    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
    
    // MARK: - AVAudioPlayerDelegate
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        print("Audio finished playing.")
        isPlaying = false
        stopTimer()
        strengthRefresh?.cancel()
        stopHaptics()

        onPlaybackFinished?()
    }
}
