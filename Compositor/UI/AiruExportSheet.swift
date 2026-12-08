import AiruCore
import SwiftUI

struct AiruExportSheet: View {
    let raster: ExportRaster
    let finish: (AiruExportResult?) -> Void
    @State private var settings = AiruExportSettings()
    @State private var resolution: AiruResolutionDraft
    @State private var scale = "100%"
    @State private var error: String?
    @State private var invalidSize = false
    @State private var progress: ProgressUpdate?
    @State private var task: Task<Void, Never>?
    @State private var finished = false
    @FocusState private var field: Field?
    private enum Field: Hashable { case width, height, scale }

    init(raster: ExportRaster, finish: @escaping (AiruExportResult?) -> Void) {
        self.raster = raster
        self.finish = finish
        _resolution = State(initialValue: AiruResolutionDraft(baseWidth: raster.image.width, baseHeight: raster.image.height))
    }

    private var dimensions: (width: Int, height: Int) {
        (try? settings.resize.dimensions(width: raster.image.width, height: raster.image.height))
            ?? (raster.image.width, raster.image.height)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Export with Airu").font(.title2.bold()).modifier(PanelTitleColor())
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .bottom, spacing: 12) {
                    sizeField("Width", placeholder: String(dimensions.width), text: $resolution.width, field: .width)
                    Text("×").foregroundStyle(.secondary).padding(.bottom, 5)
                    sizeField("Height", placeholder: String(dimensions.height), text: $resolution.height, field: .height)
                    sizeField("Scale", placeholder: "100%", text: $scale, field: .scale)
                }
                .help("One dimension keeps proportions. Enter both for an exact size with a centered crop. Scale is relative to the original canvas.")
                CompositorSegmentedPicker("Format", selection: $settings.format,
                                          options: AiruExportFormat.allCases, showsLabel: true) { Text($0.rawValue) }
                CompositorSegmentedPicker("Mode", selection: $settings.mode,
                                          options: AiruExportMode.allCases, showsLabel: true) { Text($0.rawValue) }
                if settings.format == .png {
                    Toggle("Transparent BG", isOn: $settings.transparentBackground)
                        .toggleStyle(.checkbox)
                        .help("Keep transparent canvas areas. Turn off to fill them with white.")
                }
                if settings.format == .jpeg {
                    Text("Transparent areas will be filled with white.").font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(task != nil)
            if let progress {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress.fraction)
                    Text(progress.message).font(.caption).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                Button("Cancel") { complete(nil) }.configuredNativeShortcut(.escape)
                    .buttonStyle(.bordered)
                Spacer()
                Button("Export") { export() }.configuredNativeShortcut(.return)
                    .buttonStyle(.borderedProminent).tint(.blue).disabled(task != nil)
            }
        }
        .textFieldStyle(.roundedBorder).padding(24).frame(width: 440).roundedControls().panelSurface()
        .onChange(of: field) { old, _ in if let old { _ = commit(old) } }
        .onDisappear { task?.cancel() }
    }

    private func sizeField(_ title: String, placeholder: String, text: Binding<String>, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            TextField(placeholder, text: text).focused(self.$field, equals: field)
                .onSubmit { _ = commit(field) }
                .accessibilityLabel(title == "Scale" ? "Scale percent" : "Output \(title.lowercased()) in pixels")
        }.frame(maxWidth: .infinity)
    }

    @discardableResult private func commit(_ field: Field) -> Bool {
        do {
            switch field {
            case .scale:
                if scale == "Custom" { return true }
                guard let value = Double(scale.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) else {
                    throw AiruError("invalidDimensions", "Enter a valid scale percentage.")
                }
                let resize = ResizeOptions.scale(value)
                let target = try resize.dimensions(width: raster.image.width, height: raster.image.height)
                settings.resize = resize
                resolution = AiruResolutionDraft(baseWidth: target.width, baseHeight: target.height)
            case .width, .height:
                let target = try resolution.commitDimensions()
                settings.resize = .resolution(width: target.width, height: target.height)
            }
            scale = try settings.resize.percentage(width: raster.image.width, height: raster.image.height)
                .map { String(format: "%g%%", $0) } ?? "Custom"
            error = nil
            invalidSize = false
            return true
        } catch {
            self.error = error.localizedDescription
            invalidSize = true
            return false
        }
    }

    private func export() {
        guard task == nil, !finished else { return }
        if let field, !commit(field) { return }
        // A failed field commit must be corrected before the last valid size can be exported.
        guard !invalidSize else { return }
        field = nil
        let requested = settings
        error = nil
        task = Task {
            do {
                let result = try await AiruExporter.shared.encode(raster, settings: requested) { update in
                    await MainActor.run { if !finished { progress = update } }
                }
                try Task.checkCancellation()
                complete(result)
            } catch is CancellationError {
                // Cancel dismisses the sheet; no partial output is written.
            } catch {
                guard !finished else { return }
                self.error = error.localizedDescription
                progress = nil
                task = nil
            }
        }
    }

    private func complete(_ result: AiruExportResult?) {
        guard !finished else { return }
        finished = true
        task?.cancel()
        task = nil
        finish(result)
    }
}
