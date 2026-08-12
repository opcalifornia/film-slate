import SwiftUI
import SwiftData

// MARK: - Palette

private enum SlatePalette {
    static let black = Color.black
    static let chalk = Color(red: 0.94, green: 0.92, blue: 0.85)
    static let ledRed = Color(red: 1.0, green: 0.1, blue: 0.08)
}

// MARK: - View model

/// Glues the timecode engine, clap detector, and take log together with the slate's editable
/// metadata (CAM/ROLL/SCENE/TAKE/PROD/Director/Camera/Date).
@MainActor
final class SlateViewModel: ObservableObject {
    @Published var camLabel: String = "A"
    @Published var camChecked: Bool = false
    @Published var roll: String = "1"
    @Published var scene: String = "1"
    @Published var take: Int = 1
    @Published var prod: String = ""
    @Published var director: String = ""
    @Published var cameraName: String = ""
    @Published var shootDate: Date = Date()

    let timecodeEngine: TimecodeEngine
    let clapDetector: ClapDetector
    let takeLogStore: TakeLogStore

    init(timecodeEngine: TimecodeEngine, clapDetector: ClapDetector, takeLogStore: TakeLogStore) {
        self.timecodeEngine = timecodeEngine
        self.clapDetector = clapDetector
        self.takeLogStore = takeLogStore

        clapDetector.onClapDetected = { [weak self] date, isManual in
            self?.recordSync(at: date, isManual: isManual)
        }
    }

    /// Requests mic access and arms clap detection. Call once when the slate face appears.
    func start() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await self.clapDetector.requestMicrophonePermission()
            guard granted else { return }
            self.clapDetector.arm()
        }
    }

    func handleDidBecomeActive() {
        timecodeEngine.refreshNow()
        clapDetector.resumeIfNeeded()
    }

    func forceSyncNow() {
        clapDetector.forceSyncNow()
    }

    func jamSync(hours: Int, minutes: Int, seconds: Int, frames: Int) {
        let clampedFrames = min(frames, timecodeEngine.frameRate.nominalFrames - 1)
        let tc = Timecode(hours: hours, minutes: minutes, seconds: seconds, frames: clampedFrames, frameRate: timecodeEngine.frameRate)
        timecodeEngine.jamSync(to: tc)
    }

    private func recordSync(at date: Date, isManual: Bool) {
        let tc = timecodeEngine.timecode(at: date)
        takeLogStore.logSync(roll: roll, scene: scene, take: take, timecode: tc, date: date, isManualSync: isManual)
        take = takeLogStore.nextTakeNumber(forScene: scene)
    }
}

// MARK: - Root (wires SwiftData environment -> view model)

struct SlateRootView: View {
    let timecodeEngine: TimecodeEngine
    let clapDetector: ClapDetector

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: SlateViewModel?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let viewModel {
                SlateView(viewModel: viewModel, timecodeEngine: timecodeEngine, clapDetector: clapDetector)
            }
        }
        .onAppear {
            guard viewModel == nil else { return }
            let store = TakeLogStore(modelContext: modelContext)
            let vm = SlateViewModel(timecodeEngine: timecodeEngine, clapDetector: clapDetector, takeLogStore: store)
            viewModel = vm
            vm.start()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            viewModel?.handleDidBecomeActive()
        }
    }
}

// MARK: - Slate face

struct SlateView: View {
    @ObservedObject var viewModel: SlateViewModel
    @ObservedObject var timecodeEngine: TimecodeEngine
    @ObservedObject var clapDetector: ClapDetector

    @State private var activeSheet: ActiveSheet?

    private enum ActiveSheet: String, Identifiable {
        case camLabel, jamSync, fpsPicker, roll, scene, take, prod, director, camera, date, settings
        var id: String { rawValue }
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                topBlackSection
                    .frame(height: geo.size.height * 0.46)
                bottomChalkSection
                    .frame(height: geo.size.height * 0.54)
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .overlay(alignment: .top) {
            if clapDetector.showSyncConfirmation {
                syncConfirmationBanner
                    .padding(.top, 40)
            }
        }
        .animation(.easeOut(duration: 0.2), value: clapDetector.showSyncConfirmation)
        .sheet(item: $activeSheet) { sheet in
            sheetContent(for: sheet)
        }
    }

    // MARK: Top (black) section

