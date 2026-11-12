import SwiftUI

struct ColorFillControls: View {
    @Bindable var session: EditorSession
    let layerID: UUID
    let documentID: UUID?

    private var color: Binding<PaletteColor> {
        Binding(get: {
            let value = session.document?.layers.first(where: { $0.id == layerID })?.adjustment?.colorFill
                ?? AdjustmentColor(red: 0, green: 0, blue: 0)
            return PaletteColor(red: value.red, green: value.green, blue: value.blue)
        }, set: { color in
            session.setColorFill(color, layerID: layerID, documentID: documentID)
        })
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("Color Fill").font(.headline)
            Spacer()
            DialogColorSwatch(title: "Fill Color", color: color, session: session)
                .frame(width: 52, height: 32)
                .accessibilityIdentifier("colorFillColor")
        }
        .padding(12)
        .onChange(of: session.colorPicker == nil) { _, closed in
            if closed { session.separateDockedAdjustmentUndoStep() }
        }
    }
}
