//
//  CutterConnection.swift
//  HairBarbot
//
//  The phone's link to the cutter, for now over Wi-Fi to the PC controller (pc/app.py).
//  The PC already knows where the cutter is on the head (IMU + AprilTags) and moves the
//  guard to the chosen style's length there continuously, as the cutter moves (homed once at the start).
//  The phone sends the style (POST /api/start), shows the live state (GET /api/state)
//  and can always stop the cut (POST /api/stop).
//
//  On the PC:  python app.py --sim --lan        (no hardware, for trying the app)
//              python app.py --port <serial> --lan
//  Phone and PC on the same Wi-Fi; type the address the PC prints, like 192.168.1.20:5000.
//
//  Later the same screens can use Bluetooth straight to the board (Shared/CutterLink.swift)
//  by replacing the inside of this class.
//

import Observation
import SwiftUI

/// The parts of GET /api/state the app uses.
struct ControllerStatus: Decodable {
    struct Location: Decodable {
        var yaw: Double
        var pitch: Double
        var region: String
        var in_zone: Bool
    }
    struct Live: Decodable {
        var need_guard: Double?
        var hint: String?
        var block: String?
        var placements: Int?
        var elapsed: Double?
    }
    struct Machine: Decodable {
        var `guard`: Double?
        var target: Double?
        var homed: Bool?
    }
    struct Calibration: Decodable {
        var calibrated: Bool
    }

    var state: String          // NOT_HOMED, HOMING, IDLE, CALIBRATING, READY, CUTTING, DONE, FAULT, ...
    var message: String
    var busy: Bool?
    var sim: Bool?
    var fault: String?
    var location: Location?
    var live: Live?
    var machine: Machine?
    var calibration: Calibration?

    var isCutting: Bool { state == "CUTTING" }
    /// Stopped or faulted: needs Clear fault before anything else.
    var isStopped: Bool { state == "STOPPED" || state == "FAULT" }
    var canStart: Bool { state == "READY" || state == "DONE" }
}

private struct ControllerReply: Decodable {
    var ok: Bool
    var error: String?
    var status: ControllerStatus?
}

enum CutterError: LocalizedError {
    case badAddress, controller(String), unreachable(String)
    var errorDescription: String? {
        switch self {
        case .badAddress: "Type the address the PC shows, like 192.168.1.20:5000."
        case .controller(let m): m
        case .unreachable(let m): "Couldn't reach the HairBarbot controller. Check the PC is running it with --lan and is on the same Wi-Fi. (\(m))"
        }
    }
}

@Observable
final class CutterConnection {
    /// The PC controller's address, remembered between launches.
    var address: String = UserDefaults.standard.string(forKey: "controllerAddress") ?? "" {
        didSet { UserDefaults.standard.set(address, forKey: "controllerAddress") }
    }
    /// True once the controller answered.
    private(set) var isConnected = false
    private(set) var status: ControllerStatus?
    private(set) var lastError: String?
    /// Shows the connect sheet.
    var showingConnect = false

    private var pollTask: Task<Void, Never>?

    /// Opens the connect sheet.
    func connect() { showingConnect = true }

    func disconnect() {
        stopPolling()
        isConnected = false
        status = nil
    }

    private var baseURL: URL? {
        var a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return nil }
        if !a.hasPrefix("http://") && !a.hasPrefix("https://") { a = "http://" + a }
        guard var c = URLComponents(string: a), c.host != nil else { return nil }
        if c.port == nil { c.port = 5000 }
        c.path = ""
        return c.url
    }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> ControllerStatus? {
        guard let base = baseURL else { throw CutterError.badAddress }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 4
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else if method == "POST" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
        }
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(for: req)
        } catch {
            isConnected = false
            throw CutterError.unreachable(error.localizedDescription)
        }
        isConnected = true
        if path == "api/state" {
            let s = try JSONDecoder().decode(ControllerStatus.self, from: data)
            status = s
            return s
        }
        let reply = try JSONDecoder().decode(ControllerReply.self, from: data)
        if let s = reply.status { status = s }
        if !reply.ok { throw CutterError.controller(reply.error ?? "The controller said no.") }
        return reply.status
    }

    /// Checks the address by asking for the state. Returns true if the controller answered.
    @discardableResult
    func refresh() async -> Bool {
        do {
            _ = try await request("GET", "api/state")
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Homes the guard on the Hall sensor (needed once after the board starts).
    func home() async throws { _ = try await request("POST", "api/home") }

    /// Uses the standard sensor calibration (fine for the simulation and bench tests).
    func useDefaultCalibration() async throws { _ = try await request("POST", "api/calibrate/default") }

    /// Sends the style and starts the haircut. The PC then sets the guard for every spot.
    func start(_ plan: HaircutPlan) async throws {
        var lengths: [String: Double] = [:]
        for r in HeadRegion.allCases { lengths[r.rawValue] = plan.length(r) }
        let body: [String: Any] = ["lengths": lengths,
                                   "fade_to": plan.fadeTo.map { $0 as Any } ?? NSNull(),
                                   "style": plan.key]
        _ = try await request("POST", "api/start", body: body)
    }

    /// Stops the blade and the guard right away.
    func stop() async {
        do { _ = try await request("POST", "api/stop") } catch { lastError = error.localizedDescription }
    }

    func finish() async throws { _ = try await request("POST", "api/finish") }

    /// Clears a stop or fault (the controller then asks to home again if it needs to).
    func reset() async throws { _ = try await request("POST", "api/reset") }

    /// Keeps `status` fresh (about 4 times a second) while a screen needs it.
    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }
}

