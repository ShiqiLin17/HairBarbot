//
//  CutterLink.swift
//  Shared (BarBot test app now, HairBarbot user app later)
//
//  The Bluetooth link to the HairBarbot cutter (the ESP32 board).
//  The board uses the "Nordic UART Service" layout: we write command lines to RX
//  and get the board's lines back as notifications on TX. The commands are the same
//  text lines as over USB (see firmware/hairbarbot_handheld/hairbarbot_handheld.ino):
//  "HOME", "L 25.4", "MOVE 5", "G 12", "D 40 200", "K 1178", "I", "IC", "S", "R", "STATUS". The board
//  sends "ST ..." 50 times a second, "EX ..." (encoder, motor power, force sensors) and "GS ..." (guard
//  step, Hall sensor, settings) 10 times a second, "EVT ..." as a length change goes along, and
//  "IM ..." (raw IMU samples, ~100 a second) for the Cutter Track fusion.
//
//  The cutter's name: "NAME <text>" saves a name on the board (shown when phones scan),
//  "NAME?" asks for it. The board answers "NAME <id> <name>" (id = HairBarbot-XXXX, fixed).
//  The phone also keeps the name per cutter, because iOS shows a cached name for a while.
//

import CoreBluetooth
import Foundation
import Observation

/// One "ST ..." line from the board.
struct CutterStatus {
    var qw = 1.0, qx = 0.0, qy = 0.0, qz = 0.0   // device orientation (BNO055, IMUPLUS: relative heading)
    var fsrA = 0, fsrB = 0                       // force pads FSR1 / FSR2, raw 0..4095 (higher = pressed harder)
    var guardMm = 0.0                            // guard length now (12.7 = 1/2", at the hard stop)
    var targetMm = 0.0                           // where it's going
    var state = 0                                // 0 not homed, 1 busy, 2 ready, 4 fault
    var flags = 0

    /// Parses "ST qw qx qy qz fsrA fsrB guard target state flags". Nil for any other line.
    init?(line: String) {
        let p = line.split(separator: " ")
        guard p.count == 11, p[0] == "ST",
              let qw = Double(p[1]), let qx = Double(p[2]), let qy = Double(p[3]), let qz = Double(p[4]),
              let fsrA = Int(p[5]), let fsrB = Int(p[6]), let guardMm = Double(p[7]), let target = Double(p[8]),
              let state = Int(p[9]), let flags = Int(p[10]) else { return nil }
        (self.qw, self.qx, self.qy, self.qz) = (qw, qx, qy, qz)
        (self.fsrA, self.fsrB, self.guardMm, self.targetMm, self.state, self.flags) = (fsrA, fsrB, guardMm, target, state, flags)
    }

    var stateName: String {
        switch state {
        case 0: "Not homed"
        case 1: "Busy"
        case 2: "Ready"
        case 4: "Fault"
        default: "State \(state)"
        }
    }
    var isFault: Bool { state == 4 }

    // Flag bits, same as the firmware. (2, 4, 8, 16, 64, 128 were for the older board's
    // clipper, vacuum, E-stop, roller encoder, trigger and permit; always 0 on Rev 3.)
    var homed: Bool { flags & 1 != 0 }
    var imuOK: Bool { flags & 32 != 0 }
    var phoneConnected: Bool { flags & 256 != 0 }
    var motorPowered: Bool { flags & 512 != 0 }
    /// Zeroed at the Hall trigger since the last length change.
    var zeroed: Bool { flags & 1024 != 0 }
    /// The zero length has been measured with calipers (TRIGLEN). Until then the board refuses "G".
    var zeroMeasured: Bool { flags & 2048 != 0 }
    var isBusy: Bool { state == 1 }

    /// Device angles in degrees (yaw around Z, pitch, roll), from the quaternion.
    var anglesDegrees: (yaw: Double, pitch: Double, roll: Double) {
        let roll = atan2(2 * (qw * qx + qy * qz), 1 - 2 * (qx * qx + qy * qy))
        let pitch = asin(max(-1, min(1, 2 * (qw * qy - qz * qx))))
        let yaw = atan2(2 * (qw * qz + qx * qy), 1 - 2 * (qy * qy + qz * qz))
        let d = 180 / Double.pi
        return (yaw * d, pitch * d, roll * d)
    }
}

