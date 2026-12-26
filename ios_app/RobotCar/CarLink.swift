import Foundation
import Network
import Observation

/// The direct TCP connection to the car, plus everything the car reports.
/// Network callbacks run on the main queue, so all of this stays on the main actor.
@MainActor
@Observable
final class CarLink {
    enum Status: Equatable {
        case offline
        case searching
        case connected(host: String)
    }

    private(set) var status = Status.offline
    private(set) var mode: CarMode?
    private(set) var guardOn = false
    private(set) var playingSound: Int?
    private(set) var telemetry: Telemetry?
    private(set) var distance: Int?
    private(set) var servoAngle = 90
    private(set) var sweep = [Int?](repeating: nil, count: 46)
    /// When each radar slot was last measured, so old echoes can fade out.
    private(set) var sweepSeenAt = [Date?](repeating: nil, count: 46)
    private(set) var history: [DistancePoint] = []
    private(set) var log: [LogLine] = []
    private(set) var lastDataAt: Date?
    /// True after a live connection dropped, until it's back (or the app stops looking).
    private(set) var isReconnecting = false
    var notice: String?
    var showRawData = false

    private(set) var settings: CarSettings
    private(set) var presets: [Preset]
    private(set) var savedHost: String?

    var isConnected: Bool {
        if case .connected = status { return true }
        return false
    }

    /// Called for each event message, so a recording can keep them.
    @ObservationIgnored var onEvent: ((String) -> Void)?

    // Car lines arrive about 27 times a second; views only redraw from these every tick.
    @ObservationIgnored private var pendingHistory: [DistancePoint] = []
    @ObservationIgnored private var pendingLog: [LogLine] = []
    @ObservationIgnored private var liveDistance: Int?
    @ObservationIgnored private var liveAngle = 90
    @ObservationIgnored private var liveSweep = [Int?](repeating: nil, count: 46)
    @ObservationIgnored private var liveSweepSeenAt = [Date?](repeating: nil, count: 46)
    @ObservationIgnored private var liveTelemetry: Telemetry?
    @ObservationIgnored private var liveLastData: Date?

    @ObservationIgnored private var running = false
    @ObservationIgnored private var heartbeatTimer: Timer?
    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var current: Attempt?
    @ObservationIgnored private var probes: [Attempt] = []
    @ObservationIgnored private var pendingHosts: [String] = []
    @ObservationIgnored private var searchGeneration = 0
    @ObservationIgnored private var connectedAt: Date?
    @ObservationIgnored private var lastTelemetryAt: Date?
    @ObservationIgnored private var settingsSynced = false
    @ObservationIgnored private var settingsTouched: Bool
    @ObservationIgnored private var lastSettingPush: [String: Date] = [:]
    @ObservationIgnored private var pendingSettingPush: [String: Int] = [:]
    @ObservationIgnored private var nextLogID = 0
    @ObservationIgnored private var firmwareNoticeShown = false
    @ObservationIgnored private var heldDrive: String?
    /// The last speed (V) sent to the car, so the joystick only sends changes.
    @ObservationIgnored private var sentSpeed: Int?
    /// The stick has the car on a temporary speed that hasn't been put back yet.
    /// While set, the car's reported speed must never be taken as the saved setting.
    @ObservationIgnored private var temporarySpeedActive = false
    /// The last servo angle queued with W, so a drag skips duplicates.
    @ObservationIgnored private var sentAim: Int?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var nudgeGeneration = 0
    @ObservationIgnored private var lastPathSignature: String?

    // Only ever touched on the main queue, which every connection here runs on.
    private final class Attempt: @unchecked Sendable {
        let host: String
        let connection: NWConnection
        var buffer = Data()

