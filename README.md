# film-slate

A SwiftUI iPad app that acts as the informational face of a digital clapboard/slate: free-run
timecode, jam sync, automatic clap-detection sync via the microphone, and a per-take log with
CSV export. This repo contains only the *display/logic* side — the physical black-and-white
clapper stick is expected to be a separate mechanical part mounted on the iPad case.

## Requirements

- Xcode 15 or later (Xcode 16 recommended)
- iOS 17.0+ deployment target
- iPad Pro 11" or 12.9" (or any iPad running iOS 17+)
- No third-party dependencies — everything is built on SwiftUI, AVFoundation, and SwiftData

## Opening the project

Open `FilmSlate.xcodeproj` in Xcode, select the `FilmSlate` scheme, and run on a physical iPad
(the microphone-based clap detector needs a real mic — the Simulator won't hear anything). Rotate
to landscape; the app is locked to landscape and renders edge-to-edge with no system chrome.

## Project layout

- `TimecodeEngine.swift` — `FrameRate`, `Timecode`, `TimecodeMath` (SMPTE drop-frame conversion),
  and `TimecodeEngine`, a free-run, drift-corrected timecode generator (Denecke SB-T style): every
  read is derived from a stored anchor date + frame count plus real elapsed wall-clock time, not
  an incrementing counter, so it self-corrects across backgrounding/foregrounding. Includes
  `jamSyncFromExternalSource(timecode:)` as a stub for a future Bluetooth/LTC receiver.
- `ClapDetector.swift` — `ClapOnsetDetector` (a lock-free, real-time-safe dual-envelope transient
  detector: a fast envelope tracks the clap's attack, a slow envelope tracks the ambient noise
  floor, and an onset fires when the fast envelope spikes well above the floor) plus
  `ClapDetector`, which owns the `AVAudioEngine` mic tap, converts the detected sample offset into
  a wall-clock `Date` via the audio buffer's own mach host-time (not the UI thread's clock), and
  exposes `clapSensitivity` and `forceSyncNow()`.
- `TakeLogStore.swift` — the SwiftData `@Model` (`TakeLogEntry`) and `TakeLogStore`, which logs
  every clap/force-sync against the current Roll/Scene/Take, supports toggling NG on the most
  recent take, and exports the log as CSV.
- `SlateView.swift` — the full slate face UI: the CAM/SYNC/FPS status row, a custom-drawn
  seven-segment LED timecode readout (real segment shapes, not a font, so unlit segments stay
  faintly visible like a real slate), the ROLL/SCENE/TAKE tiles, the PROD/Director/Camera/Date
  rows, and all the tap-to-edit sheets (jam sync keypad, FPS picker, text/date editors, and a
  settings sheet for sensitivity/force-sync/take log/CSV export).
- `FilmSlateApp.swift` — app entry point; wires up the SwiftData model container and the
  always-dark, chrome-free `WindowGroup`.

## Interacting with the slate face

The face is deliberately chrome-free, so a few controls are reached by gesture rather than a
toolbar:

- **CAM box**: tap to toggle the checkmark; long-press (0.5s) to rename the camera label.
- **SYNC box**: tap opens the JAM SYNC keypad (enter HH:MM:SS:FF, tap SET); long-press (0.5s)
  triggers **Force Sync Now** as a fallback for loud sets where the audio cue might be missed.
  It also flashes red for a moment and shows a "SYNC" banner whenever a clap is detected.
- **FPS box**: tap to pick 24 / 23.976 / 25 / 29.97 (drop-frame) / 30.
- **ROLL / SCENE / TAKE tiles**: tap to edit.
- **PROD / Director / Camera / Date rows**: tap to edit.
- **Gear icon** (bottom-right corner of the chalk area): opens Slate Settings — mic
  arm/disarm, the clap sensitivity slider, Force Sync Now, the take log with the "Mark Last Take
  NG" toggle, and CSV export/share.

## Notes and caveats

- This was built and reviewed in an environment without access to Xcode/macOS, so the project
  file and all Swift sources were hand-assembled and checked for structural/API correctness
  (balanced braces, matching signatures, consistent types across files) but have **not** been
  compiled. Please build once in Xcode before relying on it; if anything doesn't compile it's
  most likely a small signature mismatch that Xcode's fix-its will resolve quickly.
- The app requests microphone permission on first launch (`NSMicrophoneUsageDescription` is set)
  and arms clap detection automatically once granted.
- `Info.plist` is hand-written and used directly (`GENERATE_INFOPLIST_FILE = NO`) — it already
  contains the mic usage string, landscape-only orientation lock, `UIRequiresFullScreen`, hidden
  status bar, and `UIBackgroundModes: audio` so mic monitoring can continue if the app is briefly
  backgrounded.
- No app icon image is bundled (`AppIcon.appiconset` has an empty 1024×1024 slot) — drop one in
  before shipping to the App Store.
