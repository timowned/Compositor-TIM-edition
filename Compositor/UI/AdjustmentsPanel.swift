import SwiftUI

/// Both editors share one sidebar; changing tabs keeps the editing session alive.
struct AdjustmentsSidebar: View {
    @Bindable var session: EditorSession
    let width: CGFloat
    @AppStorage("adjustments.visible") private var visible = true

    var body: some View {
        VStack(spacing: 0) {
            LayersHeader(session: session, adjustmentsSelected: $session.showsAdjustmentTab, showsAdjustmentsTab: visible)
            Divider()
            if session.showsCameraRawTab {
                ScrollView(.vertical) {
                    if session.filterEdit?.kind == .cameraRaw {
                        FilterSheet(session: session, docked: true)
                    } else {
                        Text("Select an image layer to edit its Camera Raw settings.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).padding(12)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if visible && session.showsAdjustmentTab {
                AdjustmentsPanel(session: session)
            } else {
                LayersPanel(session: session, width: width, showsHeader: false, showsFooter: false)
                    .frame(maxHeight: .infinity)
            }
            Divider()
            LayersFooter(session: session)
        }
        .frame(width: width)
        .onChange(of: visible) { _, shown in
            if shown { session.showAdjustmentsTab() } else { session.showLayersTab() }
        }
        // Clipping can finish and reopen the same layer between two view updates.
        .task(id: [session.document?.id, session.activeLayerID]) {
            if session.showsCameraRawTab { session.showCameraRawTab() }
        }
        .task(id: session.adjustmentEditGeneration) {
            if let id = session.adjustmentEditingID { await session.beginAdjustmentEditing(id) }
        }
    }
}

struct AdjustmentsPanel: View {
    @Bindable var session: EditorSession
    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if session.dockedAdjustmentTitle != nil {
                    editor
                } else {
                    Text("Choose an adjustment from the Image menu or open an adjustment layer.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(12)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("adjustmentsPanel")
    }

    @ViewBuilder private var editor: some View {
        if let id = session.adjustmentEditingID, session.adjustmentOriginal?.kind == .colorFill {
            ColorFillControls(session: session, layerID: id, documentID: session.document?.id).id(id)
        } else if session.levels != nil {
            LevelsSheet(session: session, docked: true)
        } else if session.hueSaturation != nil {
            HueSaturationSheet(session: session, docked: true)
        } else if let edit = session.filterEdit, edit.kind.isStandardAdjustment, !edit.repeating {
            FilterSheet(session: session, docked: true).id(edit.kind)
        } else {
            ProgressView().controlSize(.small).padding(12)
        }
    }
}
