import SwiftUI

struct ColorFillControls: View {
    @Bindable var session: EditorSession
    let layerID: UUID
    let documentID: UUID?
    @State private var picker: ColorPickerState
    @State private var width: CGFloat = 261

    init(session: EditorSession, layerID: UUID, documentID: UUID?) {
        self.session = session
        self.layerID = layerID
        self.documentID = documentID
        let value = session.document?.layers.first(where: { $0.id == layerID })?.adjustment?.colorFill
            ?? AdjustmentColor(red: 0, green: 0, blue: 0)
        _picker = State(initialValue: ColorPickerState(target: .dialog(title: "Fill Color"),
            original: PaletteColor(red: value.red, green: value.green, blue: value.blue)))
    }

    private var currentColor: PaletteColor {
        let value = session.document?.layers.first(where: { $0.id == layerID })?.adjustment?.colorFill
            ?? AdjustmentColor(red: 0, green: 0, blue: 0)
        return PaletteColor(red: value.red, green: value.green, blue: value.blue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Color Fill").font(.headline)
            ColorPickerSheet(state: picker, finish: { _ in }, docked: true,
                             fieldSize: max(100, width - 88),
                             finishEditing: { session.separateDockedAdjustmentUndoStep() },
                             changeColor: { session.setColorFill($0, layerID: layerID, documentID: documentID) })
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: currentColor) { _, color in
            if color != picker.color { picker.hsb.setRGB(color) }
        }
        .accessibilityIdentifier("colorFillControls")
    }
}
