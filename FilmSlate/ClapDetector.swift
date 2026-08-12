import Foundation
import AVFoundation
import Darwin
import UIKit

/// Real-time onset (transient) detector for a physical clapperboard smack.
///
/// This is intentionally *not* actor-isolated: `ingest(_:frameCount:)` is called directly from
/// AVAudioEngine's real-time render thread, which must never block on locks, allocate, or hop
/// onto Swift concurrency actors. `sensitivity` and `sampleRate` are simple word-sized stores
/// written only from the main thread (before the engine starts, or via the sensitivity slider)
/// and read from the render thread; that's the same "benign race on a plain scalar" tradeoff
/// most real-time audio code makes rather than paying for full lock-free atomics here.
final class ClapOnsetDetector: @unchecked Sendable {
    /// 0...1, higher = more sensitive (fires on quieter/softer claps).
    var sensitivity: Double = 0.5
    var sampleRate: Double = 44100

    private var fastEnvelope: Float = 0
    private var slowEnvelope: Float = 0
    private var refractoryFramesRemaining: Int = 0

    /// Fast envelope reacts almost instantly to a transient (models the clap's attack).
    private let fastAttackCoefficient: Float = 0.6
    private let fastReleaseCoefficient: Float = 0.1
    /// Slow envelope tracks the ambient noise floor so loud-but-steady set noise doesn't false-trigger.
    private let slowAttackCoefficient: Float = 0.002
    private let slowReleaseCoefficient: Float = 0.002
    private let absoluteFloor: Float = 0.02
    private let refractorySeconds: Double = 0.25

    /// Feeds one audio buffer's samples through the onset detector.
    /// Returns the sample offset (within this buffer) of a detected clap transient, or nil.
    func ingest(samples: UnsafePointer<Float>, frameCount: Int) -> Int? {
        var detectedOffset: Int?
        let refractoryFrameCount = Int(refractorySeconds * sampleRate)
        let thresholdRatio = 8.0 - (Float(min(max(sensitivity, 0), 1)) * 5.8) // sensitivity 0->ratio 8.0, 1->ratio 2.2

        for i in 0..<frameCount {
            let magnitude = abs(samples[i])

            if magnitude > fastEnvelope {
                fastEnvelope += (magnitude - fastEnvelope) * fastAttackCoefficient
            } else {
                fastEnvelope += (magnitude - fastEnvelope) * fastReleaseCoefficient
            }

            let slowRate = magnitude > slowEnvelope ? slowAttackCoefficient : slowReleaseCoefficient
            slowEnvelope += (magnitude - slowEnvelope) * slowRate

            if refractoryFramesRemaining > 0 {
                refractoryFramesRemaining -= 1
                continue
            }

            if fastEnvelope > absoluteFloor && fastEnvelope > slowEnvelope * thresholdRatio {
                if detectedOffset == nil { detectedOffset = i }
                refractoryFramesRemaining = refractoryFrameCount
            }
        }

        return detectedOffset
    }
}

/// Converts between mach absolute host-time ticks and wall-clock `Date`, used to derive a
/// sample-accurate timestamp from an audio buffer's `AVAudioTime`, independent of any jitter
/// on the UI/main thread.
private enum HostTimeConverter {
    static func seconds(toHostTicks seconds: Double) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        guard timebase.numer > 0 else { return 0 }
        let nanos = seconds * 1_000_000_000
        let ticks = nanos * Double(timebase.denom) / Double(timebase.numer)
        return UInt64(max(0, ticks))
    }

    static func date(fromHostTicks hostTime: UInt64) -> Date {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nowTicks = mach_absolute_time()
        let deltaTicks = Double(Int64(bitPattern: hostTime) - Int64(bitPattern: nowTicks))
        let deltaNanos = deltaTicks * Double(timebase.numer) / Double(timebase.denom)
        return Date().addingTimeInterval(deltaNanos / 1_000_000_000)
    }
}

/// Monitors the microphone continuously for a physical clapperboard smack and reports the
/// sample-accurate moment it happened.
@MainActor
final class ClapDetector: ObservableObject {
    @Published private(set) var isArmed = false
    /// Flips true for a few frames when a clap fires, for the SYNC box to flash red.
    @Published private(set) var isFlashing = false
    /// True briefly after a clap/force-sync so the UI can show a "SYNC" confirmation overlay.
    @Published private(set) var showSyncConfirmation = false

