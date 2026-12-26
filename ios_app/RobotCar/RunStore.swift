import Foundation
import Observation

/// Records test drives and keeps the last 10 on this phone.
@MainActor
@Observable
final class RunStore {
    private(set) var runs: [Run] = []
    private(set) var active: Run?
    private(set) var elapsed = 0

    @ObservationIgnored weak var link: CarLink?
    @ObservationIgnored private var timer: Timer?

    private static let fileURL = URL.documentsDirectory.appending(path: "runs.json")
    private static let maxRuns = 10
    private static let maxMilliseconds = 600_000

    init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([Run].self, from: data) {
            runs = saved
        }
    }

    func start() {
        guard active == nil, let link else { return }
        active = Run(start: Date(), settings: link.settings)
        elapsed = 0
        sample()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Returns the finished run, if it recorded anything.
    @discardableResult
    func stop() -> Run? {
        timer?.invalidate()
        timer = nil
        guard let run = active else { return nil }
        active = nil
        guard !run.samples.isEmpty else { return nil }
        runs.insert(run, at: 0)
        if runs.count > Self.maxRuns { runs.removeLast(runs.count - Self.maxRuns) }
        save()
        return run
    }

    func delete(_ run: Run) {
        runs.removeAll { $0.id == run.id }
        save()
    }

    func add(event text: String) {
        guard let start = active?.start else { return }
        active?.events.append(RunEvent(ms: Int(Date().timeIntervalSince(start) * 1000), text: text))
    }

    /// Writes a CSV to a temporary file in the background, ready to share.
    nonisolated static func csvFile(for run: Run) async -> URL? {
        await Task.detached(priority: .userInitiated) {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
            let url = URL.temporaryDirectory.appending(path: "robot-run-\(formatter.string(from: run.start)).csv")
            do {
                try run.csv.write(to: url, atomically: true, encoding: .utf8)
                return url
            } catch {
                return nil
            }
        }.value
    }

    private func sample() {
        guard let start = active?.start, let link else { return }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        if ms > Self.maxMilliseconds {
            stop()
            return
        }
        let t = link.telemetry
        active?.samples.append(RunSample(
            ms: ms, mode: link.mode, speed: t?.speed,
            motorLeft: t?.motorLeft, motorRight: t?.motorRight,
            lineLeft: t?.lineLeft, lineMiddle: t?.lineMiddle, lineRight: t?.lineRight,
            distance: link.distance, servo: link.servoAngle, rssi: t?.rssi
        ))
        elapsed = ms / 1000
    }

    /// Encodes here, writes on a serial background queue: ten long runs are a few MB,
    /// and the disk write shouldn't stall the drive controls.
    private func save() {
        guard let data = try? JSONEncoder().encode(runs) else { return }
        let url = Self.fileURL
        Self.ioQueue.async { try? data.write(to: url, options: .atomic) }
    }

    /// Calls back on the main queue once every queued save has reached the disk.
    func flush(_ completion: @escaping @MainActor () -> Void) {
        Self.ioQueue.async {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
        }
    }

    private static let ioQueue = DispatchQueue(label: "runs.io", qos: .utility)
}
