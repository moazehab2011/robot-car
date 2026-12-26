import Foundation
import Network
import Observation
import UIKit

/// The live picture from the ESP32-S3 camera on the car.
/// It serves an MJPEG stream at http://<camera>/stream. The camera only feeds one
/// viewer at a time, so this keeps a single connection and finds the camera by itself.
@MainActor
@Observable
final class CameraLink {
    enum Status: Equatable {
        case off
        case searching
        case live(host: String)
    }

    private(set) var status = Status.off
    private(set) var frame: UIImage?
    private(set) var framesPerSecond = 0
    private(set) var savedHost: String?
    /// Objects found in the latest analysed frame.
    private(set) var detections: [Detection] = []
    /// Object detection on or off. Remembered between launches.
    var detectObjects: Bool {
        didSet {
            UserDefaults.standard.set(detectObjects, forKey: Self.detectKey)
            if !detectObjects { detections = [] }
        }
    }

    var isLive: Bool {
        if case .live = status { return true }
        return false
    }

    /// Hosts to skip while searching, such as the car's own address.
    @ObservationIgnored var excludedHost: () -> String? = { nil }

    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var appActive = true
    @ObservationIgnored private var running = false
    @ObservationIgnored private var current: Attempt?
    @ObservationIgnored private var probes: [Attempt] = []
    @ObservationIgnored private var pendingHosts: [String] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lastFrameAt = Date.distantPast
    @ObservationIgnored private var framesThisSecond = 0
    @ObservationIgnored private var decoding = false
    @ObservationIgnored private var watchdog: Timer?
    @ObservationIgnored private let detector = ObjectDetector()

    private static let hostKey = "cameraHost"
    private static let detectKey = "detectObjects"
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let decodeQueue = DispatchQueue(label: "camera.decode", qos: .userInteractive)

    // Only ever touched on the main queue, which every connection here runs on.
    private final class Attempt: @unchecked Sendable {
        let host: String
        let connection: NWConnection
        var buffer = Data()      // raw bytes off the network
        var body = Data()        // the multipart stream, with HTTP chunking removed
        var sawHeader = false
        var chunked = false
        var chunkLeft = 0        // bytes still to come in the current HTTP chunk

        init(host: String) {
            self.host = host
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 2
            connection = NWConnection(host: NWEndpoint.Host(host), port: 80, using: NWParameters(tls: nil, tcp: tcp))
        }
    }

    init() {
        savedHost = UserDefaults.standard.string(forKey: Self.hostKey)
        detectObjects = UserDefaults.standard.object(forKey: Self.detectKey) as? Bool ?? true
    }

    // MARK: - Who is watching

    /// A camera view appeared. The stream only runs while someone can see it.
    func addViewer() {
        viewers += 1
        update()
    }

    func removeViewer() {
        viewers = max(0, viewers - 1)
        update()
    }

    func setAppActive(_ active: Bool) {
        appActive = active
        update()
    }

    func reconnect() {
        guard running else { return }
        search()
    }