    @Published var clapSensitivity: Double = 0.5 {
        didSet {
            let clamped = min(max(clapSensitivity, 0), 1)
            if clamped != clapSensitivity { clapSensitivity = clamped }
            onsetDetector.sensitivity = clamped
        }
    }

    /// Fired with the exact Date of a sync event and whether it was a real detected clap
    /// (`false`) or a manual "Force Sync Now" fallback (`true`).
    var onClapDetected: ((Date, _ isManual: Bool) -> Void)?

    private let audioEngine = AVAudioEngine()
    private let onsetDetector = ClapOnsetDetector()
    private var isTapInstalled = false
    private var flashResetTask: Task<Void, Never>?
    private var confirmationResetTask: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?

    init() {
        onsetDetector.sensitivity = clapSensitivity
        observeAudioSessionNotifications()
    }

    deinit {
        flashResetTask?.cancel()
        confirmationResetTask?.cancel()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }
    }

    /// Requests microphone access. Must be granted before `arm()` can succeed.
    func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            if #available(iOS 17.0, *) {
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    /// Starts continuous mic monitoring ("armed" listening state) and disables auto-lock so the
    /// screen stays awake and audible while the slate is live on set.
    func arm() {
        guard !isArmed else { return }
        do {
            try configureAudioSession()
            try installTapIfNeeded()
            audioEngine.prepare()
            try audioEngine.start()
            isArmed = true
            UIApplication.shared.isIdleTimerDisabled = true
        } catch {
            print("ClapDetector: failed to arm - \(error)")
        }
    }

    func disarm() {
        guard isArmed else { return }
        audioEngine.stop()
        isArmed = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Manual fallback for loud sets where the audio cue might be missed.
    func forceSyncNow() {
        handleSyncEvent(at: Date(), isManual: true)
    }

    /// Re-starts the audio engine if it was armed but got stopped by the system (e.g. after a
    /// phone call interruption or returning from the background). Safe to call unconditionally.
    func resumeIfNeeded() {
        guard isArmed, !audioEngine.isRunning else { return }
        do {
            try configureAudioSession()
            try audioEngine.start()
        } catch {
            print("ClapDetector: failed to resume - \(error)")
        }
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.mixWithOthers, .allowBluetooth, .defaultToSpeaker]
        )
        try session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true, options: [])
    }

    private func installTapIfNeeded() throws {
        guard !isTapInstalled else { return }
        let inputNode = audioEngine.inputNode
        let format = inputNode.inputFormat(forBus: 0)
        onsetDetector.sampleRate = format.sampleRate > 0 ? format.sampleRate : 44100
        let bufferSize: AVAudioFrameCount = 1024

        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format) { [onsetDetector, weak self] buffer, when in
            guard let channelData = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            guard let offset = onsetDetector.ingest(samples: channelData[0], frameCount: frameCount) else { return }

            // Sample-accurate timestamp: the tap buffer's own host-time origin plus the detected
            // sample offset, converted through mach time - not Date() read on the UI thread.
            let sampleRate = when.sampleRate > 0 ? when.sampleRate : onsetDetector.sampleRate
            let offsetSeconds = Double(offset) / sampleRate
            let eventHostTime = when.hostTime &+ HostTimeConverter.seconds(toHostTicks: offsetSeconds)
            let eventDate = HostTimeConverter.date(fromHostTicks: eventHostTime)

            Task { @MainActor [weak self] in
                self?.handleSyncEvent(at: eventDate, isManual: false)
            }
        }
        isTapInstalled = true
    }

    private func handleSyncEvent(at date: Date, isManual: Bool) {
        onClapDetected?(date, isManual)
        flash()
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
    }

    private func flash() {
        isFlashing = true
        showSyncConfirmation = true

        flashResetTask?.cancel()
        flashResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            self?.isFlashing = false
        }

        confirmationResetTask?.cancel()
        confirmationResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            self?.showSyncConfirmation = false
        }
    }

    private func observeAudioSessionNotifications() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: typeValue)
            else { return }

            Task { @MainActor [weak self] in
                if type == .ended {
                    self?.resumeIfNeeded()
                }
            }
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTapInstalled = false
                let wasArmed = self.isArmed
                self.isArmed = false
                if wasArmed { self.arm() }
            }
        }
    }
}
