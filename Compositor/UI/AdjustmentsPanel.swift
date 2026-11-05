import SwiftUI

/// The saved height is a preference: temporarily shortening a window never replaces it.
nonisolated enum AdjustmentsPanelLayout {
    static let defaultHeight = 300.0
    static let headerHeight = 44.0
    static let dividerHeight = 8.0
    static let minimumLayersHeight = 220.0

    static func height(preferred: Double, available: Double) -> Double {
        let available = available.isFinite ? max(0, available) : 0
        let preference = preferred.isFinite ? max(120, preferred) : defaultHeight
        let maximum = min(available, max(headerHeight, available - minimumLayersHeight - dividerHeight))
        return min(preference, maximum)
    }
}

/// Adjustments and Layers share one width, with a separately scrollable adjustment editor above the layer list.
struct AdjustmentsSidebar: View {
    @Bindable var session: EditorSession
    let width: CGFloat
    @AppStorage("adjustments.visible") private var visible = true
    @AppStorage("adjustments.collapsed") private var collapsed = false
    @AppStorage("adjustments.height") private var preferredHeight = AdjustmentsPanelLayout.defaultHeight
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { geometry in
            let height = collapsed ? AdjustmentsPanelLayout.headerHeight :
                AdjustmentsPanelLayout.height(preferred: preferredHeight, available: geometry.size.height)
            VStack(spacing: 0) {
                if visible {
                    AdjustmentsPanel(session: session, collapsed: $collapsed, visible: $visible)
                        .frame(height: min(height, geometry.size.height))
                    if !collapsed {
                        resizeDivider(height: height, available: geometry.size.height)
                    } else {
                        Divider()
                    }
                }
                LayersPanel(session: session, width: width)
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(width: width)

    }

    private func resizeDivider(height: Double, available: Double) -> some View {
        Rectangle().fill(Color.primary.opacity(0.06))
            .frame(height: AdjustmentsPanelLayout.dividerHeight)
            .overlay { Capsule().fill(.secondary.opacity(0.5)).frame(width: 30, height: 2) }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { event in
                    if dragStart == nil { dragStart = height }
                    preferredHeight = AdjustmentsPanelLayout.height(preferred: (dragStart ?? height) + event.translation.height,
                                                                   available: available)
                }
                .onEnded { _ in dragStart = nil })
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
            }
            .onDisappear { dragStart = nil; NSCursor.arrow.set() }
            .accessibilityLabel("Resize Adjustments panel")
            .accessibilityAdjustableAction { direction in
                preferredHeight = AdjustmentsPanelLayout.height(preferred: height + (direction == .increment ? 30 : -30),
                                                               available: available)
            }
    }
}

struct AdjustmentsPanel: View {
    @Bindable var session: EditorSession
    @Binding var collapsed: Bool
    @Binding var visible: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { collapsed.toggle() } label: {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 16, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(collapsed ? "Expand Adjustments" : "Collapse Adjustments")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Adjustments").font(.system(size: 12, weight: .semibold))
                    if let title = session.dockedAdjustmentTitle {
                        Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Button { visible = false } label: {
                    Image(systemName: "xmark").font(.system(size: 10)).frame(width: 24, height: 24)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Hide Adjustments").accessibilityLabel("Hide Adjustments")
            }
            .padding(.horizontal, 10)
            .frame(height: AdjustmentsPanelLayout.headerHeight)
            if !collapsed {
                Divider()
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
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("adjustmentsPanel")
    }

    @ViewBuilder private var editor: some View {
        if session.levels != nil {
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
