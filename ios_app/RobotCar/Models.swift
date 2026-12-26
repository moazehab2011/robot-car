import Foundation

enum CarMode: Int, CaseIterable, Codable, Identifiable {
    case standby, manual, obstacle, line, radar, follow, scan, cop

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .standby: "Standby"
        case .manual: "Manual"
        case .obstacle: "Obstacle"
        case .line: "Line"
        case .radar: "Radar"
        case .follow: "Follow"
        case .scan: "Scan"
        case .cop: "Cop"
        }
    }

    /// The name the firmware uses in `MODE:` messages.
    var firmwareName: String {
        self == .scan ? "FASTSCAN" : title.uppercased()
    }

    var canDrive: Bool { self == .manual || self == .cop }
}

/// One `TEL:` line from the firmware.
struct Telemetry: Equatable {
    var mode: CarMode
    var speed: Int
    var motorLeft: Int
    var motorRight: Int
    var lineLeft: Int
    var lineMiddle: Int
    var lineRight: Int
    var lineThreshold: Int
    var obstacleDistance: Int
    var rssi: Int
    var uptime: Int
    var guardOn: Bool

    init?(line: String) {
        let f = line.dropFirst(4).split(separator: ",").map { Int($0) }
        guard f.count >= 12, let mode = f[0].flatMap(CarMode.init(rawValue:)) else { return nil }
        let v = f.compactMap { $0 }
        guard v.count == f.count else { return nil }
        self.mode = mode
        speed = v[1]; motorLeft = v[2]; motorRight = v[3]
        lineLeft = v[4]; lineMiddle = v[5]; lineRight = v[6]
        lineThreshold = v[7]; obstacleDistance = v[8]
        rssi = v[9]; uptime = v[10]; guardOn = v[11] != 0
    }
}

struct CarSettings: Codable, Equatable {
    var speed = 180
    var obstacleDistance = 25
    var lineThreshold = 350
}

struct Preset: Codable, Identifiable {
    var id = UUID()
    var name: String
    var settings: CarSettings
}

struct DistancePoint: Identifiable {
    let date: Date
    let centimeters: Int
    var id: Date { date }
}

struct LogLine: Identifiable {
    enum Kind { case received, sent, warning }
    let id: Int
    let text: String
    let kind: Kind
}

// MARK: - Recorded runs

struct RunSample: Codable, Identifiable {
    var ms: Int
    var mode: CarMode?
    var speed: Int?
    var motorLeft: Int?
    var motorRight: Int?
    var lineLeft: Int?
    var lineMiddle: Int?
    var lineRight: Int?
    var distance: Int?
    var servo: Int?
    var rssi: Int?

    var id: Int { ms }
    var motorPower: Int? {
        guard let motorLeft, let motorRight else { return nil }
        return max(abs(motorLeft), abs(motorRight))
    }
}

struct RunEvent: Codable, Identifiable {
    var ms: Int
    var text: String
    var id: String { "\(ms)-\(text)" }
}

struct Run: Codable, Identifiable {
    var id = UUID()
    var start: Date
    var settings: CarSettings
    var samples: [RunSample] = []
    var events: [RunEvent] = []

    var seconds: Int { (samples.last?.ms ?? 0) / 1000 }
    var closest: Int? { samples.compactMap(\.distance).min() }

    var csv: String {
        func cell(_ v: Int?) -> String { v.map(String.init) ?? "" }
        var lines = ["ms,mode,speed,motorL,motorR,lineL,lineM,lineR,distance,servo,rssi"]
        for s in samples {
            let cells = [
                String(s.ms), s.mode?.title ?? "", cell(s.speed), cell(s.motorLeft), cell(s.motorRight),
                cell(s.lineLeft), cell(s.lineMiddle), cell(s.lineRight), cell(s.distance), cell(s.servo), cell(s.rssi),
            ]
            lines.append(cells.joined(separator: ","))
        }
        lines += ["", "ms,event"]
        for e in events {
            lines.append("\(e.ms),\"\(e.text.replacingOccurrences(of: "\"", with: "\"\""))\"")
        }
        return lines.joined(separator: "\n")
    }
}