    private var topBlackSection: some View {
        VStack(spacing: 4) {
            TopStatusBar(
                camLabel: viewModel.camLabel,
                camChecked: viewModel.camChecked,
                fpsLabel: timecodeEngine.frameRate.displayName,
                isSyncFlashing: clapDetector.isFlashing,
                onTapCam: { viewModel.camChecked.toggle() },
                onLongPressCam: { activeSheet = .camLabel },
                onTapSync: { activeSheet = .jamSync },
                onLongPressSync: { viewModel.forceSyncNow() },
                onTapFPS: { activeSheet = .fpsPicker }
            )
            .padding(.top, 18)
            .padding(.horizontal, 28)

            SevenSegmentClockView(timecode: timecodeEngine.currentTimecode)
                .padding(.horizontal, 30)
                .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    // MARK: Bottom (chalk) section

    private var bottomChalkSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { activeSheet = .roll } label: {
                    SlateTile(label: "ROLL", value: viewModel.roll)
                }
                .buttonStyle(.plain)

                Rectangle().fill(Color.black).frame(width: 2)

                Button { activeSheet = .scene } label: {
                    SlateTile(label: "SCENE", value: viewModel.scene)
                }
                .buttonStyle(.plain)

                Rectangle().fill(Color.black).frame(width: 2)

                Button { activeSheet = .take } label: {
                    SlateTile(label: "TAKE", value: String(viewModel.take))
                }
                .buttonStyle(.plain)
            }
            .frame(height: 128)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1))

            VStack(alignment: .leading, spacing: 0) {
                Button { activeSheet = .prod } label: {
                    InfoRow(label: "PROD:", value: viewModel.prod)
                }
                Button { activeSheet = .director } label: {
                    InfoRow(label: "Director:", value: viewModel.director)
                }
                Button { activeSheet = .camera } label: {
                    InfoRow(label: "Camera:", value: viewModel.cameraName)
                }
                Button { activeSheet = .date } label: {
                    InfoRow(label: "Date:", value: dateFieldText)
                }
            }
            .buttonStyle(.plain)
            .padding(.top, 16)

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button {
                    activeSheet = .settings
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.black.opacity(0.3))
                        .padding(14)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SlatePalette.chalk)
    }

    private var dateFieldText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM / dd / yyyy"
        return formatter.string(from: viewModel.shootDate)
    }

    private var syncConfirmationBanner: some View {
        Text("SYNC")
            .font(.system(size: 34, weight: .black, design: .rounded))
            .tracking(6)
            .foregroundStyle(.white)
            .padding(.horizontal, 28)
            .padding(.vertical, 10)
            .background(Capsule().fill(SlatePalette.ledRed))
            .transition(.opacity.combined(with: .scale))
    }

    // MARK: Sheets

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .camLabel:
            TextEditSheet(title: "Camera Label", initialValue: viewModel.camLabel) { viewModel.camLabel = $0 }
                .presentationDetents([.height(200)])
        case .jamSync:
            JamSyncKeypadSheet(frameRate: timecodeEngine.frameRate) { h, m, s, f in
                viewModel.jamSync(hours: h, minutes: m, seconds: s, frames: f)
            }
            .presentationDetents([.medium])
        case .fpsPicker:
            FPSPickerSheet(current: timecodeEngine.frameRate) { timecodeEngine.frameRate = $0 }
                .presentationDetents([.medium])
        case .roll:
            TextEditSheet(title: "Roll", initialValue: viewModel.roll) { viewModel.roll = $0 }
                .presentationDetents([.height(200)])
        case .scene:
            TextEditSheet(title: "Scene", initialValue: viewModel.scene) { viewModel.scene = $0 }
                .presentationDetents([.height(200)])
        case .take:
            TextEditSheet(title: "Take", initialValue: String(viewModel.take), keyboardType: .numberPad) {
                viewModel.take = Int($0) ?? viewModel.take
            }
            .presentationDetents([.height(200)])
        case .prod:
            TextEditSheet(title: "Production", initialValue: viewModel.prod) { viewModel.prod = $0 }
                .presentationDetents([.height(200)])
        case .director:
            TextEditSheet(title: "Director", initialValue: viewModel.director) { viewModel.director = $0 }
                .presentationDetents([.height(200)])
        case .camera:
            TextEditSheet(title: "Camera", initialValue: viewModel.cameraName) { viewModel.cameraName = $0 }
                .presentationDetents([.height(200)])
        case .date:
            DateEditSheet(date: viewModel.shootDate) { viewModel.shootDate = $0 }
        case .settings:
            SettingsSheet(clapDetector: clapDetector, takeLogStore: viewModel.takeLogStore) {
                viewModel.forceSyncNow()
            }
        }
    }
}

