import SwiftUI

struct LayerAppearanceControls: View {
    @Bindable var session: EditorSession
    let layerID: UUID?
    @State private var percentage = "100"
    @State private var stepper = ArrowStepper()
    @FocusState private var focused: Bool
    @State private var editingSelection: Set<UUID>?
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Blend").font(.caption)
                BlendModePicker(session: session)
            }.disabled(!session.canEditAppearance)
            HStack(spacing: 6) {
                Text("Opacity").font(.caption)
                    .scrubbable(sensitivity: 1,
                                value: Binding<Double>(get: { sliderOpacity * 100 }, set: step),
                                range: 0...100,
                                onStart: { session.beginOpacityEdit() },
                                onEnd: { session.finishOpacityEdit() })
                AppSlider(value: Binding(get: { sliderOpacity },
                                      set: { session.setLayerOpacity($0) }), in: 0...1,
                       onEditingChanged: { if $0 { session.beginOpacityEdit() } else { session.finishOpacityEdit() } })
                    .accessibilityValue(session.selectedLayersOpacity.map { "\(Int(($0 * 100).rounded())) percent" } ?? "Mixed")
                HStack(spacing: 2) {
                    TextField("Opacity percent", text: $percentage)
                        .textFieldStyle(.roundedBorder).frame(width: 44).focused($focused)
                        .onSubmit { releaseFocus() }
                        .onExitCommand { releaseFocus() }
                        .onChange(of: focused) { _, isFocused in
                            if isFocused { editingSelection = session.selectedLayerIDs }
                            else { applyPercentage(); editingSelection = nil }
                        }
                        .arrowSteps(editing: focused, stepper: stepper,
                                    value: { (sliderOpacity * 100).rounded() },
                                    change: { step($0) })
                    Text("%").font(.caption)
                }
            }
        }.padding(12).disabled(!session.canEditOpacity)
            .onAppear { sync() }
            .onChange(of: session.selectedLayersOpacity) { _, _ in if !focused { sync() } }
            .onChange(of: session.selectedLayerIDs) { _, _ in
                // A field still losing focus must not apply old text to a newly selected set.
                editingSelection = nil
                focused = false
                sync()
            }
            .onDisappear { session.finishOpacityEdit() }
    }
    /// Up and Down nudge the opacity by one percent, or ten with Shift.
    private func step(_ percent: Double) {
        guard session.activeLayerID == layerID else { return }
        session.setLayerOpacity(min(100, max(0, percent)) / 100)
        sync()
    }
    /// Losing focus applies the value; the canvas takes the focus back so a tool's key works straight away.
    private func releaseFocus() {
        focused = false
        session.canvasFocusRequest += 1
    }
    private var sliderOpacity: Double { session.selectedLayersOpacity ?? session.activeLayer?.opacity ?? 1 }
    private func sync() {
        percentage = session.selectedLayersOpacity.map { String(Int(($0 * 100).rounded())) } ?? "Mixed"
    }
    private func applyPercentage() {
        guard session.activeLayerID == layerID, editingSelection == session.selectedLayerIDs else { sync(); return }
        if let value = Double(percentage), value.isFinite { session.setLayerOpacity(value / 100) }
        sync()
    }
}