        init(host: String) {
            self.host = host
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 2
            connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: 3000,
                using: NWParameters(tls: nil, tcp: tcp)
            )
        }
    }

    private enum Keys {
        static let settings = "settings", presets = "presets", host = "host"
    }

    init() {
        let defaults = UserDefaults.standard
        let decoder = JSONDecoder()
        let storedSettings = defaults.data(forKey: Keys.settings)
            .flatMap { try? decoder.decode(CarSettings.self, from: $0) }
        settings = storedSettings ?? CarSettings()
        settingsTouched = storedSettings != nil
        presets = defaults.data(forKey: Keys.presets)
            .flatMap { try? decoder.decode([Preset].self, from: $0) } ?? []
        savedHost = defaults.string(forKey: Keys.host)
    }

    // MARK: - Lifecycle

    func start() {
        guard !running else { return }
        running = true
        // Common run-loop mode: these must keep firing while a slider is being dragged.
        // A held drive button rides along with every heartbeat, so after a Wi-Fi
        // stall (the car stops itself after 1 s) it starts moving again by itself.
        heartbeatTimer = repeating(0.3) { $0.send("P" + ($0.heldDrive ?? ""), quiet: true) }
        tickTimer = repeating(0.2) { $0.tick() }
        startPathMonitor()
        search()
    }

    /// Stops talking to the car. `completion` runs once the final S has left the phone
    /// (or after 0.5 s at most), so a background task can be ended then.
    func stop(completion: (() -> Void)? = nil) {
        guard running else { completion?(); return }
        heldDrive = nil
        running = false
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        tickTimer?.invalidate()
        tickTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
        searchGeneration += 1
        // Make sure the stop actually leaves the phone before the socket closes;
        // cancelling straight away can drop the last write.
        if let last = current {
            current = nil
            let connection = last.connection
            var finished = false
            let finish = {
                guard !finished else { return }
                finished = true
                connection.cancel()
                completion?()
            }
            connection.send(content: Data("S\n".utf8), completion: .contentProcessed { _ in
                DispatchQueue.main.async { finish() }
            })
            // If the write never completes (dead Wi-Fi), don't hold the socket or the background task.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { finish() }
        } else {
            completion?()
        }
        closeAllConnections()
        status = .offline
        isReconnecting = false
    }

    func connect(to host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        savedHost = trimmed.isEmpty ? nil : trimmed
        UserDefaults.standard.set(savedHost, forKey: Keys.host)
        if running { search() }
    }

    func searchAgain() {
        if running { search() }
    }

    /// Starts a fresh search as soon as the phone joins a network (the car's Wi-Fi,
    /// or a hotspot coming up), instead of waiting for the current scan to time out.
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = path.status == .satisfied
                ? path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
                : "none"
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.networkChanged(signature) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "car.path", qos: .utility))
        pathMonitor = monitor
    }

    private func networkChanged(_ signature: String) {
        defer { lastPathSignature = signature }
        // The first report just describes where we are; only react to changes.
        guard running, let previous = lastPathSignature, previous != signature,
              signature != "none", !isConnected else { return }
        search()
    }

    private func repeating(_ interval: TimeInterval, _ action: @escaping (CarLink) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { action(self) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    // MARK: - Finding the car

    private func search() {
        guard running else { return }
        closeAllConnections()
        searchGeneration += 1
        status = .searching
        var hosts = LocalNetwork.candidateHosts()
        if let savedHost {
            hosts.removeAll { $0 == savedHost }
            hosts.insert(savedHost, at: 0)
        }
        pendingHosts = hosts
        launchNextBatch(generation: searchGeneration)
    }

    private func launchNextBatch(generation: Int) {
        guard running, generation == searchGeneration, current == nil else { return }
        // Keep retrying the last known address, so a brief dropout reconnects
        // in about a second instead of waiting for a full network scan.
        if let savedHost, !pendingHosts.prefix(40).contains(savedHost), !probes.contains(where: { $0.host == savedHost }) {
            startProbe(savedHost)
        }
        if pendingHosts.isEmpty {
            after(0.7) { link in
                if generation == link.searchGeneration, link.current == nil { link.search() }
            }
            return
        }
        for host in pendingHosts.prefix(40) { startProbe(host) }
        pendingHosts.removeFirst(min(40, pendingHosts.count))
        after(0.7) { $0.launchNextBatch(generation: generation) }
    }

    private func startProbe(_ host: String) {
        let attempt = Attempt(host: host)
        probes.append(attempt)
        attempt.connection.stateUpdateHandler = { [weak self, weak attempt] state in
            MainActor.assumeIsolated {
                guard let self, let attempt else { return }
                self.handle(state, of: attempt)
            }
        }
        attempt.connection.start(queue: .main)
        // Strangers get 1.5 s. The car's last known address gets longer: on weak
        // Wi-Fi a round trip can take half a second, and the car answers after two.
        after(host == savedHost ? 5 : 1.5) { [weak attempt] link in
            if let attempt { link.dropProbe(attempt) }
        }
    }

    private func dropProbe(_ attempt: Attempt) {
        guard let index = probes.firstIndex(where: { $0 === attempt }) else { return }
        probes.remove(at: index)
        attempt.connection.cancel()
    }

    private func handle(_ state: NWConnection.State, of attempt: Attempt) {
        switch state {
        case .ready:
            // The R4 may only hand over a connection once it has data waiting, so say something.
            attempt.connection.send(content: Data("\n".utf8), completion: .contentProcessed { _ in })
            receive(on: attempt)
        case .failed, .cancelled:
            connectionEnded(attempt)
        case .waiting:
            // Refused or unreachable. A live car is the only thing that should keep our attention.
            if attempt === current { connectionEnded(attempt) } else { dropProbe(attempt) }
        default:
            break
        }
    }

    private func receive(on attempt: Attempt) {
        attempt.connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self, weak attempt] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let attempt else { return }
                guard attempt === self.current || self.probes.contains(where: { $0 === attempt }) else { return }
                if let data { attempt.buffer.append(data); self.processBuffer(of: attempt) }
                if done || error != nil {
                    self.connectionEnded(attempt)
                } else {
                    self.receive(on: attempt)
                }
            }
        }
    }

    private func processBuffer(of attempt: Attempt) {
        while let newline = attempt.buffer.firstIndex(of: 10) {
            let bytes = attempt.buffer[attempt.buffer.startIndex..<newline]
            attempt.buffer.removeSubrange(attempt.buffer.startIndex...newline)
            let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if attempt !== current {
                // Port 3000 could be something else on the network, so wait until it talks like the car.
                guard line.hasPrefix("READY:") || Self.parsePoint(line) != nil else { continue }
                adopt(attempt)
            }
            handle(line: line)
        }
        // Nothing the car sends is this long without a newline; don't let junk pile up.
        if attempt.buffer.count > 8192 { attempt.buffer.removeAll() }
    }

    private func adopt(_ attempt: Attempt) {
        searchGeneration += 1
        pendingHosts = []
        probes.removeAll { $0 === attempt }
        for probe in probes { probe.connection.cancel() }
        probes = []
        current = attempt
        connectedAt = Date()
        isReconnecting = false
        sentSpeed = nil
        sentAim = nil
        lastTelemetryAt = nil
        settingsSynced = false
        firmwareNoticeShown = false
        liveLastData = Date()
        status = .connected(host: attempt.host)
        savedHost = attempt.host
        UserDefaults.standard.set(attempt.host, forKey: Keys.host)
        send("P", quiet: true)
    }

    private func connectionEnded(_ attempt: Attempt) {
        if attempt === current {
            current = nil
            attempt.connection.cancel()
            guard running else { return }
            status = .searching
            isReconnecting = true
            after(0.5) { $0.search() }
        } else {
            dropProbe(attempt)
        }
    }

    private func closeAllConnections() {
        let old = current
        current = nil
        old?.connection.cancel()
        for probe in probes { probe.connection.cancel() }
        probes = []
        pendingHosts = []
    }

    private func after(_ delay: TimeInterval, _ action: @escaping (CarLink) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                if let self { action(self) }
            }
        }
    }

    // MARK: - Commands

    func send(_ command: String, quiet: Bool = false) {
        guard let current else { return }
        current.connection.send(content: Data((command + "\n").utf8), completion: .contentProcessed { _ in })
        if !quiet { appendLog("→ " + command, .sent) }
    }

    func drive(_ command: String) {
        guard mode?.canDrive ?? true else { return }
        heldDrive = command
        // A speed change still waiting out the rate limit goes first, so the car never
        // starts the new move at the old speed.
        flushSetting("V")
        send(command)
    }

    /// The drive command being held right now, if any.
    var heldCommand: String? { heldDrive }

    /// Ends a held drive, if there is one. For when a control goes away mid-press
    /// (tab switch, Pad/Stick switch) and its own release never arrives.
    func releaseDrive() {
        guard heldDrive != nil else { return }
        heldDrive = nil
        send("S")
    }

    func endDrive() {
        heldDrive = nil
        send("S")
    }

    /// A short move that ends by itself. For VoiceOver, where press-and-hold isn't practical.
    func nudge(_ command: String) {
        guard isConnected, mode?.canDrive ?? true else { return }
        drive(command)
        nudgeGeneration += 1
        let generation = nudgeGeneration
        after(0.6) { link in
            if link.nudgeGeneration == generation, link.heldDrive == command { link.endDrive() }
        }
    }

    /// Joystick throttle. Changes the car's speed (the same V command as the slider) for
    /// this drive only, without touching the saved setting. Pass nil to put the saved speed back.
    func setDriveSpeed(_ value: Int?) {
        let target = min(max(value ?? settings.speed, 80), 255)
        if value != nil { temporarySpeedActive = true }
        guard target != sentSpeed else {
            // Already at the saved speed with nothing queued: nothing left to put back.
            if value == nil, pendingSettingPush["V"] == nil, current != nil { temporarySpeedActive = false }
            return
        }
        sentSpeed = target
        push("V", target, save: false)
    }

    // MARK: - Sonar aim

    /// Whether the firmware accepts W right now. Obstacle, Line and Follow need the sonar
    /// facing forward, so the firmware ignores W in those modes.
    var canAimServo: Bool {
        guard isConnected else { return false }
        switch mode {
        case .obstacle, .line, .follow: return false
        default: return true
        }
    }

    /// Call when a drag on the aim slider starts, so its first value is always sent
    /// (the servo may have swept away from the last aimed angle since).
    func beginServoAim() { sentAim = nil }

    /// Aims the sonar servo with W<nnn>, 0 (right) to 180 (left). Rate limited to one send
    /// every 80 ms while dragging; the value it ends on is always the last one sent.
    /// `force` resends even an unchanged angle, for the Center button.
    func aimServo(_ degrees: Int, force: Bool = false) {
        guard canAimServo else { return }
        let target = min(max(degrees, 0), 180)
        guard force || target != sentAim else { return }
        sentAim = target
        push("W", target, save: false, interval: 0.08)
    }

    func emergencyStop() {
        notice = nil
        heldDrive = nil
        send("S")
        send("0")
    }

    func setMode(_ newMode: CarMode) {
        notice = nil
        heldDrive = nil
        send(String(newMode.rawValue))
    }

    func toggleGuard() { send("G") }

    /// Plays a sound through the motors, one at a time, so repeated taps
    /// can't keep them buzzing for long enough to heat up.
    func playSound(_ id: Int) {
        guard playingSound == nil, isConnected else { return }
        playingSound = id
        send("M" + String(format: "%03d", id))
        after(6) { link in
            if link.playingSound == id { link.playingSound = nil }
        }
    }

    // MARK: - Settings

    func setSpeed(_ value: Int) {
        guard value != settings.speed else { return }
        settings.speed = value
        sentSpeed = value
        push("V", value)
    }

    func setObstacleDistance(_ value: Int) {
        guard value != settings.obstacleDistance else { return }
        settings.obstacleDistance = value
        push("O", value)
    }

    func setLineThreshold(_ value: Int) {
        guard value != settings.lineThreshold else { return }
        settings.lineThreshold = value
        push("T", value)
    }

    func apply(_ newSettings: CarSettings) {
        settings = newSettings
        pushAllSettings()
        saveSettings()
    }

    /// Saves right away and limits how fast a dragged slider talks to the car,
    /// while making sure the value it ends on is always the last one sent.
    private func push(_ letter: String, _ value: Int, save: Bool = true, interval: TimeInterval = 0.12) {
        if save { saveSettings() }
        let waiting = pendingSettingPush[letter] != nil
        pendingSettingPush[letter] = value
        guard !waiting else { return }
        let elapsed = Date().timeIntervalSince(lastSettingPush[letter] ?? .distantPast)
        if elapsed > interval {
            flushSetting(letter)
        } else {
            after(interval - elapsed) { $0.flushSetting(letter) }
        }
    }

    private func flushSetting(_ letter: String) {
        guard let value = pendingSettingPush.removeValue(forKey: letter) else { return }
        lastSettingPush[letter] = Date()
        send(letter + String(format: "%03d", value))
        if letter == "V", value == settings.speed, current != nil { temporarySpeedActive = false }
    }

    private func pushAllSettings() {
        sentSpeed = settings.speed
        if current != nil { temporarySpeedActive = false }
        send("V" + String(format: "%03d", settings.speed))
        send("O" + String(format: "%03d", settings.obstacleDistance))
        send("T" + String(format: "%03d", settings.lineThreshold))
    }

    private func saveSettings() {
        settingsTouched = true
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Keys.settings)
        }
    }

    func savePreset(named name: String) {
        presets.insert(Preset(name: name, settings: settings), at: 0)
        savePresets()
    }

    func deletePreset(_ preset: Preset) {
        presets.removeAll { $0.id == preset.id }
        savePresets()
    }

    private func savePresets() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: Keys.presets)
        }
    }

    // MARK: - Incoming lines

    private static func parsePoint(_ line: String) -> (angle: Int, distance: Int)? {
        let parts = line.split(separator: ",")
        guard parts.count == 2, let angle = Int(parts[0]), let distance = Int(parts[1]) else { return nil }
        return (angle, distance)
    }

    private func handle(line: String) {
        let now = Date()
        liveLastData = now

        if let point = Self.parsePoint(line) {
            liveAngle = point.angle
            liveDistance = point.distance
            let slot = point.angle / 4
            if liveSweep.indices.contains(slot) {
                liveSweep[slot] = point.distance
                liveSweepSeenAt[slot] = now
            }
            pendingHistory.append(DistancePoint(date: now, centimeters: point.distance))
            if showRawData { appendLog(line, .received) }
            return
        }

        if line.hasPrefix("TEL:") {
            if let tel = Telemetry(line: line) { handle(tel, at: now) }
            if showRawData { appendLog(line, .received) }
            return
        }

        if line.hasPrefix("MODE:") {
            let name = line.dropFirst(5)
            if let found = CarMode.allCases.first(where: { $0.firmwareName == name }) { mode = found }
        } else if line.hasPrefix("SOUND:") {
            playingSound = nil
        } else if line.hasPrefix("PROX:ON") {
            guardOn = true
        } else if line.hasPrefix("PROX:OFF") {
            guardOn = false
        } else if line.hasPrefix("SAFE:LINK_LOST") {
            // In Manual this is a short Wi-Fi stall the car rides out by itself, so it
            // only goes in the Debug log. Self-driving modes really did stop, so say so.
            if mode != .manual {
                notice = "The car lost contact with this phone, so it stopped and went to Standby. Pick a mode to carry on."
            }
        }

        let warnings = ["SAFE", "PROX:BLOCKED", "PROX:ALERT", "OA:BLOCKED", "COP:LOST", "EDGE:DETECTED"]
        // The car found a table edge under its front sensors and backed off.
        // Let go of a held drive so the heartbeat stops re-sending forward toward the edge.
        if line.hasPrefix("EDGE:DETECTED") { Haptics.warning(); releaseDrive() }
        appendLog(line, warnings.contains(where: line.hasPrefix) ? .warning : .received)
        onEvent?(line)
    }

    private func handle(_ tel: Telemetry, at now: Date) {
        liveTelemetry = tel
        lastTelemetryAt = now
        if mode != tel.mode { mode = tel.mode }
        if guardOn != tel.guardOn { guardOn = tel.guardOn }

        if !settingsSynced {
            settingsSynced = true
            if settingsTouched {
                pushAllSettings()
            } else if temporarySpeedActive {
                // The link dropped mid-stick-drive, so the car still runs the stick's speed.
                // Keep its other values, but put the real speed back.
                settings.obstacleDistance = tel.obstacleDistance
                settings.lineThreshold = tel.lineThreshold
                sentSpeed = settings.speed
                temporarySpeedActive = false
                send("V" + String(format: "%03d", settings.speed))
            } else {
                settings = CarSettings(
                    speed: tel.speed,
                    obstacleDistance: tel.obstacleDistance,
                    lineThreshold: tel.lineThreshold
                )
            }
        }
    }

    private func appendLog(_ text: String, _ kind: LogLine.Kind) {
        pendingLog.append(LogLine(id: nextLogID, text: text, kind: kind))
        nextLogID += 1
    }

    /// Copies the latest readings to the observed properties and checks the link is healthy.
    private func tick() {
        let now = Date()

        distance = liveDistance
        servoAngle = liveAngle
        sweep = liveSweep
        sweepSeenAt = liveSweepSeenAt
        telemetry = liveTelemetry
        lastDataAt = liveLastData

        if !pendingHistory.isEmpty {
            history.append(contentsOf: pendingHistory)
            pendingHistory.removeAll(keepingCapacity: true)
            let cutoff = now.addingTimeInterval(-30)
            if let first = history.firstIndex(where: { $0.date >= cutoff }), first > 0 {
                history.removeFirst(first)
            }
        }
        if !pendingLog.isEmpty {
            log.append(contentsOf: pendingLog)
            pendingLog.removeAll(keepingCapacity: true)
            if log.count > 200 { log.removeFirst(log.count - 200) }
        }

        guard isConnected, let connectedAt else { return }

        if now.timeIntervalSince(liveLastData ?? .distantPast) > 4 {
            isReconnecting = true
            search()
            return
        }
        if !firmwareNoticeShown, lastTelemetryAt == nil, now.timeIntervalSince(connectedAt) > 4 {
            firmwareNoticeShown = true
            notice = "The car is running older firmware. Driving works, but upload the new firmware to get tuning, motor and line readings, and the automatic stop."
        }
    }
}