// MARK: - Top status bar (CAM / SYNC / FPS)

private struct TopStatusBar: View {
    let camLabel: String
    let camChecked: Bool
    let fpsLabel: String
    let isSyncFlashing: Bool
    let onTapCam: () -> Void
    let onLongPressCam: () -> Void
    let onTapSync: () -> Void
    let onLongPressSync: () -> Void
    let onTapFPS: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            TopField(label: "CAM", value: camLabel, isCenter: false, boxColor: .black, valueColor: .white, showCheck: camChecked)
                .onTapGesture(perform: onTapCam)
                .simultaneousGesture(longPressGesture(perform: onLongPressCam))
                .frame(maxWidth: .infinity, alignment: .leading)

            TopField(
                label: "SYNC",
                value: "",
                isCenter: true,
                boxColor: isSyncFlashing ? SlatePalette.ledRed : .black,
                valueColor: .white
            )
            .onTapGesture(perform: onTapSync)
            .simultaneousGesture(longPressGesture(perform: onLongPressSync))
            .frame(maxWidth: .infinity)

            TopField(label: "FPS", value: fpsLabel, isCenter: false, boxColor: .black, valueColor: SlatePalette.ledRed)
                .onTapGesture(perform: onTapFPS)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    /// A long-press recognized alongside the tap gesture (via `.simultaneousGesture`) rather than
    /// `.onLongPressGesture`, which can otherwise swallow or delay the plain tap on the same view.
    private func longPressGesture(perform action: @escaping () -> Void) -> some Gesture {
        LongPressGesture(minimumDuration: 0.5).onEnded { _ in action() }
    }
}

private struct TopField: View {
    let label: String
    let value: String
    let isCenter: Bool
    let boxColor: Color
    let valueColor: Color
    var showCheck: Bool = false

    var body: some View {
        VStack(spacing: 6) {
            Text(label)
                .font(.system(size: isCenter ? 22 : 15, weight: .heavy))
                .tracking(2)
                .foregroundStyle(.white)

            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.white, lineWidth: 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(boxColor))
                    .frame(width: isCenter ? 100 : 66, height: isCenter ? 50 : 38)
                    .overlay(
                        Text(value)
                            .font(.system(size: isCenter ? 22 : 18, weight: .bold, design: .monospaced))
                            .foregroundStyle(valueColor)
                    )

                if showCheck {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                        .background(Circle().fill(.white))
                        .offset(x: 6, y: -6)
                }
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Seven-segment timecode display

private enum Segment: CaseIterable {
    case a, b, c, d, e, f, g
}

private let digitSegmentMap: [Int: Set<Segment>] = [
    0: [.a, .b, .c, .d, .e, .f],
    1: [.b, .c],
    2: [.a, .b, .g, .e, .d],
    3: [.a, .b, .g, .c, .d],
    4: [.f, .g, .b, .c],
    5: [.a, .f, .g, .c, .d],
    6: [.a, .f, .g, .e, .c, .d],
    7: [.a, .b, .c],
    8: [.a, .b, .c, .d, .e, .f, .g],
    9: [.a, .b, .c, .d, .f, .g]
]

private struct SegmentShape: Shape {
    let segment: Segment

    func path(in rect: CGRect) -> Path {
        let thickness = min(rect.width, rect.height) * 0.17
        let inset = thickness * 0.55

        switch segment {
        case .a:
            return horizontalBar(in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: thickness), inset: inset)
        case .g:
            return horizontalBar(in: CGRect(x: rect.minX, y: rect.midY - thickness / 2, width: rect.width, height: thickness), inset: inset)
        case .d:
            return horizontalBar(in: CGRect(x: rect.minX, y: rect.maxY - thickness, width: rect.width, height: thickness), inset: inset)
        case .f:
            return verticalBar(in: CGRect(x: rect.minX, y: rect.minY, width: thickness, height: rect.height / 2 + thickness / 2), inset: inset)
        case .b:
            return verticalBar(in: CGRect(x: rect.maxX - thickness, y: rect.minY, width: thickness, height: rect.height / 2 + thickness / 2), inset: inset)
        case .e:
            return verticalBar(in: CGRect(x: rect.minX, y: rect.midY - thickness / 2, width: thickness, height: rect.height / 2 + thickness / 2), inset: inset)
        case .c:
            return verticalBar(in: CGRect(x: rect.maxX - thickness, y: rect.midY - thickness / 2, width: thickness, height: rect.height / 2 + thickness / 2), inset: inset)
        }
    }

    private func horizontalBar(in rect: CGRect, inset: CGFloat) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX + inset, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            p.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX + inset, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
            p.closeSubpath()
        }
    }

    private func verticalBar(in rect: CGRect, inset: CGFloat) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX, y: rect.minY + inset))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + inset))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - inset))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - inset))
            p.closeSubpath()
        }
    }
}