/// One "EX counts pwm fsr1 fsr2 fsr3" line from the board (10 times a second).
struct CutterExtra {
    var encoderCounts = 0
    var motorPower = 0.0          // %, + = rollers out
    var force: [Int] = [0, 0, 0]  // force sensors, raw 0..4095

    init?(line: String) {
        let p = line.split(separator: " ")
        guard p.count == 6, p[0] == "EX", let counts = Int(p[1]), let pwm = Double(p[2]),
              let f1 = Int(p[3]), let f2 = Int(p[4]), let f3 = Int(p[5]) else { return nil }
        (encoderCounts, motorPower, force) = (counts, pwm, [f1, f2, f3])
    }
}

/// One "GS step hall_mV zeroed trigLen cpm hallMode backlash" line: the guard controller's
/// step and settings (10 times a second).
struct CutterGuardStatus {
    var step = "IDLE"             // IDLE HOMING ZERO_IN ZERO_OUT MOVING SCAN_HOME SCAN_OUT TEST BACKOFF MANUAL FAULT
    var hallMillivolts = 0.0
    var zeroed = false
    var triggerLengthMm = 0.0     // guard length at the Hall trigger
    var countsPerMm = 0.0
    var hallMode = false          // zeroing with the Hall sensor
    var backlashMm = 0.0

    init?(line: String) {
        let p = line.split(separator: " ")
        guard p.count == 8, p[0] == "GS", let mv = Double(p[2]), let z = Int(p[3]),
              let trig = Double(p[4]), let cpm = Double(p[5]), let hall = Int(p[6]),
              let backlash = Double(p[7]) else { return nil }
        step = String(p[1])
        (hallMillivolts, zeroed, triggerLengthMm) = (mv, z == 1, trig)
        (countsPerMm, hallMode, backlashMm) = (cpm, hall == 1, backlash)
    }

    /// The shortest length the board will set (its shortestMm()): in Hall mode the zero + 0.5 mm,
    /// and never nearer the 12.7 mm hard stop than 13.2 mm.
    var shortestMm: Double {
        let softMin = 12.7 + 0.5
        return hallMode ? max(softMin, triggerLengthMm + 0.5) : softMin
    }
}

/// Board messages that change what the app should do (parsed from "EVT ...", "ERR ...", "FAULT ...").
enum CutterEvent: Equatable {
    /// Powered up: ask the user, lift the cutter off the head, then send HOME.
    case needHome
    /// The Hall sensor saw the magnet where the encoder says it shouldn't: lift and HOME again.
    case rehome
    /// Homing finished (guard at its zero).
    case homed
    /// A length change finished, at this length (mm).
    case moveDone(Double)
    case fault(String)
    case error(String)

    init?(line: String) {
        let p = line.split(separator: " ")
        guard let head = p.first else { return nil }
        let rest = p.dropFirst().joined(separator: " ")
        switch head {
        case "EVT":
            guard p.count >= 2 else { return nil }
            switch p[1] {
            case "NEED_HOME": self = .needHome
            case "REHOME": self = .rehome
            case "HOME", "ZEROED", "HHOME": self = .homed
            case "DONE": self = .moveDone(p.count >= 3 ? Double(p[2]) ?? 0 : 0)
            default: return nil
            }
        case "FAULT": self = .fault(rest)
        case "ERR": self = .error(rest)
        default: return nil
        }
    }
}

