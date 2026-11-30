import Foundation

// Algorithm versions participate in the cache key; changing detection cannot
// silently reuse a pattern from an older implementation.
enum LabDetector: String, Codable, CaseIterable, Identifiable {
    case baseline, experimental
    var id: String { rawValue }
    var title: String { self == .baseline ? "Original" : "HPSS + pitch" }
    var version: String { self == .baseline ? "baseline-stream-v1" : "hpss-periodicity-v1" }
}
enum LabSolo: String, Codable, CaseIterable, Identifiable {
    case all = "All layers", thuds = "Thuds", vibration = "Vibration", kicks = "Kicks"
    var id: String { rawValue }
}
enum LabPulseMapping: String, Codable, CaseIterable, Identifiable {
    case literal = "One per cycle", reduced = "Reduced rapid pulses"
    var id: String { rawValue }
}
struct LabPlaybackOptions: Codable, Equatable {
    var detector: LabDetector = .experimental
    var solo: LabSolo = .all
    var softLimiter = true
    var sharedHeadroom = true
    var kickBody = true
    var pulseMapping: LabPulseMapping = .reduced
    static let legacy = LabPlaybackOptions(detector: .baseline, softLimiter: false,
                                           sharedHeadroom: false, kickBody: false, pulseMapping: .literal)
}
struct LabPreset: Codable, Identifiable {
    var id = UUID()
    var name: String
    var tuning: HapticTuning
    var options: LabPlaybackOptions
}
struct LabMetrics: Codable {
    var generationSeconds = 0.0
    var generatedAudioSeconds = 0.0
    var cacheBytes: Int64 = 0
    var cacheHit = false
    var schedulingMisses = 0
    var longestBuildMilliseconds = 0.0
    var residentMegabytes = 0.0
    var thermalState = 0
    var batteryLevel: Float = -1
    var batteryAtStart: Float = -1
    var sessionSeconds = 0.0
    var route = ""
}

/// Fixed-capacity history with chronological access and no front removal.
struct SampleRing {
    private var values: [Float]
    private var cursor = 0
    private(set) var count = 0
    init(capacity: Int) { values = Array(repeating: 0, count: capacity) }
    mutating func append(_ x: Float) {
        values[cursor] = x; cursor = (cursor + 1) % values.count
        count = min(count + 1, values.count)
    }
    func copy(into output: inout [Float]) {
        if output.count != values.count { output = Array(repeating: 0, count: values.count) }
        let start = count == values.count ? cursor : 0
        for i in values.indices { output[i] = i < count ? values[(start+i) % values.count] : 0 }
    }
}