/// A single LED-style digit built from real 7-segment shapes (not a font), so unlit segments
/// stay faintly visible the way a real Denecke/Timecode Systems slate's display does.
private struct SevenSegmentDigit: View {
    let digit: Int?
    var onColor: Color = SlatePalette.ledRed

    var body: some View {
        ZStack {
            ForEach(Array(Segment.allCases), id: \.self) { segment in
                SegmentShape(segment: segment)
                    .fill(isOn(segment) ? onColor : onColor.opacity(0.08))
                    .shadow(color: isOn(segment) ? onColor.opacity(0.85) : .clear, radius: isOn(segment) ? 8 : 0)
            }
        }
        .aspectRatio(0.56, contentMode: .fit)
    }

    private func isOn(_ segment: Segment) -> Bool {
        guard let digit, let segments = digitSegmentMap[digit] else { return false }
        return segments.contains(segment)
    }
}

private struct SevenSegmentColon: View {
    var body: some View {
        GeometryReader { geo in
            VStack(spacing: geo.size.height * 0.22) {
                Circle().fill(SlatePalette.ledRed)
                Circle().fill(SlatePalette.ledRed)
            }
            .padding(.vertical, geo.size.height * 0.3)
        }
        .frame(width: 14)
    }
}

/// The dominant full-width red LED timecode readout: HH:MM:SS:FF.
private struct SevenSegmentClockView: View {
    let timecode: Timecode

    var body: some View {
        HStack(spacing: 8) {
            digitPair(timecode.hours)
            SevenSegmentColon()
            digitPair(timecode.minutes)
            SevenSegmentColon()
            digitPair(timecode.seconds)
            SevenSegmentColon()
            digitPair(timecode.frames)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func digitPair(_ value: Int) -> some View {
        let tens = value / 10
        let ones = value % 10
        HStack(spacing: 6) {
            SevenSegmentDigit(digit: tens)
            SevenSegmentDigit(digit: ones)
        }
    }
}

// MARK: - Middle row (ROLL / SCENE / TAKE)

private struct SlateTile: View {
    let label: String
    let value: String

    var body: some View {
        VStack(spacing: 6) {
            Text(label)
                .font(.system(size: 19, weight: .heavy))
                .tracking(3)
                .foregroundStyle(.black)
            Text(value)
                .font(.system(size: 42, weight: .bold, design: .rounded))
                .foregroundStyle(.black)
                .minimumScaleFactor(0.4)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

// MARK: - Bottom info rows (PROD / Director / Camera / Date)

private struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 19, weight: .heavy))
                .foregroundStyle(.black)
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.black.opacity(0.8))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}

// MARK: - Edit sheets

private struct TextEditSheet: View {
    let title: String
    @State private var text: String
    let keyboardType: UIKeyboardType
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    init(title: String, initialValue: String, keyboardType: UIKeyboardType = .default, onSave: @escaping (String) -> Void) {
        self.title = title
        self._text = State(initialValue: initialValue)
        self.keyboardType = keyboardType
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 18) {
            Text(title.uppercased())
                .font(.headline)
                .foregroundStyle(.secondary)

            TextField(title, text: $text)
                .keyboardType(keyboardType)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .font(.title2)
                .focused($isFocused)
                .padding(.horizontal)

            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Save") {
                    onSave(text)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            .padding(.horizontal)

            Spacer(minLength: 0)
        }
        .padding(.top, 24)
        .onAppear { isFocused = true }
    }
}

private struct DateEditSheet: View {
    @State private var date: Date
    let onSave: (Date) -> Void
    @Environment(\.dismiss) private var dismiss

    init(date: Date, onSave: @escaping (Date) -> Void) {
        self._date = State(initialValue: date)
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("SHOOT DATE")
                .font(.headline)
                .foregroundStyle(.secondary)
            DatePicker("", selection: $date, displayedComponents: .date)
                .datePickerStyle(.wheel)
                .labelsHidden()
            Button("Done") {
                onSave(date)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .padding()
        .presentationDetents([.medium])
    }
}

private struct FPSPickerSheet: View {
    let current: FrameRate
    let onSelect: (FrameRate) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text("FRAME RATE")
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding()