/// One "IM t_us qw qx qy qz ax ay az lx ly lz gx gy gz cal [f1 f2 f3]" line: a raw BNO055 sample
/// (~100 a second), with the phone time it arrived. Units are the chip's raw integers:
/// quaternion 16384 = 1, acceleration cm/s², turn rate 16 = 1 °/s. Newer firmware adds the three
/// force pads (raw 0..4095, same order as EX: TOUCH1 bottom left, TOUCH2 top, TOUCH3 bottom right; Rev 8 IO36, IO39, IO34).
struct CutterIMULine {
    var boardMicros: Int64
    var q: [Int]           // w, x, y, z
    var acceleration: [Int]
    var linear: [Int]      // gravity removed by the chip
    var gyro: [Int]
    var calibration: UInt8 // bits 7-6 system, 5-4 gyro, 3-2 accel, 1-0 mag (3 = done)
    /// Force pads at the same board time (nil from older firmware).
    var force: [Int]?
    /// `ProcessInfo.systemUptime` when the Bluetooth packet arrived (the ARFrame clock).
    var arrival: TimeInterval

    init?(line: Substring, arrival: TimeInterval) {
        let p = line.split(separator: " ")
        guard p.count == 16 || p.count == 19, p[0] == "IM", let t = Int64(p[1]) else { return nil }
        let n = p[2...14].compactMap { Int($0) }
        guard n.count == 13, let cal = UInt8(p[15]) else { return nil }
        if p.count == 19 {
            let f = p[16...18].compactMap { Int($0) }
            guard f.count == 3 else { return nil }
            force = f
        }
        boardMicros = t
        q = Array(n[0..<4])
        acceleration = Array(n[4..<7])
        linear = Array(n[7..<10])
        gyro = Array(n[10..<13])
        calibration = cal
        self.arrival = arrival
    }

    var gyroCalibrated: Int { Int(calibration >> 4) & 3 }
    var accelCalibrated: Int { Int(calibration >> 2) & 3 }
    var systemCalibrated: Int { Int(calibration >> 6) & 3 }
}

@Observable
final class CutterLink: NSObject {
    static let serviceID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")   // phone -> board
    static let txID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")   // board -> phone

    enum Phase: Equatable {
        case bluetoothOff, notAllowed, idle, scanning, connecting, connected
    }

    struct FoundCutter: Identifiable {
        let id: UUID
        var name: String
        var rssi: Int
        /// The board's fixed id ("HairBarbot-3F2A"), when known: shown under a custom name.
        var boardID: String?
    }

    // MARK: What the screens read

    private(set) var phase: Phase = .idle
    private(set) var found: [FoundCutter] = []
    private(set) var connectedName: String?
    /// The connected cutter (its iOS identifier).
    private(set) var connectedID: UUID?
    /// The connected board's fixed id ("HairBarbot-3F2A"), from its NAME reply.
    private(set) var boardID: String?
    private(set) var status: CutterStatus?
    /// `ProcessInfo.systemUptime` of the newest ST line (the ARFrame clock), for "is the link alive".
    private(set) var statusUptime: TimeInterval?
    /// The newest board event, with a counter so screens can react to each one once.
    private(set) var lastEvent: (count: Int, event: CutterEvent)?
    /// The board asked to be homed (power-up or EVT REHOME) and hasn't been yet.
    private(set) var needsHome = false
    private(set) var extra: CutterExtra?
    private(set) var guardStatus: CutterGuardStatus?
    /// The newest guard line ("EVT ...", "MOVED ...", "DONE", "HOMED", "OK ...", "ERR ...", "FAULT ...")
    /// with a counter, so screens can wait for a reply. Cleared when the link drops.
    private(set) var lastReply: (count: Int, line: String)?
    /// The latest "FAULT <reason>" (cleared by reset()).
    private(set) var lastFault: String?
    /// Every line except "ST", plus what we sent (">"). Newest last, at most 50.
    private(set) var log: [String] = []
    private(set) var rssi: Int?

    /// Called for every IM line, on the main thread (~100 a second). Not observed by SwiftUI.
    @ObservationIgnored var onIMU: ((CutterIMULine) -> Void)?
    /// The newest IM line, refreshed at most 10 times a second (for screens).
    private(set) var imu: CutterIMULine?
    private(set) var imuPerSecond = 0.0

    // Link check numbers.
    private(set) var statusPerSecond = 0.0
    private(set) var longestGapMs = 0.0
    /// Time from sending "S" to the "FAULT" line coming back.
    private(set) var stopToFaultMs: Double?