    private func update() {
        let wanted = viewers > 0 && appActive
        if wanted && !running {
            running = true
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.everySecond() }
            }
            RunLoop.main.add(timer, forMode: .common)
            watchdog = timer
            search()
        } else if !wanted && running {
            running = false
            watchdog?.invalidate()
            watchdog = nil
            generation += 1
            closeAll()
            status = .off
            framesPerSecond = 0
            detections = []
        }
    }

    private func everySecond() {
        framesPerSecond = framesThisSecond
        framesThisSecond = 0
        // A stream that stops sending frames is as good as gone.
        if isLive, Date().timeIntervalSince(lastFrameAt) > 3 {
            search()
        }
    }

    // MARK: - Finding the camera

    private func search() {
        guard running else { return }
        closeAll()
        generation += 1
        status = .searching
        framesPerSecond = 0
        detections = []
        let skip = excludedHost()
        var hosts = LocalNetwork.candidateHosts().filter { $0 != skip && $0 != "127.0.0.1" }
        if let savedHost {
            hosts.removeAll { $0 == savedHost }
            hosts.insert(savedHost, at: 0)
        }
        pendingHosts = hosts
        launchNextBatch(generation: generation)
    }

    private func launchNextBatch(generation: Int) {
        guard running, generation == self.generation, current == nil else { return }
        // Keep trying the last known address, so a short dropout comes back fast.
        if let savedHost, !pendingHosts.prefix(32).contains(savedHost), !probes.contains(where: { $0.host == savedHost }) {
            startProbe(savedHost)
        }
        if pendingHosts.isEmpty {
            after(1.0) { camera in
                if generation == camera.generation, camera.current == nil { camera.search() }
            }
            return
        }
        for host in pendingHosts.prefix(32) { startProbe(host) }
        pendingHosts.removeFirst(min(32, pendingHosts.count))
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
        after(2.5) { [weak attempt] camera in
            if let attempt, camera.current !== attempt { camera.drop(attempt) }
        }
    }

    private func handle(_ state: NWConnection.State, of attempt: Attempt) {
        switch state {
        case .ready:
            let request = "GET /stream HTTP/1.1\r\nHost: \(attempt.host)\r\nAccept: multipart/x-mixed-replace\r\n\r\n"
            attempt.connection.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
            receive(on: attempt)
        case .failed, .cancelled:
            ended(attempt)
        case .waiting:
            ended(attempt)
        default:
            break
        }
    }

    private func receive(on attempt: Attempt) {
        attempt.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak attempt] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let attempt else { return }
                guard attempt === self.current || self.probes.contains(where: { $0 === attempt }) else { return }
                if let data { attempt.buffer.append(data); self.parse(attempt) }
                if done || error != nil {
                    self.ended(attempt)
                } else {
                    self.receive(on: attempt)
                }
            }
        }
    }

    // MARK: - Reading the stream

    private func parse(_ attempt: Attempt) {
        if !attempt.sawHeader {
            guard let end = attempt.buffer.range(of: Self.headerEnd) else {
                if attempt.buffer.count > 4096 { drop(attempt) }
                return
            }
            let header = String(decoding: attempt.buffer[attempt.buffer.startIndex..<end.lowerBound], as: UTF8.self).lowercased()
            // Port 80 is open on lots of things (the router, for one). Only the camera streams MJPEG.
            guard header.contains("multipart/x-mixed-replace") else { drop(attempt); return }
            attempt.sawHeader = true
            attempt.chunked = header.contains("transfer-encoding: chunked")
            attempt.buffer.removeSubrange(attempt.buffer.startIndex..<end.upperBound)
            adopt(attempt)
        }

        if attempt.chunked {
            unchunk(attempt)
        } else {
            attempt.body.append(attempt.buffer)
            attempt.buffer.removeAll(keepingCapacity: true)
        }

        // Each part: "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: N\r\n\r\n" + N bytes of JPEG.
        var body = attempt.body
        attempt.body = Data()
        while let end = body.range(of: Self.headerEnd) {
            let partHeader = String(decoding: body[body.startIndex..<end.lowerBound], as: UTF8.self)
            guard let length = Self.contentLength(in: partHeader) else {
                body.removeSubrange(body.startIndex..<end.upperBound)
                continue
            }
            guard body.distance(from: end.upperBound, to: body.endIndex) >= length else { break }
            let jpegEnd = body.index(end.upperBound, offsetBy: length)
            let jpeg = Data(body[end.upperBound..<jpegEnd])
            body.removeSubrange(body.startIndex..<jpegEnd)
            show(jpeg)
        }
        if body.count > 2_000_000 { body.removeAll() }
        attempt.body = body
    }

    /// The camera sends HTTP chunked encoding: "<size in hex>\r\n<data>\r\n", over and over.
    private func unchunk(_ attempt: Attempt) {
        var raw = attempt.buffer
        attempt.buffer = Data()   // so editing raw doesn't copy it
        while !raw.isEmpty {
            if attempt.chunkLeft > 0 {
                let take = min(attempt.chunkLeft, raw.count)
                let cut = raw.index(raw.startIndex, offsetBy: take)
                attempt.body.append(raw[raw.startIndex..<cut])
                raw.removeSubrange(raw.startIndex..<cut)
                attempt.chunkLeft -= take
                continue
            }
            // Between chunks: skip the CRLF ending the last one, then read the next size line.
            guard let lineEnd = raw.range(of: Data("\r\n".utf8)) else { break }
            let line = String(decoding: raw[raw.startIndex..<lineEnd.lowerBound], as: UTF8.self)
            raw.removeSubrange(raw.startIndex..<lineEnd.upperBound)
            let sizeText = line.split(separator: ";").first.map(String.init) ?? ""
            if sizeText.isEmpty { continue }
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else {
                // Lost our place. Start over rather than show garbage.
                attempt.body.removeAll()
                continue
            }
            attempt.chunkLeft = size
        }
        attempt.buffer = raw
    }

    private static func contentLength(in header: String) -> Int? {
        for line in header.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private func show(_ jpeg: Data) {
        lastFrameAt = Date()
        framesThisSecond += 1
        // If the last frame is still decoding, skip this one: showing the newest
        // picture matters more than showing every picture.
        guard !decoding else { return }
        decoding = true
        Self.decodeQueue.async { [weak self] in
            // Decode here rather than while drawing. preparingForDisplay() can return nil
            // for some images, so fall back to the plain image then.
            let plain = UIImage(data: jpeg)
            let image = plain?.preparingForDisplay() ?? plain
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.decoding = false
                    guard let image, self.running else { return }
                    self.frame = image
                    if self.detectObjects { self.analyse(jpeg) }
                }
            }
        }
    }

    /// Gets the original JPEG, not the decoded picture: the copy made for the screen can be
    /// in a pixel format the model misreads, and then it finds nothing at all.
    private func analyse(_ jpeg: Data) {
        detector.detect(jpeg) { [weak self] found in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.running, self.detectObjects, self.isLive else { return }
                    if self.detections != found { self.detections = found }
                }
            }
        }
    }

    // MARK: - Connections

    private func adopt(_ attempt: Attempt) {
        generation += 1
        pendingHosts = []
        probes.removeAll { $0 === attempt }
        for probe in probes { probe.connection.cancel() }
        probes = []
        current = attempt
        lastFrameAt = Date()
        status = .live(host: attempt.host)
        savedHost = attempt.host
        UserDefaults.standard.set(attempt.host, forKey: Self.hostKey)
    }

    private func ended(_ attempt: Attempt) {
        if attempt === current {
            current = nil
            attempt.connection.cancel()
            guard running else { return }
            status = .searching
            after(0.5) { $0.search() }
        } else {
            drop(attempt)
        }
    }

    private func drop(_ attempt: Attempt) {
        guard let index = probes.firstIndex(where: { $0 === attempt }) else { return }
        probes.remove(at: index)
        attempt.connection.cancel()
    }

    private func closeAll() {
        let old = current
        current = nil
        old?.connection.cancel()
        for probe in probes { probe.connection.cancel() }
        probes = []
        pendingHosts = []
    }

    private func after(_ delay: TimeInterval, _ action: @escaping (CameraLink) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                if let self { action(self) }
            }
        }
    }
}
