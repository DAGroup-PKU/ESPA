// SPDX-License-Identifier: MIT

#if os(iOS)
import SwiftUI
import AppUI
import LLMCore

/// One catalog card, data-driven so every model renders the same anatomy. Reused by the Explore detail.
struct ModelCard: View {
    @Bindable var models: ModelManager
    let model: LLMModel
    let context: Int
    let enginePreference: EnginePreference
    let isRecommended: Bool
    @Binding var engineSel: EngineKind?
    @Binding var quantSel: QuantSpec?
    var onPrepare: ((LLMModel, LLMVariant) -> Void)? = nil
    var onUse: (LLMModel, LLMVariant) -> Void
    var onDelete: (LLMVariant) -> Void

    /// The engine the card defaults to when the user hasn't picked one: the Auto-policy's choice for
    /// this device + preference (so the picker starts on the recommended engine).
    private var defaultEngine: EngineKind {
        AppSettings.preferredVariant(for: model, device: models.device,
                                     preference: enginePreference, context: context).engine
    }
    private var engine: EngineKind { engineSel ?? defaultEngine }
    private var quantsForEngine: [QuantSpec] { model.variants(for: engine).map(\.quant) }
    /// The selected quant, clamped to one the current engine actually ships (engine switches reflow it).
    private var quant: QuantSpec {
        let sel = quantSel ?? model.defaultVariant
        return quantsForEngine.contains(sel) ? sel : (quantsForEngine.first ?? model.defaultVariant)
    }
    private var variant: LLMVariant { model.variant(engine: engine, quant: quant) ?? model.defaultVariantValue }

    private var engineBinding: Binding<EngineKind> {
        Binding(get: { engine }, set: { engineSel = $0 })
    }

    private var presentation: ModelManager.FitPresentation {
        models.fitPresentation(model, variant, context: context)
    }

    /// The OS's model is usable only when the system says so — memory was never the question, and the fit
    /// verdict for it is always `.comfortable` (it costs us nothing). So when it ISN'T available the fit
    /// affordances are suppressed rather than rendered: a green "Runs great" beside "Apple Intelligence is
    /// turned off" contradicts itself, and a gray memory-risk label would blame the wrong thing entirely.
    /// The row states the real reason instead.
    private var systemModelBlocked: Bool {
        variant.isSystemProvided && !models.systemModelStatus.isAvailable
    }