    // MARK: Inside

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var cutter: CBPeripheral?
    private var rx: CBCharacteristic?
    private var incoming = Data()
    private var userDisconnected = false
    private var statusTimes: [Date] = []
    private var lastStatusTime: Date?
    private var stopSentAt: Date?
    private var rssiTimer: Timer?
    @ObservationIgnored private var imuCount = 0
    @ObservationIgnored private var imuCountStart = Date()
    @ObservationIgnored private var imuShownAt = Date.distantPast

    private static let lastCutterKey = "CutterLink.lastCutter"
    private static let namesKey = "CutterLink.names"
    private static let boardIDsKey = "CutterLink.boardIDs"
    /// Longest name the board accepts (bytes; it goes in the Bluetooth scan response).
    static let maxNameLength = 20

    override init() {
        super.init()
        // Main queue: callbacks arrive on the main thread, where the screens read these values.
        central = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: Actions

    func startScan() {
        guard central.state == .poweredOn, phase == .idle || phase == .scanning else { return }
        found = []
        phase = .scanning
        central.scanForPeripherals(withServices: [Self.serviceID])
    }

    func stopScan() {
        central.stopScan()
        if phase == .scanning { phase = .idle }
    }

    func connect(_ id: UUID) {
        guard let p = peripherals[id] else { return }
        central.stopScan()
        userDisconnected = false
        cutter = p
        p.delegate = self
        connectedName = savedName(for: id) ?? p.name
        phase = .connecting
        central.connect(p)
    }

    func disconnect() {
        userDisconnected = true
        UserDefaults.standard.removeObject(forKey: Self.lastCutterKey)
        if let cutter { central.cancelPeripheralConnection(cutter) }
    }

    /// Sends one command line, e.g. "G 12".
    func send(_ line: String) {
        guard let cutter, let rx, phase == .connected else { return }
        cutter.writeValue(Data((line + "\n").utf8), for: rx, type: .withoutResponse)
        addToLog("> " + line)
    }

    /// Sets the guard length (mm) with "G": for programs that re-send often. The board acts only on
    /// a change of 0.5 mm or more from its target, and only once homed with its zero measured.
    func setGuard(_ mm: Double) {
        send(String(format: "G %.2f", mm))
    }

    // MARK: The cutter's name

    /// The name saved on this phone for a cutter (nil = never named here).
    func savedName(for id: UUID) -> String? {
        (UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String])?[id.uuidString]
    }

    /// The name to show for a cutter: the one saved here, else what it advertises.
    func displayName(for id: UUID, advertised: String?) -> String {
        savedName(for: id) ?? advertised ?? "HairBarbot"
    }

    /// The connected cutter still has the board's default name and hasn't been named on this phone.
    var connectedHasDefaultName: Bool {
        guard let id = connectedID, phase == .connected else { return false }
        return savedName(for: id) == nil && (connectedName ?? "").hasPrefix("HairBarbot-")
    }

