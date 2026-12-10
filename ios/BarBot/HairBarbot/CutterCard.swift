//
//  CutterCard.swift
//  HairBarbot
//
//  The cutter over Bluetooth (Shared/CutterLink.swift): the card on Home and Ready, the list of
//  cutters nearby, and naming your cutter ("Bryson's BarBot"), which is saved on the cutter so
//  every phone shows it, and on this phone.
//

import HaircutControl
import SwiftUI

/// "Cutter connected / not connected" with Connect and Rename. Used on Home and before a cut.
struct CutterCard: View {
    @Environment(CutterLink.self) private var link
    @State private var choosing = false
    @State private var naming = false
    /// The cutter this phone already offered to name (so the sheet comes up once per pairing).
    @AppStorage("namePromptedFor") private var namePromptedFor = ""

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title2)
                // green only for "connected" (style guide: status colors are functional)
                .foregroundStyle(link.phase == .connected ? Color.brand.ok : Color.brand.muted)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Cutter")
                    .font(.subheadline)
                    .foregroundStyle(Color.brand.muted)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(Color.brand.ink)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(Color.brand.muted)
                        .lineLimit(2)
                }
            }
            Spacer()
            if link.phase == .connected {
                Menu {
                    Button("Rename", systemImage: "pencil") { naming = true }
                    Button("Disconnect", systemImage: "xmark.circle") { link.disconnect() }
                } label: {
                    Text("Change")
                        .font(.headline)
                        .foregroundStyle(Color.brand.primary)
                        .frame(minHeight: 44)
                }
            } else if link.phase != .connecting {
                Button("Connect") { choosing = true }
                    .font(.headline)
                    .foregroundStyle(Color.brand.primary)
                    .buttonStyle(.plain)
                    .disabled(link.phase == .bluetoothOff || link.phase == .notAllowed)
            }
        }
        .brandCard()
        .sheet(isPresented: $choosing) { ChooseCutterSheet() }
        .sheet(isPresented: $naming) { NameCutterSheet() }
        .onChange(of: link.connectedHasDefaultName, initial: true) { _, isDefault in
            // First time this cutter connects to this phone with its default name: offer to name it.
            guard isDefault, let id = link.connectedID?.uuidString, namePromptedFor != id, !choosing else { return }
            namePromptedFor = id
            naming = true
        }
    }

    private var icon: String {
        switch link.phase {
        case .connected: "checkmark.circle.fill"
        case .bluetoothOff, .notAllowed: "antenna.radiowaves.left.and.right.slash"
        default: "antenna.radiowaves.left.and.right"
        }
    }

    private var title: String {
        switch link.phase {
        case .connected: link.connectedName ?? "Connected"
        case .connecting: "Connecting to \(link.connectedName ?? "your cutter")…"
        case .bluetoothOff: "Bluetooth is off"
        case .notAllowed: "Bluetooth isn't allowed"
        case .idle, .scanning: "Not connected"
        }
    }

    private var detail: String? {
        switch link.phase {
        case .connected:
            guard let s = link.status else { return "Waiting for the cutter…" }
            if s.isFault { return "Stopped: \(link.lastFault ?? "fault")" }
            if link.needsHome || !s.homed { return "Guard not homed yet" }
            return String(format: "Guard at %@ cm", GuardRange.cm(s.guardMm))
        case .notAllowed: return "Allow Bluetooth for HairBarbot in Settings."
        case .bluetoothOff: return "Turn on Bluetooth in Control Center."
        default: return nil
        }
    }
}

/// Cutters nearby: name in large type, the board's id under it.
struct ChooseCutterSheet: View {
    @Environment(CutterLink.self) private var link
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Turn the cutter on and keep it near the phone.")
                        .font(.body)
                        .foregroundStyle(Color.brand.muted)
                    if link.found.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Looking for cutters…")
                                .font(.body)
                                .foregroundStyle(Color.brand.ink)
                        }
                        .brandCard()
                    } else {
                        VStack(spacing: 0) {
                            ForEach(link.found) { cutter in
                                Button {
                                    link.connect(cutter.id)
                                    dismiss()
                                } label: {
                                    row(cutter)
                                }
                                .buttonStyle(.plain)
                                if cutter.id != link.found.last?.id {
                                    Divider().overlay(Color.brand.line)
                                }
                            }
                        }
                        .brandCard(padding: 0)
                    }
                }
                .padding(16)
            }
            .brandBackground()
            .navigationTitle("Connect a cutter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .onAppear { link.startScan() }
        .onDisappear { link.stopScan() }
        .presentationDetents([.medium, .large])
    }

    private func row(_ cutter: CutterLink.FoundCutter) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "scissors")
                .font(.title3)
                .foregroundStyle(Color.brand.primary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(cutter.name)
                    .font(.headline)
                    .foregroundStyle(Color.brand.ink)
                if let id = cutter.boardID, id != cutter.name {
                    Text(id)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(Color.brand.muted)
                }
            }
            Spacer()
            Image(systemName: cutter.rssi > -65 ? "wifi" : cutter.rssi > -80 ? "wifi.exclamationmark" : "wifi.slash")
                .foregroundStyle(Color.brand.muted)
                .accessibilityLabel(cutter.rssi > -65 ? "Close by" : "Far away")
        }
        .padding(16)
        .contentShape(Rectangle())
    }
}

/// Name the connected cutter. Saved on the cutter (phones nearby see it when they scan) and here.
struct NameCutterSheet: View {
    @Environment(CutterLink.self) private var link
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var focused: Bool

    private var cleaned: String { CutterLink.cleanName(name) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Give your cutter a name, so you can tell it's yours when you connect.")
                    .font(.body)
                    .foregroundStyle(Color.brand.ink)
                TextField("For example: My BarBot", text: $name)
                    .font(.title3)
                    .focused($focused)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(save)
                    .padding(14)
                    .background(Color.brand.surface, in: RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                        .strokeBorder(Color.brand.line, lineWidth: BrandMetrics.borderWidth))
                    .onChange(of: name) { _, new in
                        if new.utf8.count > 40 { name = String(new.prefix(40)) }
                    }
                VStack(alignment: .leading, spacing: 6) {
                    if !name.isEmpty && cleaned != name.trimmingCharacters(in: .whitespaces) {
                        Text("Will be saved as “\(cleaned)” (up to \(CutterLink.maxNameLength) plain letters).")
                    }
                    Text("Phones nearby see this name when they look for cutters.")
                    if let id = link.boardID {
                        Text("Cutter ID: \(id)")
                            .monospaced()
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Color.brand.muted)
                Spacer()
                Button("Save Name", action: save)
                    .buttonStyle(.brandPrimary)
                    .disabled(cleaned.isEmpty || link.phase != .connected)
                if let id = link.boardID, link.connectedName != id {
                    Button("Use the original name") {
                        link.resetName()
                        dismiss()
                    }
                    .font(.headline)
                    .foregroundStyle(Color.brand.primary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .padding(20)
            .brandBackground()
            .navigationTitle("Name your cutter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if let current = link.connectedName, !current.hasPrefix("HairBarbot-") { name = current }
            focused = true
        }
    }

    private func save() {
        guard link.rename(name) != nil else { return }
        dismiss()
    }
}
