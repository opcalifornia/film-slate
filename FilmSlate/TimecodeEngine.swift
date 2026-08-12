import Foundation

/// Frame rates selectable from the slate's FPS box.
enum FrameRate: String, CaseIterable, Identifiable, Codable {
    case fps24 = "24"
    case fps23_976 = "23.976"
    case fps25 = "25"
    case fps29_97 = "29.97"
    case fps30 = "30"

    var id: String { rawValue }

    /// Nominal frame count used for HH:MM:SS:FF rollover math (the counting rate).
    var nominalFrames: Int {
        switch self {
        case .fps24, .fps23_976: return 24
        case .fps25: return 25
        case .fps29_97, .fps30: return 30
        }
    }

    /// Real-world frames-per-second used to convert wall-clock elapsed time into frame counts.
    var realFrameRate: Double {
        switch self {
        case .fps24: return 24.0
        case .fps23_976: return 24000.0 / 1001.0
        case .fps25: return 25.0
        case .fps29_97: return 30000.0 / 1001.0
        case .fps30: return 30.0
        }
    }

    /// Only 29.97 conventionally runs as drop-frame timecode in this slate.
    var isDropFrame: Bool { self == .fps29_97 }

    var displayName: String {
        switch self {
        case .fps29_97: return "29.97 DF"
        default: return rawValue
        }
    }
}

/// A single HH:MM:SS:FF timecode value tied to the frame rate it was counted in.
struct Timecode: Equatable, Codable {
    var hours: Int
    var minutes: Int
    var seconds: Int
    var frames: Int
    var frameRate: FrameRate

    static func zero(frameRate: FrameRate) -> Timecode {
        Timecode(hours: 0, minutes: 0, seconds: 0, frames: 0, frameRate: frameRate)
    }

    /// The same clock reading reinterpreted under a different frame rate (used when the
    /// operator changes FPS mid-shoot and the display should keep counting from what's on screen).
    func reinterpreted(at newFrameRate: FrameRate) -> Timecode {
        Timecode(
            hours: hours,
            minutes: minutes,
            seconds: seconds,
            frames: min(frames, newFrameRate.nominalFrames - 1),
            frameRate: newFrameRate
        )
    }

    /// "HH:MM:SS:FF", using a semicolon before the frames field for drop-frame rates.
    var formatted: String {
        let separator = frameRate.isDropFrame ? ";" : ":"
        return String(format: "%02d:%02d:%02d%@%02d", hours, minutes, seconds, separator, frames)
    }
}

/// Pure frame-count <-> timecode conversion, including SMPTE drop-frame compensation for 29.97.
enum TimecodeMath {
    /// Converts an absolute frame count into an HH:MM:SS:FF timecode.
    static func timecode(fromFrameNumber rawFrameNumber: Int, frameRate: FrameRate) -> Timecode {
        let fps = frameRate.nominalFrames
        var frameNumber = max(0, rawFrameNumber)

        if frameRate.isDropFrame {
            // Standard SMPTE 29.97 drop-frame compensation: skip frame numbers :00 and :01 at the
            // start of every minute except every 10th minute, keeping the displayed clock aligned
            // with real elapsed time despite counting at a nominal 30 frames/second.
            let framesPer10Minutes = 17982
            let framesPerMinute = 1798
            let d = frameNumber / framesPer10Minutes
            var m = frameNumber % framesPer10Minutes
            if m < 2 { m += 2 }
            frameNumber = frameNumber + 18 * d + 2 * ((m - 2) / framesPerMinute)
        }

        let framesPerHour = fps * 3600
        let framesPerMinuteNominal = fps * 60
        let hours = (frameNumber / framesPerHour) % 24
        let minutes = (frameNumber / framesPerMinuteNominal) % 60
        let seconds = (frameNumber / fps) % 60
        let frames = frameNumber % fps
        return Timecode(hours: hours, minutes: minutes, seconds: seconds, frames: frames, frameRate: frameRate)
    }

    /// Converts an HH:MM:SS:FF timecode into an absolute frame count.
    static func frameNumber(from timecode: Timecode) -> Int {
        let fps = timecode.frameRate.nominalFrames
        var frameNumber = fps * 3600 * timecode.hours
            + fps * 60 * timecode.minutes
            + fps * timecode.seconds
            + timecode.frames

        if timecode.frameRate.isDropFrame {
            let totalMinutes = timecode.hours * 60 + timecode.minutes
            let dropFrames = 2
            frameNumber -= dropFrames * (totalMinutes - totalMinutes / 10)
        }
        return frameNumber
    }
}