            ForEach(FrameRate.allCases) { rate in
                Button {
                    onSelect(rate)
                    dismiss()
                } label: {
                    HStack {
                        Text(rate.displayName)
                            .font(.title2.weight(.semibold))
                        Spacer()
                        if rate == current {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.red)
                        }
                    }
                    .padding()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }

            Spacer(minLength: 0)
        }
    }
}

private struct JamSyncKeypadSheet: View {
    let frameRate: FrameRate
    let onSet: (Int, Int, Int, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var digits: [Int] = []

    private let maxDigits = 8

    var body: some View {
        VStack(spacing: 18) {
            Text("JAM SYNC")
                .font(.headline)
                .foregroundStyle(.secondary)

            Text(formattedEntry)
                .font(.system(size: 42, weight: .bold, design: .monospaced))
                .foregroundStyle(.red)

            keypadGrid

            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("SET") { commit() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(digits.count != maxDigits)
            }
            .padding(.horizontal)
        }
        .padding()
    }

    private var formattedEntry: String {
        var padded = digits.map(String.init).joined()
        while padded.count < maxDigits { padded += "_" }
        let chars = Array(padded)
        return "\(chars[0])\(chars[1]):\(chars[2])\(chars[3]):\(chars[4])\(chars[5]):\(chars[6])\(chars[7])"
    }

    private var keypadGrid: some View {
        let columns = Array(repeating: GridItem(.flexible()), count: 3)
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(1...9, id: \.self) { n in
                keypadButton(String(n)) { append(n) }
            }
            keypadButton("⌫") { backspace() }
            keypadButton("0") { append(0) }
            keypadButton("C") { digits.removeAll() }
        }
    }

    private func keypadButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.bordered)
    }

    private func append(_ digit: Int) {
        guard digits.count < maxDigits else { return }
        digits.append(digit)
    }

    private func backspace() {
        guard !digits.isEmpty else { return }
        digits.removeLast()
    }

    private func commit() {
        guard digits.count == maxDigits else { return }
        let h = digits[0] * 10 + digits[1]
        let m = digits[2] * 10 + digits[3]
        let s = digits[4] * 10 + digits[5]
        let f = digits[6] * 10 + digits[7]
        onSet(min(h, 23), min(m, 59), min(s, 59), min(f, frameRate.nominalFrames - 1))
        dismiss()
    }
}

// MARK: - Settings sheet (sensitivity, force sync, take log, CSV export)

private struct SettingsSheet: View {
    @ObservedObject var clapDetector: ClapDetector
    @ObservedObject var takeLogStore: TakeLogStore
    let onForceSync: () -> Void
    @State private var csvURL: URL?

    var body: some View {
        NavigationStack {
            Form {
                Section("Clap Detection") {
                    Toggle("Armed (Listening)", isOn: Binding(
                        get: { clapDetector.isArmed },
                        set: { newValue in newValue ? clapDetector.arm() : clapDetector.disarm() }
                    ))

                    VStack(alignment: .leading) {
                        Text("Sensitivity")
                        Slider(value: $clapDetector.clapSensitivity, in: 0...1)
                    }

                    Button {
                        onForceSync()
                    } label: {
                        Label("Force Sync Now", systemImage: "hand.tap.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }

                Section("Take Log") {
                    if let latest = takeLogStore.entries.first {
                        Button {
                            takeLogStore.toggleNGOnMostRecent()
                        } label: {
                            Label(
                                latest.isNG ? "Marked NG — Tap to Clear" : "Mark Last Take NG",
                                systemImage: latest.isNG ? "xmark.circle.fill" : "xmark.circle"
                            )
                        }
                        .tint(latest.isNG ? .red : .primary)
                    } else {
                        Text("No takes logged yet.")
                            .foregroundStyle(.secondary)
                    }

                    ForEach(takeLogStore.entries.prefix(25)) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("S\(entry.scene) T\(entry.take) · Roll \(entry.roll)")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                if entry.isNG {
                                    Text("NG").font(.caption.bold()).foregroundStyle(.red)
                                }
                            }
                            Text("\(entry.timecodeString)  (\(entry.frameRateLabel))")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Button {
                        csvURL = takeLogStore.exportCSV()
                    } label: {
                        Label("Export Take Log CSV", systemImage: "square.and.arrow.up")
                    }
                    if let csvURL {
                        ShareLink(item: csvURL) {
                            Label("Share CSV", systemImage: "square.and.arrow.up.fill")
                        }
                    }
                }
            }
            .navigationTitle("Slate Settings")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
