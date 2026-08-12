import Foundation
import SwiftData

/// A single logged sync point: one clap (or manual force-sync) for a Scene/Take.
@Model
final class TakeLogEntry {
    var id: UUID
    var roll: String
    var scene: String
    var take: Int
    var timecodeString: String
    var frameRateLabel: String
    var date: Date
    var notes: String
    var isNG: Bool
    var isManualSync: Bool

    init(
        roll: String,
        scene: String,
        take: Int,
        timecodeString: String,
        frameRateLabel: String,
        date: Date = Date(),
        notes: String = "",
        isNG: Bool = false,
        isManualSync: Bool = false
    ) {
        self.id = UUID()
        self.roll = roll
        self.scene = scene
        self.take = take
        self.timecodeString = timecodeString
        self.frameRateLabel = frameRateLabel
        self.date = date
        self.notes = notes
        self.isNG = isNG
        self.isManualSync = isManualSync
    }
}

/// SwiftData-backed take log: every clap detection or manual force-sync is auto-saved here,
/// keyed to the current Roll/Scene/Take, and can be exported as CSV for the editorial team.
@MainActor
final class TakeLogStore: ObservableObject {
    @Published private(set) var entries: [TakeLogEntry] = []

    private let modelContext: ModelContext

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
        refresh()
    }

    func refresh() {
        let descriptor = FetchDescriptor<TakeLogEntry>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        entries = (try? modelContext.fetch(descriptor)) ?? []
    }

    /// Records a new sync point. Called for every detected clap and every manual force-sync.
    @discardableResult
    func logSync(
        roll: String,
        scene: String,
        take: Int,
        timecode: Timecode,
        date: Date,
        notes: String = "",
        isManualSync: Bool = false
    ) -> TakeLogEntry {
        let entry = TakeLogEntry(
            roll: roll,
            scene: scene,
            take: take,
            timecodeString: timecode.formatted,
            frameRateLabel: timecode.frameRate.displayName,
            date: date,
            notes: notes,
            isManualSync: isManualSync
        )
        modelContext.insert(entry)
        save()
        refresh()
        return entry
    }

    /// Toggles the NG flag on the most recently logged take only.
    func toggleNGOnMostRecent() {
        guard let mostRecent = entries.first else { return }
        mostRecent.isNG.toggle()
        save()
        refresh()
    }

    func updateNotes(for entry: TakeLogEntry, notes: String) {
        entry.notes = notes
        save()
        refresh()
    }

    func delete(_ entry: TakeLogEntry) {
        modelContext.delete(entry)
        save()
        refresh()
    }

    /// Suggests the next take number for a scene by looking at what's already logged.
    func nextTakeNumber(forScene scene: String) -> Int {
        let takesForScene = entries.filter { $0.scene == scene }
        return (takesForScene.map(\.take).max() ?? 0) + 1
    }

    /// Writes the full take log to a temporary CSV file and returns its URL for sharing.
    func exportCSV() -> URL? {
        var csv = "Roll,Scene,Take,Timecode,FrameRate,Date,Sync Type,NG,Notes\n"
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        for entry in entries.sorted(by: { $0.date < $1.date }) {
            let fields = [
                entry.roll,
                entry.scene,
                String(entry.take),
                entry.timecodeString,
                entry.frameRateLabel,
                dateFormatter.string(from: entry.date),
                entry.isManualSync ? "MANUAL" : "AUTO",
                entry.isNG ? "NG" : "",
                entry.notes
            ]
            csv += fields.map(csvEscape).joined(separator: ",") + "\n"
        }

        let fileName = "TakeLog-\(Int(Date().timeIntervalSince1970)).csv"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            print("TakeLogStore: CSV export failed - \(error)")
            return nil
        }
    }

    private func save() {
        do {
            try modelContext.save()
        } catch {
            print("TakeLogStore: save failed - \(error)")
        }
    }

    private func csvEscape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }
}
