import Foundation
import CoreHaptics

/// Half-open windows: an attack on a boundary belongs only to the next chunk.
struct HapticChunkTimeline {
    let duration: Double
    let anchorTrack: Double
    let anchorEngine: Double
    private(set) var next: Double
    let chunkLength = 2.0
    let lookAhead = 6.0
    init(offset: Double, duration: Double, engineStart: Double) {
        anchorTrack = offset; anchorEngine = engineStart; next = offset; self.duration = duration
    }
    mutating func windows(engineNow: Double, availableUntil: Double? = nil) -> [(start: Double, end: Double, deadline: Double)] {
        let trackNow = anchorTrack + engineNow - anchorEngine
        // If the process was suspended, skip missed beats instead of replaying them.
        if next < trackNow { next = min(duration, trackNow + 0.08) }
        let available = min(duration,availableUntil ?? duration)
        let horizon = min(available, max(anchorTrack, trackNow) + lookAhead)
        var result: [(Double, Double, Double)] = []
        while next < horizon {
            let end = min(duration, next + chunkLength)
            if end > available { break }
            result.append((next, end, anchorEngine + next - anchorTrack))
            next = end
        }
        return result
    }
}

/// Owns all native players on one serial queue, separate from UI run-loop timers.
final class HapticChunkScheduler {
    private let queue = DispatchQueue(label: "HapticSync.haptic-scheduler", qos: .userInitiated)
    private struct Chunk {
        let start: Double
        let end: Double
        let players: [CHHapticAdvancedPatternPlayer]
    }
    private var chunks: [Chunk] = []
    private var retiring: [Chunk] = []
    private var timer: DispatchSourceTimer?
    private var revision = UUID()

    func start(source: HapticWindowSource, engine: CHHapticEngine, offset: Double,
               duration: Double, engineStart: Double, gain: Double, tuning: HapticTuning = HapticTuning(), options: LabPlaybackOptions = .legacy,
               onMetrics: @escaping (Int, Double) -> Void = { _,_ in },
               onStarved: @escaping () -> Void = {},
               onError: @escaping (String) -> Void) {
        queue.async {
            self.revision = UUID()
            let revision = self.revision
            self.timer?.cancel(); self.timer = nil
            // Preserve the old playing bed until the new window starts. Future
            // queued chunks must be cancelled, not left to start after the swap.
            for chunk in self.chunks {
                for player in chunk.players {
                    if chunk.start >= engineStart { try? player.cancel() }
                    else { try? player.stop(atTime: engineStart) }
                }
            }
            self.retiring += self.chunks.filter { $0.start < engineStart }.map {
                Chunk(start: $0.start, end: min($0.end, engineStart), players: $0.players)
            }
            self.chunks = []
            var misses = 0
            var longestBuild = 0.0
            var timeline = HapticChunkTimeline(offset: offset, duration: duration, engineStart: engineStart)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(25))
            timer.setEventHandler { [weak self] in
                guard let self = self, self.revision == revision else { return }
                let now = engine.currentTime
                self.chunks.removeAll { $0.end + 0.25 < now }
                self.retiring.removeAll { $0.end + 0.25 < now }
                do {
                    let available = source.isComplete ? duration : max(0,source.availableUntil-1.5)
                    let trackNow = offset + now-engineStart
                    if !source.isComplete && available-trackNow < 0.5 {
                        self.revision = UUID(); self.cancelAll()
                        DispatchQueue.main.async { onStarved() }; return
                    }
                    for window in timeline.windows(engineNow: now, availableUntil: available) {
                        let buildBegan = Date()
                        let envelope = try source.window(from:window.start,to:window.end)
                        var start = window.start
                        var deadline = window.deadline
                        var plan = envelope.render(waveform: .thuds, offset: start, duration: duration,
                                                 gain: gain, windowEnd: window.end, tuning: tuning, options: options)
                        var players = try self.players(plan, engine: engine)
                        if deadline <= engine.currentTime {
                            misses += 1
                            for player in players { try? player.cancel() }
                            let now = engine.currentTime
                            start += now - deadline + 0.08
                            deadline = now + 0.08
                            guard start < window.end else { continue }
                            plan = envelope.render(waveform: .thuds, offset: start, duration: duration,
                                                 gain: gain, windowEnd: window.end, tuning: tuning, options: options)
                            players = try self.players(plan, engine: engine)
                        }
                        guard deadline > engine.currentTime else {
                            misses += 1
                            for player in players { try? player.cancel() }
                            continue
                        }
                        for player in players {
                            player.completionHandler = { [weak self] error in
                                guard let error = error else { return }
                                self?.queue.async { [weak self] in
                                    guard let self = self, self.revision == revision else { return }
                                    self.revision = UUID()
                                    self.cancelAll()
                                    DispatchQueue.main.async { onError("Haptics stopped: \(error.localizedDescription)") }
                                }
                            }
                        }
                        do { for player in players { try player.start(atTime: deadline) } }
                        catch { for player in players { try? player.cancel() }; throw error }
                        longestBuild = max(longestBuild,Date().timeIntervalSince(buildBegan)*1000)
                        let reportedMisses = misses, reportedBuild = longestBuild
                        DispatchQueue.main.async { onMetrics(reportedMisses,reportedBuild) }
                        self.chunks.append(.init(start: deadline,
                            end: deadline + window.end-start, players: players))
                    }
                    if timeline.next >= duration && self.chunks.isEmpty {
                        self.timer?.cancel(); self.timer = nil
                    }
                } catch {
                    self.revision = UUID()
                    self.cancelAll()
                    DispatchQueue.main.async { onError("Haptic scheduling stopped: \(error.localizedDescription)") }
                }
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() { queue.async { self.revision = UUID(); self.cancelAll() } }
    private func cancelAll() {
        timer?.cancel(); timer = nil
        for chunk in chunks + retiring { for player in chunk.players { try? player.cancel() } }
        chunks = []; retiring = []
    }
    deinit { timer?.cancel(); for chunk in chunks + retiring { for player in chunk.players { try? player.cancel() } } }

    private func players(_ plan: HapticPlaybackPlan, engine: CHHapticEngine) throws -> [CHHapticAdvancedPatternPlayer] {
        var made: [CHHapticAdvancedPatternPlayer] = []
        do {
            // Preserve isolation: envelope controls never affect bass or kicks.
            for layer in [plan.bass, plan.pulses, plan.impacts, plan.kicks, plan.kickBodies] where !layer.events.isEmpty {
                let events = layer.events.map { e in
                    CHHapticEvent(eventType: e.isTransient ? .hapticTransient : .hapticContinuous,
                        parameters: [.init(parameterID: .hapticIntensity, value: Float(e.intensity)),
                                     .init(parameterID: .hapticSharpness, value: Float(e.sharpness))],
                        relativeTime: e.time, duration: e.duration)
                }
                let pattern: CHHapticPattern
                if layer.curves.isEmpty { pattern = try CHHapticPattern(events: events, parameters: []) }
                else {
                    let curves = layer.curves.map { curve in
                        CHHapticParameterCurve(parameterID: .hapticIntensityControl,
                            controlPoints: curve.points.map { .init(relativeTime: $0.time, value: Float($0.value)) }, relativeTime: curve.time)
                    }
                    pattern = try CHHapticPattern(events: events, parameterCurves: curves)
                }
                made.append(try engine.makeAdvancedPlayer(with: pattern))
            }
        } catch { for player in made { try? player.cancel() }; throw error }
        return made
    }
}
