//
//  HaircutFlowView.swift
//  HairBarbot
//
//  Starting a haircut: choose the person, then the style (shown on their own head), then the
//  Ready checklist and the cutting screen. The phone runs the haircut itself (HaircutSession):
//  it tracks the cutter on the head and sets the guard over Bluetooth for every spot.
//

import HaircutControl
import SwiftUI

// MARK: - 3a. Who's getting the haircut?

struct ChoosePersonScreen: View {
    @Binding var path: [Route]
    let onScan: () -> Void
    @Environment(HeadStore.self) private var heads

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Choose the person whose head was scanned.")
                    .font(.body)
                    .foregroundStyle(Color.brand.muted)
                if heads.heads.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        IconRow(systemImage: "viewfinder",
                                title: "No one scanned yet",
                                detail: "HairBarbot needs a 3D scan of the head before it can cut.")
                        Button("Scan a Head", action: onScan)
                            .buttonStyle(.brandPrimary)
                    }
                    .brandCard(padding: 20)
                } else {
                    VStack(spacing: 0) {
                        ForEach(heads.heads) { head in
                            Button {
                                path.append(.chooseStyle(person: head.name))
                            } label: {
                                PersonRow(head: head)
                            }
                            .buttonStyle(.plain)
                            if head.id != heads.heads.last?.id {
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
        .navigationTitle("Who's getting the haircut?")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 3b. Choose a style

struct ChooseStyleScreen: View {
    let person: String
    @Binding var path: [Route]
    @Environment(HeadStore.self) private var heads
    @State private var plan: HaircutPlan = HaircutStyles.all[0]
    @State private var mesh: HeadMesh?
    @State private var editing = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HeadPreviewCard(mesh: mesh, plan: plan, height: 300)

                    Text("Styles")
                        .font(.headline)
                        .foregroundStyle(Color.brand.ink)
                    VStack(spacing: 10) {
                        ForEach(HaircutStyles.all, id: \.key) { style in
                            styleRow(style)
                        }
                        if plan.key == "custom" {
                            styleRow(plan)
                        }
                    }
                    Button {
                        editing = true
                    } label: {
                        Label("Adjust lengths", systemImage: "slider.horizontal.3")
                            .font(.headline)
                            .foregroundStyle(Color.brand.primary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            Button("Continue with \(plan.name)") {
                path.append(.ready(person: person, plan: plan))
            }
            .buttonStyle(.brandPrimary)
            .padding(16)
        }
        .brandBackground()
        .navigationTitle("Style for \(person)")
        .navigationBarTitleDisplayMode(.inline)
        .task { mesh = await loadHeadMesh(person, from: heads) }
        .sheet(isPresented: $editing) {
            CustomizeLengthsSheet(plan: $plan, mesh: mesh)
        }
    }

    private func styleRow(_ style: HaircutPlan) -> some View {
        let isSelected = style.key == plan.key
        return Button {
            plan = style
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.brand.primary : Color.brand.muted)
                VStack(alignment: .leading, spacing: 4) {
                    Text(style.name)
                        .font(.headline)
                        .foregroundStyle(Color.brand.ink)
                    Text(style.detail)
                        .font(.subheadline)
                        .foregroundStyle(Color.brand.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(style.summary)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.brand.ink)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.brand.surface, in: RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                .strokeBorder(isSelected ? Color.brand.primary : Color.brand.line,
                              lineWidth: isSelected ? 2 : BrandMetrics.borderWidth))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The head, colored by the style, with the length legend.
struct HeadPreviewCard: View {
    let mesh: HeadMesh?
    let plan: HaircutPlan
    var cutterSpot: (yaw: Double, pitch: Double)?
    var height: CGFloat = 300

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                    .fill(Color.brand.surface2)
                if let mesh {
                    HaircutHeadView(mesh: mesh, plan: plan, cutterSpot: cutterSpot)
                        .clipShape(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
                } else {
                    ProgressView()
                }
            }
            .frame(height: height)
            LengthLegend()
        }
    }
}

/// Set the length for each area, and the fade.
struct CustomizeLengthsSheet: View {
    @Binding var plan: HaircutPlan
    let mesh: HeadMesh?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: HaircutPlan = HaircutStyles.all[0]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HeadPreviewCard(mesh: mesh, plan: draft, height: 240)
                    VStack(spacing: 14) {
                        ForEach(HeadRegion.allCases, id: \.self) { region in
                            lengthSlider(region.title, value: lengthBinding(region))
                        }
                        Divider().overlay(Color.brand.line)
                        Toggle(isOn: fadeOn) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Fade").font(.headline).foregroundStyle(Color.brand.ink)
                                Text("Sides and back get shorter toward the bottom.")
                                    .font(.subheadline).foregroundStyle(Color.brand.muted)
                            }
                        }
                        .tint(Color.brand.primary)
                        if draft.fadeTo != nil {
                            lengthSlider("Fade down to", value: fadeBinding)
                        }
                    }
                    .brandCard(padding: 18)
                }
                .padding(16)
            }
            .brandBackground()
            .navigationTitle("Adjust lengths")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        if draft != plan {
                            draft.key = "custom"
                            if !draft.name.hasPrefix("Custom") { draft.name = "Custom (\(plan.name))" }
                            draft.detail = "Your own lengths."
                        }
                        plan = draft
                        dismiss()
                    }
                    .bold()
                }
            }
        }
        .onAppear { draft = plan }
    }

    private func lengthBinding(_ r: HeadRegion) -> Binding<Double> {
        Binding(get: { draft.length(r) }, set: { draft.lengths[r] = $0 })
    }

    private var fadeOn: Binding<Bool> {
        Binding(get: { draft.fadeTo != nil },
                set: { draft.fadeTo = $0 ? GuardRange.min : nil })
    }

    private var fadeBinding: Binding<Double> {
        Binding(get: { draft.fadeTo ?? GuardRange.min }, set: { draft.fadeTo = $0 })
    }

    private func lengthSlider(_ title: String, value: Binding<Double>) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title).font(.body).foregroundStyle(Color.brand.ink)
                Spacer()
                Text("\(GuardRange.cm(value.wrappedValue)) cm")
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.brand.ink)
            }
            Slider(value: value, in: GuardRange.min...GuardRange.max, step: 0.5)
                .tint(Color.brand.primary)
                .accessibilityLabel(title)
                .accessibilityValue("\(GuardRange.cm(value.wrappedValue)) centimeters")
        }
    }
}