    /// Makes a name the board accepts: printable ASCII (curly apostrophes straightened), trimmed,
    /// at most `maxNameLength` bytes. Empty = not a usable name.
    static func cleanName(_ text: String) -> String {
        let straight = text.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        let ascii = String(straight.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }.map(Character.init))
        return String(ascii.trimmingCharacters(in: .whitespaces).prefix(maxNameLength))
            .trimmingCharacters(in: .whitespaces)
    }

    /// Renames the connected cutter: on the board (other phones see it too) and on this phone.
    /// - Returns: the name used, or nil if it wasn't usable or no cutter is connected.
    @discardableResult
    func rename(_ text: String) -> String? {
        let name = Self.cleanName(text)
        guard !name.isEmpty, name != "-", let id = connectedID, phase == .connected else { return nil }
        var names = (UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String]) ?? [:]
        names[id.uuidString] = name
        UserDefaults.standard.set(names, forKey: Self.namesKey)
        connectedName = name
        send("NAME " + name)
        return name
    }

    /// Goes back to the board's default name (HairBarbot-XXXX).
    func resetName() {
        guard let id = connectedID, phase == .connected else { return }
        var names = (UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String]) ?? [:]
        names[id.uuidString] = nil
        UserDefaults.standard.set(names, forKey: Self.namesKey)
        send("NAME -")
        connectedName = boardID ?? connectedName
    }

    private func savedBoardID(for id: UUID) -> String? {
        (UserDefaults.standard.dictionary(forKey: Self.boardIDsKey) as? [String: String])?[id.uuidString]
    }

    /// "NAME <id> <name>": the board's fixed id and its saved name.
    private func handleName(_ line: String) {
        let p = line.split(separator: " ", maxSplits: 2)
        guard p.count >= 2, p[0] == "NAME" else { return }
        let id = String(p[1])
        let name = p.count == 3 ? String(p[2]) : id
        boardID = id
        if let cid = connectedID {
            var ids = (UserDefaults.standard.dictionary(forKey: Self.boardIDsKey) as? [String: String]) ?? [:]
            ids[cid.uuidString] = id
            UserDefaults.standard.set(ids, forKey: Self.boardIDsKey)
            // Named on another phone: take the board's name, unless this phone has its own.
            if savedName(for: cid) == nil, name != id {
                var names = (UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String]) ?? [:]
                names[cid.uuidString] = name
                UserDefaults.standard.set(names, forKey: Self.namesKey)
            }
            connectedName = savedName(for: cid) ?? name
        }
    }

    /// STOP: the board turns the motor off and goes to FAULT.
    func stop() {
        stopSentAt = Date()
        send("S")
    }

    /// Clears a fault ("R").
    func reset() {
        lastFault = nil
        send("R")
    }

    func resetLinkCheck() {
        longestGapMs = 0
        stopToFaultMs = nil
        statusTimes = []
        lastStatusTime = nil
    }

    // MARK: Incoming lines

    private func received(_ data: Data, arrival: TimeInterval) {
        incoming.append(data)
        while let newline = incoming.firstIndex(of: 0x0A) {
            let lineData = incoming[incoming.startIndex..<newline]
            incoming.removeSubrange(incoming.startIndex...newline)
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("IM ") {
                handleIMU(line, arrival: arrival)
            } else if !line.isEmpty {
                handle(line)
            }
        }
        if incoming.count > 512 { incoming.removeAll() }   // garbage without newlines
    }

    private func handle(_ line: String) {
        if let s = CutterStatus(line: line) {
            if s.homed && !(status?.homed ?? false) { needsHome = false }
            status = s
            statusUptime = ProcessInfo.processInfo.systemUptime
            countStatus()
            return
        }
        if let e = CutterExtra(line: line) {
            extra = e
            return
        }
        if let g = CutterGuardStatus(line: line) {
            guardStatus = g
            return
        }
        addToLog(line)
        lastReply = ((lastReply?.count ?? 0) + 1, line)
        if line.hasPrefix("NAME ") { handleName(line) }
        if let event = CutterEvent(line: line) {
            switch event {
            case .needHome, .rehome: needsHome = true
            case .homed: needsHome = false
            default: break
            }
            lastEvent = ((lastEvent?.count ?? 0) + 1, event)
        }
        if line.hasPrefix("FAULT") {
            lastFault = String(line.dropFirst(6))
            if let sent = stopSentAt {
                stopToFaultMs = Date().timeIntervalSince(sent) * 1000
                stopSentAt = nil
            }
        }
    }

    private func handleIMU(_ line: String, arrival: TimeInterval) {
        guard let sample = CutterIMULine(line: Substring(line), arrival: arrival) else { return }
        onIMU?(sample)
        imuCount += 1
        let now = Date()
        if now.timeIntervalSince(imuShownAt) >= 0.1 {
            imu = sample
            imuShownAt = now
        }
        let elapsed = now.timeIntervalSince(imuCountStart)
        if elapsed >= 1 {
            imuPerSecond = Double(imuCount) / elapsed
            imuCount = 0
            imuCountStart = now
        }
    }

    private func countStatus() {
        let now = Date()
        if let last = lastStatusTime {
            longestGapMs = max(longestGapMs, now.timeIntervalSince(last) * 1000)
        }
        lastStatusTime = now
        statusTimes.append(now)
        statusTimes.removeAll { now.timeIntervalSince($0) > 1 }
        statusPerSecond = Double(statusTimes.count)
    }

    private func addToLog(_ line: String) {
        let time = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()
            .secondFraction(.fractional(2)))
        log.append("\(time)  \(line)")
        if log.count > 50 { log.removeFirst(log.count - 50) }
    }

    private func linkReady(_ peripheral: CBPeripheral) {
        phase = .connected
        connectedID = peripheral.identifier
        boardID = savedBoardID(for: peripheral.identifier)
        connectedName = savedName(for: peripheral.identifier) ?? peripheral.name
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.lastCutterKey)
        resetLinkCheck()
        addToLog("Connected to \(connectedName ?? "cutter")")
        send("NAME?")
        rssiTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.cutter?.readRSSI() }
        }
        RunLoop.main.add(timer, forMode: .common)
        rssiTimer = timer
    }

    private func linkLost() {
        rssiTimer?.invalidate()
        rssiTimer = nil
        rx = nil
        status = nil
        statusUptime = nil
        extra = nil
        guardStatus = nil
        lastReply = nil
        imu = nil
        imuPerSecond = 0
        rssi = nil
        incoming.removeAll()
        statusPerSecond = 0
    }

    /// Reconnects to the last cutter. iOS keeps trying until it's back in range.
    private func reconnectToLast() {
        guard let text = UserDefaults.standard.string(forKey: Self.lastCutterKey),
              let id = UUID(uuidString: text),
              let p = central.retrievePeripherals(withIdentifiers: [id]).first else { return }
        peripherals[id] = p
        cutter = p
        p.delegate = self
        connectedName = savedName(for: id) ?? p.name
        phase = .connecting
        central.connect(p)
    }
}

