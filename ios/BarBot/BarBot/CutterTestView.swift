//
//  CutterTestView.swift
//  BarBot
//
//  The Cutter tab: test the Rev 3 cutter board over Bluetooth.
//  Connect, watch the live readings, home the rollers (jog, then confirm),
//  set a length, run short motor tests, calibrate counts per mm, and measure
//  the link (status lines per second, longest gap, STOP -> FAULT time).
//

import SwiftUI

struct CutterTestView: View {
    @Environment(CutterLink.self) private var link
    @State private var length = 20.0
    @State private var testPower = 40.0
    @State private var testMs = 200.0
    @State private var countsPerMm = ""
    @State private var command = ""

    var body: some View {
        NavigationStack {
            List {
                connectionSection
                if link.phase == .connected {
                    readingsSection
                    homingSection
                    lengthSection
                    motorTestSection
                    setupSection
                    linkCheckSection
                }
                consoleSection
            }
            .navigationTitle("Cutter")
            .safeAreaInset(edge: .bottom) {
                if link.phase == .connected { stopButton }
            }
        }
    }

    private var state: Int { link.status?.state ?? -1 }

    // MARK: Connection

    private var connectionSection: some View {
        Section("Connection") {
            switch link.phase {
            case .bluetoothOff:
                Label("Bluetooth is off", systemImage: "antenna.radiowaves.left.and.right.slash")
            case .notAllowed:
                Label("Bluetooth not allowed. Turn it on in Settings → BarBot.", systemImage: "lock")
            case .idle:
                Button("Scan for cutters") { link.startScan() }
            case .scanning:
                HStack {
                    ProgressView()
                    Text("Scanning…")
                    Spacer()
                    Button("Stop") { link.stopScan() }
                }
                ForEach(link.found) { cutter in
                    Button {
                        link.connect(cutter.id)
                    } label: {
                        HStack {
                            Text(cutter.name)
                            Spacer()
                            Text("\(cutter.rssi) dBm").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            case .connecting:
                HStack {
                    ProgressView()
                    Text("Connecting to \(link.connectedName ?? "cutter")…")
                    Spacer()
                    Button("Cancel") { link.disconnect() }
                }
            case .connected:
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(link.connectedName ?? "Cutter")
                    Spacer()
                    if let rssi = link.rssi {
                        Text("\(rssi) dBm").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                Button("Disconnect", role: .destructive) { link.disconnect() }
            }
        }
    }

    // MARK: Live readings

    private var readingsSection: some View {
        Section("Live readings") {
            if let s = link.status {
                row("State", s.stateName, color: s.isFault ? .red : (s.state == 2 ? .green : .primary))
                if let fault = link.lastFault { row("Last fault", fault, color: .red) }
                row(s.homed ? "Rollers" : "Moved since power-up",
                    String(format: "%.2f mm → %.2f mm", s.guardMm, s.targetMm))
                if let e = link.extra {
                    row("Encoder", "\(e.encoderCounts) counts")
                    row("Motor power", String(format: "%+.0f %%", e.motorPower))
                    row("Force 1 / 2 / 3", "\(e.force[0]) / \(e.force[1]) / \(e.force[2])")
                }
                if s.imuOK {
                    let a = s.anglesDegrees
                    row("Yaw / pitch / roll", String(format: "%.0f° / %.0f° / %.0f°", a.yaw, a.pitch, a.roll))
                }
                if let m = link.imu {
                    row("IMU samples", String(format: "%.0f / s", link.imuPerSecond))
                    row("IMU calibration", "gyro \(m.gyroCalibrated)/3, accel \(m.accelCalibrated)/3, system \(m.systemCalibrated)/3",
                        color: m.gyroCalibrated == 3 && m.accelCalibrated == 3 ? .green : .orange)
                }
                HStack(spacing: 16) {
                    light("Homed", s.homed)
                    light("IMU OK", s.imuOK)
                    light("Motor on", s.motorPowered)
                    light("Phone", s.phoneConnected)
                }
                .padding(.vertical, 4)
            } else {
                Text("Waiting for status…").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Homing

    private var homingSection: some View {
        Section {
            if state == 1 {
                Text("Jog until the rollers are at their shortest, then confirm.")
                    .font(.subheadline)
                HStack {
                    jog("In 1", -1)
                    jog("In 0.1", -0.1)
                    jog("Out 0.1", 0.1)
                    jog("Out 1", 1)
                }
                Button("This is the shortest (H 1)") { link.send("H 1") }
                    .bold()
                Button("Cancel homing (H 0)", role: .cancel) { link.send("H 0") }
            } else {
                Button(state == 2 ? "Home again (H)" : "Start homing (H)") { link.send("H") }
                    .disabled(state == 4)
            }
        } header: {
            Text("Homing")
        } footer: {
            Text("Start homing drives the rollers out about 3 mm. Then jog in until they reach the shortest position. That spot becomes 3 mm.")
        }
    }

    private func jog(_ title: String, _ mm: Double) -> some View {
        Button(title) { link.send(String(format: "J %.1f", mm)) }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
    }

    // MARK: Length

    private var lengthSection: some View {
        Section {
            VStack(alignment: .leading) {
                HStack {
                    Text("Length")
                    Spacer()
                    Text(String(format: "%.1f mm", length)).monospacedDigit()
                    Button("Send") { link.send(String(format: "G %.1f", length)) }
                        .buttonStyle(.bordered)
                        .disabled(state != 2)
                }
                Slider(value: $length, in: 3...60, step: 0.5)
            }
        } header: {
            Text("Roller length")
        } footer: {
            Text("Only works once homed (state Ready).")
        }
    }

    // MARK: Motor test

    private var motorTestSection: some View {
        Section {
            VStack(alignment: .leading) {
                HStack {
                    Text("Power")
                    Spacer()
                    Text(String(format: "%+.0f %%", testPower)).monospacedDigit()
                }
                Slider(value: $testPower, in: -100...100, step: 5)
            }
            VStack(alignment: .leading) {
                HStack {
                    Text("Time")
                    Spacer()
                    Text(String(format: "%.0f ms", testMs)).monospacedDigit()
                }
                Slider(value: $testMs, in: 50...500, step: 50)
            }
            Button("Run motor test (D)") {
                link.send(String(format: "D %.0f %.0f", testPower, testMs))
            }
            .disabled(state == 4)
        } header: {
            Text("Motor test")
        } footer: {
            Text("Runs the motor for at most 0.5 s. + should move the rollers out (longer) and make the encoder count up. If the motor powers but the encoder doesn't move, the board stops with FAULT STALL.")
        }
    }

    // MARK: Setup

    private var setupSection: some View {
        Section {
            HStack {
                TextField("Counts per mm", text: $countsPerMm)
                    .keyboardType(.decimalPad)
                Button("Set (K)") { link.send("K \(countsPerMm)") }
                    .disabled(Double(countsPerMm) == nil)
                Button("Show") { link.send("K") }
            }
            Button("Restart orientation sensor (I)") { link.send("I") }
            Button("Save IMU calibration (C)") { link.send("C") }
            Button("Reset fault (R)") { link.reset() }
        } header: {
            Text("Setup")
        } footer: {
            Text("Counts per mm: run a motor test, measure how far the rollers moved with calipers, and divide the encoder change by that distance. It's saved on the board.\n\nIMU calibration: hold the cutter still for a few seconds (gyro), then rest it in about 6 different orientations (accel). When both read 3/3, tap Save; the board loads it at every start.")
        }
    }

    // MARK: Link check

    private var linkCheckSection: some View {
        Section {
            row("Status lines", String(format: "%.0f / s", link.statusPerSecond))
            row("Longest gap", String(format: "%.0f ms", link.longestGapMs))
            row("STOP → FAULT", link.stopToFaultMs.map { String(format: "%.0f ms", $0) } ?? "—")
            Button("Reset numbers") { link.resetLinkCheck() }
        } header: {
            Text("Link check")
        } footer: {
            Text("Aim for about 50 lines/s and gaps under 100 ms. STOP → FAULT is only measured when the board isn't already in FAULT.")
        }
    }

    // MARK: Console

    private var consoleSection: some View {
        Section("Console") {
            if link.phase == .connected {
                HStack {
                    TextField("Command, e.g. ?", text: $command)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onSubmit(sendCommand)
                    Button("Send", action: sendCommand).disabled(command.isEmpty)
                }
            }
            if link.log.isEmpty {
                Text("No messages yet").foregroundStyle(.secondary)
            } else {
                ForEach(Array(link.log.reversed().enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .foregroundStyle(line.contains("FAULT") || line.contains("ERR") ? .red : .primary)
                }
            }
        }
    }

    private func sendCommand() {
        let text = command.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if text.uppercased() == "S" { link.stop() } else { link.send(text) }
        command = ""
    }

    // MARK: STOP

    private var stopButton: some View {
        Button {
            link.stop()
        } label: {
            Text("STOP")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, minHeight: 56)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: Small pieces

    private func row(_ title: String, _ value: String, color: Color = .primary) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(color).monospacedDigit()
        }
    }

    private func light(_ title: String, _ on: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(on ? Color.green : Color.secondary.opacity(0.3)).frame(width: 10, height: 10)
            Text(title).font(.caption)
        }
    }
}

#Preview {
    CutterTestView().environment(CutterLink())
}