/// "Cutter connected / not connected" with a Connect button. Used on Home and before a cut.
struct CutterCard: View {
    @Environment(CutterConnection.self) private var cutter

    var body: some View {
        @Bindable var cutter = cutter
        HStack(spacing: 14) {
            Image(systemName: cutter.isConnected ? "checkmark.circle.fill" : "wifi")
                .font(.title2)
                // green only for "connected" (style guide: status colors are functional)
                .foregroundStyle(cutter.isConnected ? Color.brand.ok : Color.brand.muted)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Cutter")
                    .font(.subheadline)
                    .foregroundStyle(Color.brand.muted)
                Text(cutter.isConnected ? "Connected to \(cutter.address)" : "Not connected")
                    .font(.headline)
                    .foregroundStyle(Color.brand.ink)
                    .lineLimit(1)
                if cutter.isConnected, let s = cutter.status {
                    Text(s.message)
                        .font(.subheadline)
                        .foregroundStyle(Color.brand.muted)
                        .lineLimit(2)
                }
            }
            Spacer()
            Button(cutter.isConnected ? "Change" : "Connect") { cutter.connect() }
                .font(.headline)
                .foregroundStyle(Color.brand.primary)
                .buttonStyle(.plain)
        }
        .brandCard()
        .sheet(isPresented: $cutter.showingConnect) {
            ConnectSheet()
        }
    }
}

/// Type the PC controller's address and test it.
struct ConnectSheet: View {
    @Environment(CutterConnection.self) private var cutter
    @Environment(\.dismiss) private var dismiss
    @State private var checking = false
    @State private var message: String?

    var body: some View {
        @Bindable var cutter = cutter
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect to the cutter")
                .font(.title3.bold())
                .foregroundStyle(Color.brand.ink)
                .padding(.top, 8)
            Text("Start the HairBarbot controller on the PC with --lan, then type the address it shows. The phone and the PC need to be on the same Wi-Fi.")
                .font(.body)
                .foregroundStyle(Color.brand.muted)
            TextField("192.168.1.20:5000", text: $cutter.address)
                .font(.body.monospaced())
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(14)
                .background(Color.brand.surface, in: RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                    .strokeBorder(Color.brand.line, lineWidth: BrandMetrics.borderWidth))
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Color.brand.ink)
            }
            Spacer()
            Button(checking ? "Connecting…" : "Connect") {
                checking = true
                message = nil
                Task {
                    if await cutter.refresh() {
                        dismiss()
                    } else {
                        message = cutter.lastError
                    }
                    checking = false
                }
            }
            .buttonStyle(.brandPrimary)
            .disabled(checking || cutter.address.isEmpty)
            Button("Cancel") { dismiss() }
                .font(.headline)
                .foregroundStyle(Color.brand.primary)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(24)
        .brandBackground()
        .presentationDetents([.medium, .large])
    }
}

/// A small sheet for features that aren't built yet.
struct ComingSoonSheet: View {
    let systemImage: String
    let title: String
    let message: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundStyle(Color.brand.primary)
                .padding(.top, 28)
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(Color.brand.ink)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.body)
                .foregroundStyle(Color.brand.muted)
                .multilineTextAlignment(.center)
            Spacer()
            Button("OK") { dismiss() }
                .buttonStyle(.brandPrimary)
        }
        .padding(24)
        .brandBackground()
        .presentationDetents([.medium])
    }
}