// MARK: - CoreBluetooth callbacks (main queue)

extension CutterLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn:
                if phase == .bluetoothOff || phase == .notAllowed { phase = .idle }
                if phase == .idle { reconnectToLast() }
            case .unauthorized:
                phase = .notAllowed
            default:
                linkLost()
                phase = .bluetoothOff
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        MainActor.assumeIsolated {
            peripherals[peripheral.identifier] = peripheral
            let id = peripheral.identifier
            let name = displayName(for: id, advertised: advName ?? peripheral.name)
            let board = savedBoardID(for: id) ?? ((advName ?? "").hasPrefix("HairBarbot-") ? advName : nil)
            if let i = found.firstIndex(where: { $0.id == id }) {
                found[i].name = name
                found[i].rssi = RSSI.intValue
                found[i].boardID = board
            } else {
                found.append(FoundCutter(id: id, name: name, rssi: RSSI.intValue, boardID: board))
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            peripheral.discoverServices([Self.serviceID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            addToLog("Couldn't connect: \(error?.localizedDescription ?? "unknown")")
            linkLost()
            phase = .idle
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            linkLost()
            if userDisconnected {
                addToLog("Disconnected")
                cutter = nil
                connectedName = nil
                connectedID = nil
                boardID = nil
                phase = .idle
            } else {
                // Dropped (out of range, board reset): keep trying until it's back.
                addToLog("Link lost: \(error?.localizedDescription ?? "no reason given"). Reconnecting…")
                phase = .connecting
                central.connect(peripheral)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID }) else {
                addToLog("This device has no HairBarbot service")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            peripheral.discoverCharacteristics([Self.rxID, Self.txID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        MainActor.assumeIsolated {
            for c in service.characteristics ?? [] {
                if c.uuid == Self.rxID { rx = c }
                if c.uuid == Self.txID { peripheral.setNotifyValue(true, for: c) }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            if characteristic.uuid == Self.txID, characteristic.isNotifying, rx != nil {
                linkReady(peripheral)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard characteristic.uuid == Self.txID, let data = characteristic.value else { return }
        let arrival = ProcessInfo.processInfo.systemUptime
        MainActor.assumeIsolated { received(data, arrival: arrival) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        MainActor.assumeIsolated { rssi = RSSI.intValue }
    }
}