/// Free-run timecode generator modeled on Denecke SB-T behavior: the clock is derived from a
/// stored reference instant plus real elapsed wall-clock time on every read, so it is
/// drift-corrected and immediately self-correcting across backgrounding, suspension, or
/// frame-rate changes rather than accumulating error by incrementing a counter each tick.
@MainActor
final class TimecodeEngine: ObservableObject {
    @Published private(set) var currentTimecode: Timecode

    @Published var frameRate: FrameRate {
        didSet {
            guard frameRate != oldValue else { return }
            // Keep the numbers on screen continuous: reinterpret what's currently displayed
            // under the new rate and re-anchor to "now" so it keeps rolling forward smoothly.
            let reinterpreted = currentTimecode.reinterpreted(at: frameRate)
            anchorDate = Date()
            anchorFrameNumber = TimecodeMath.frameNumber(from: reinterpreted)
            persistState()
            recompute()
        }
    }

    /// The wall-clock instant the anchor frame number corresponds to.
    private var anchorDate: Date
    /// The absolute frame count at `anchorDate`. Every read derives from `(now - anchorDate)`.
    private var anchorFrameNumber: Int
    private var clockTask: Task<Void, Never>?

    private enum DefaultsKey {
        static let anchorDate = "TimecodeEngine.anchorDate"
        static let anchorFrameNumber = "TimecodeEngine.anchorFrameNumber"
        static let frameRate = "TimecodeEngine.frameRate"
    }

    init() {
        let defaults = UserDefaults.standard
        let savedFrameRate = defaults.string(forKey: DefaultsKey.frameRate).flatMap(FrameRate.init(rawValue:)) ?? .fps24
        frameRate = savedFrameRate

        if let savedAnchorDate = defaults.object(forKey: DefaultsKey.anchorDate) as? Date {
            // Resume the same free-running clock that was already counting, so relaunching the
            // app never resets or jumps the timecode.
            anchorDate = savedAnchorDate
            anchorFrameNumber = defaults.integer(forKey: DefaultsKey.anchorFrameNumber)
        } else {
            anchorDate = Date()
            anchorFrameNumber = 0
        }

        currentTimecode = Timecode.zero(frameRate: savedFrameRate)
        persistState()
        recompute()
        startClock()
    }

    deinit {
        clockTask?.cancel()
    }

    /// Frame-accurate timecode at an arbitrary instant, derived fresh from the anchor every call.
    /// Used both for the live display and for stamping the exact moment a clap was detected.
    func timecode(at date: Date) -> Timecode {
        let elapsedSeconds = date.timeIntervalSince(anchorDate)
        let elapsedFrames = Int((elapsedSeconds * frameRate.realFrameRate).rounded())
        let frameNumber = anchorFrameNumber + elapsedFrames
        return TimecodeMath.timecode(fromFrameNumber: frameNumber, frameRate: frameRate)
    }

    /// Manually sets the running clock to a specific HH:MM:SS:FF (JAM SYNC keypad entry).
    func jamSync(to timecode: Timecode) {
        anchorDate = Date()
        anchorFrameNumber = TimecodeMath.frameNumber(from: timecode.reinterpreted(at: frameRate))
        persistState()
        recompute()
    }

    /// Stub for future external jam-sync sources (Bluetooth timecode receivers, LTC-over-audio
    /// input, etc). Wire a hardware/BLE reader to call this with the timecode it reports.
    func jamSyncFromExternalSource(timecode: Timecode) {
        jamSync(to: timecode)
    }

    /// Forces an immediate recompute, e.g. right after returning from the background, so the
    /// displayed value snaps to the correct instant rather than waiting for the next clock tick.
    func refreshNow() {
        recompute()
    }

    private func recompute() {
        currentTimecode = timecode(at: Date())
    }

    private func startClock() {
        clockTask?.cancel()
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.recompute()
                try? await Task.sleep(nanoseconds: 1_000_000_000 / 30)
            }
        }
    }

    private func persistState() {
        let defaults = UserDefaults.standard
        defaults.set(anchorDate, forKey: DefaultsKey.anchorDate)
        defaults.set(anchorFrameNumber, forKey: DefaultsKey.anchorFrameNumber)
        defaults.set(frameRate.rawValue, forKey: DefaultsKey.frameRate)
    }
}
