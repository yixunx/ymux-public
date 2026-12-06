import Foundation

/// Timestamps along a goal switch, for the goal-switch probe (#268,
/// `YMUX_PERF_GOALSWITCH`). Recording is off unless the probe turns it on, and
/// release builds without `YMUX_PROBE` compile every call to nothing.
@MainActor enum PerfMarks {
    #if DEBUG || YMUX_PROBE
    static var recording = false
    private(set) static var marks: [(name: String, at: Double)] = []
    static func take() -> [(name: String, at: Double)] { defer { marks.removeAll() }; return marks }
    #endif
    @inline(__always) static func mark(_ name: @autoclosure () -> String) {
        #if DEBUG || YMUX_PROBE
        if recording { marks.append((name(), ProcessInfo.processInfo.systemUptime)) }
        #endif
    }
}