    private var isActive: Bool { models.active?.variant.id == variant.id }
    private var isInstalled: Bool { models.isInstalled(variant) }
    private var download: VariantDownload? { models.downloadState(variant) }
    private var hasElevatedMemoryRisk: Bool {
        presentation == .experimental || presentation == .unsupported
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            header
            if !model.architecture.extraModalities.isEmpty { modalityRow }
            if !variant.isSystemProvided {
                DisclosureGroup("Options · \(variant.quant.displayName)") {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        engineAndQuant
                        Text("Publisher: \(model.publisher)")
                        Text("License: \(model.license.displayName)")
                    }
                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    .padding(.top, Theme.Space.sm)
                }
                .scaledFont(.callout).padding(.vertical, 4)
            }
            if hasElevatedMemoryRisk && !isActive {
                Text("May exceed this device’s memory budget. Loading could be interrupted.")
                    .scaledFont(.caption2).foregroundStyle(Theme.fitAmber).lineLimit(3)
            }
            actionArea
        }
        .studioCard()
        .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
            .strokeBorder(isActive ? Theme.accent : .clear, lineWidth: 1.5))
    }

    /// What the checkpoint natively accepts beyond text. Vision GGUF variants with an mmproj can now take
    /// image input for real (llama.cpp mtmd); everything else stays honestly text-only, so the note never
    /// over-promises.
    private var modalityRow: some View {
        Label(variant.supportsVisionInput ? "Text and images" : "Text input",
              systemImage: variant.supportsVisionInput ? "photo" : "text.alignleft")
            .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(model.displayName)
                .scaledFont(.headline).foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Space.sm) {
                if isRecommended { Chip(text: "Recommended", filled: true) }
                if !systemModelBlocked { LLMFitBadge(presentation: presentation) }
            }
        }
    }

    @ViewBuilder private var engineAndQuant: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            // Engine picker (only when the model ships more than one engine). Switching reflows the
            // precision chips + live-updates the fit badge above.
            if model.engines.count > 1 {
                matrixRow(label: "Engine") {
                    Segmented(selection: engineBinding, options: model.engines) { $0.label }
                        .frame(maxWidth: 240)
                }
            }
            // Precision as chips — each carries its own fit dot, so the whole matrix reads at a glance.
            matrixRow(label: "Precision") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.xs) {
                        ForEach(quantsForEngine, id: \.self) { q in precisionChip(q) }
                    }
                    .padding(.vertical, 1)
                }
            }
            HStack(spacing: Theme.Space.xs) {
                Text(variant.quant.displayName).scaledFont(.caption, weight: .medium).foregroundStyle(Theme.textSecondary)
                Text("·").foregroundStyle(Theme.textTertiary)
                // An OS-provided model has no download: "Zero KB" would be a technically-true absurdity,
                // so say what's actually true instead.
                Text(variant.isSystemProvided ? "Built into the system"
                                              : Format.bytes(variant.totalOnDiskBytes))
                    .scaledFont(.caption, monospacedDigit: true).foregroundStyle(Theme.textPrimary)
                Spacer()
            }
            .padding(.top, 1)
        }
    }

    private func matrixRow<Content: View>(label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.sm) {
            Text(label.uppercased())
                .scaledFont(.caption2, weight: .bold).tracking(0.5).foregroundStyle(Theme.textTertiary)
                .lineLimit(1).minimumScaleFactor(0.7)   // never hyphenate ("PRECI-SION") — shrink instead
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 74, alignment: .leading)
            content()
        }
    }

    private func precisionChip(_ q: QuantSpec) -> some View {
        let on = q == quant
        return Button { withAnimation(Motion.select) { quantSel = q } } label: {
            HStack(spacing: 5) {
                Circle().fill(fitColor(for: q))
                    .frame(width: 7, height: 7)
                    .overlay(Circle().strokeBorder(.white.opacity(on ? 0.5 : 0), lineWidth: 1))
                Text(q.displayName).scaledFont(.caption, weight: .medium).lineLimit(1)
            }
            .foregroundStyle(on ? Theme.onAccent : Theme.textSecondary)
            .padding(.horizontal, Theme.Space.sm).padding(.vertical, 6)
            .background(on ? Theme.accent : Theme.surface2, in: Capsule())
            .overlay(Capsule().strokeBorder(on ? Color.clear : Theme.hairline))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(q.displayName), \(fitWord(for: q))")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// The fit dot colour for a precision on this device (each chip rates its own variant). A system
    /// model the OS won't give us reads gray — it can't be used — but never green, which is what the
    /// memory-only verdict would otherwise say.
    private func fitColor(for q: QuantSpec) -> Color {
        guard let v = model.variant(engine: engine, quant: q) else { return Theme.fitGray }
        if systemModelBlocked { return Theme.fitGray }
        switch models.fitPresentation(model, v, context: context) {
        case .comfortable: return Theme.fitGreen
        case .tight, .experimental: return Theme.fitAmber
        case .unsupported: return Theme.fitGray
        }
    }

    private func fitWord(for q: QuantSpec) -> String {
        guard let v = model.variant(engine: engine, quant: q) else { return "unavailable" }
        // Gray here is not a memory verdict, so don't say "won't fit" — it fits fine; the OS just isn't
        // offering it.
        if systemModelBlocked { return "unavailable" }
        switch models.fitPresentation(model, v, context: context) {
        case .comfortable: return "runs great"
        case .tight: return "tight"
        case .experimental: return "experimental"
        case .unsupported: return "high memory"
        }
    }

    // MARK: Action area (tri-state)

    @ViewBuilder private var actionArea: some View {
        // The OS-provided model is a different shape entirely: it has no download, paused, error or
        // delete state — only "ready to use" or "here's exactly why it isn't".
        if variant.isSystemProvided {
            systemModelRow
        } else if let download, models.isDownloading(variant) {
            downloadingRow(download)
        } else if let download, download.isPaused {
            pausedRow(download)
        } else if let download, let error = download.error {
            errorRow(error)
        } else if isInstalled {
            installedRow
        } else {
            downloadRow
        }
    }

    /// The OS's own model: nothing to download, nothing to delete. When Apple Intelligence is off or the
    /// device isn't eligible, the card states the real reason from the system's own verdict and offers NO
    /// button — a Use that can only fail is worse than no Use at all (A4). No fake progress either: there
    /// is no download to show, and `.modelNotReady` resolves itself without us.
    @ViewBuilder private var systemModelRow: some View {
        if let reason = models.systemModelStatus.unavailableReason {
            Label(reason.message, systemImage: "exclamationmark.circle")
                .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(model.displayName) is unavailable. \(reason.message)")
        } else if isActive {
            Label("Active", systemImage: "checkmark.circle.fill")
                .scaledFont(.subheadline, weight: .semibold).foregroundStyle(Theme.accent)
        } else {
            HStack(spacing: Theme.Space.sm) {
                Button { onUse(model, variant) } label: {
                    if isActivating {
                        HStack(spacing: Theme.Space.xs) {
                            ProgressView().controlSize(.small).tint(Theme.onAccent)
                            Text("Loading…")
                        }
                    } else {
                        Label("Use", systemImage: "bolt.fill")
                    }
                }
                .buttonStyle(StudioButtonStyle(.primary))
                .disabled(activationBusy)
                .accessibilityLabel(isActivating ? "Loading \(model.displayName)" : "Use \(model.displayName)")
                Text("Ready — no download needed")
                    .scaledFont(.caption2).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
        }
    }

    private func downloadingRow(_ download: VariantDownload) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Theme.Space.sm) {
                ProgressView(value: download.fraction).tint(Theme.accent)
                if download.isPausing {
                    Text("Pausing…")
                        .scaledFont(.caption, weight: .semibold)
                        .foregroundStyle(Theme.textSecondary)
                } else {
                    Button { models.pauseDownload(variant) } label: {
                        Image(systemName: "pause.circle.fill").foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Pause download")
                }
            }
            Text(download.isPausing
                 ? "Finishing the current file write safely…"
                 : (download.meter.compactDetail ?? "Downloading… \(Int(download.fraction * 100))%"))
                .scaledFont(.caption2, monospacedDigit: true).foregroundStyle(Theme.textTertiary)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text("Keep ESPA open while downloading — it resumes automatically if interrupted.")
                .scaledFont(.caption2).foregroundStyle(Theme.textTertiary)
        }
        // Keep the pause control as its own accessibility element. Combining the entire row hid the
        // only way VoiceOver (and a physical-device test) could pause a multi-gigabyte download.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(download.isPausing
                            ? "Pausing \(model.displayName)"
                            : "Downloading \(model.displayName)")
        .accessibilityValue(download.meter.detail ?? "\(Int(download.fraction * 100)) percent")
    }

    private func pausedRow(_ download: VariantDownload) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Button(action: prepareDownload) {
                Label("Resume · \(Int(download.fraction * 100))%", systemImage: "arrow.down.circle")
            }
            .buttonStyle(StudioButtonStyle(.secondary))
            Spacer()
        }
    }

    private func errorRow(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message).scaledFont(.caption2).foregroundStyle(Theme.danger).lineLimit(2)
            Button(action: prepareDownload) {
                Label("Retry download", systemImage: "arrow.clockwise")
            }
            .buttonStyle(StudioButtonStyle(.secondary))
        }
    }

    /// This variant is the one currently loading (the user tapped Use).
    private var isActivating: Bool { models.activatingVariantID == variant.id }
    /// An activation is in flight somewhere — every Use button disables so a second tap can't re-enter it.
    private var activationBusy: Bool { models.activatingVariantID != nil }
    private var loadingLabel: String {
        if let p = models.loadProgress { return "Loading \(Int(p * 100))%" }
        return "Loading…"
    }

    @ViewBuilder private var installedRow: some View {
        HStack(spacing: Theme.Space.sm) {
            if isActive {
                Label("Active", systemImage: "checkmark.circle.fill")
                    .scaledFont(.subheadline, weight: .semibold).foregroundStyle(Theme.accent)
            } else {
                Button {
                    onUse(model, variant)
                } label: {
                    if isActivating {
                        HStack(spacing: Theme.Space.xs) {
                            ProgressView().controlSize(.small).tint(Theme.onAccent)
                            Text(loadingLabel)
                        }
                    } else {
                        Label("Use", systemImage: "bolt.fill")
                    }
                }
                .buttonStyle(StudioButtonStyle(.primary))
                // Disable every Use while a load is running (per-variant spinner shows which one).
                .disabled(activationBusy)
                .accessibilityLabel(isActivating ? "Loading \(model.displayName)" : "Use \(model.displayName)")
            }
            Spacer()
            Button(role: .destructive) { onDelete(variant) } label: {
                Image(systemName: "trash").foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain).disabled(isActivating).accessibilityLabel("Delete \(model.displayName)")
        }
    }

    private var downloadRow: some View {
        HStack {
            Button(action: prepareDownload) {
                Label("\(onPrepare == nil ? "Download" : "下载并开始使用") · \(Format.bytes(variant.totalOnDiskBytes))", systemImage: "arrow.down.circle")
            }
            .buttonStyle(StudioButtonStyle(.secondary))
            Spacer()
        }
    }

    private func prepareDownload() {
        if let onPrepare { onPrepare(model, variant) }
        else { models.download(variant) }
    }
}
#endif
