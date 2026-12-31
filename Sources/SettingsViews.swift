import AppKit
import SwiftUI

// MARK: - Pages

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General"
    case microphone = "Microphone"
    case model = "Model"
    case corrections = "Corrections"
    case history = "History"
    case meetings = "Meetings"
    case stats = "Stats"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .microphone: return "mic"
        case .model: return "cpu"
        case .corrections: return "text.badge.checkmark"
        case .history: return "clock"
        case .meetings: return "person.2"
        case .stats: return "chart.bar"
        }
    }

    var subtitle: String {
        switch self {
        case .general: return "How dictation starts and what you see while you speak."
        case .microphone: return "Choose an input and check that it hears you."
        case .model: return "Speech recognition runs entirely on this Mac."
        case .corrections: return "Fix words the model gets wrong, automatically."
        case .history: return "Everything you've dictated, kept on this Mac."
        case .meetings: return "Record calls and keep transcripts of you and the other side."
        case .stats: return "Your dictation stats, measured locally."
        }
    }
}

// MARK: - Root

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var selection: SettingsPage
    @State private var confirmClear = false
    @State private var historyError = false

    init(model: SettingsModel, initialPage: SettingsPage = .general) {
        self.model = model
        _selection = State(initialValue: initialPage)
    }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $selection)
                .frame(width: SettingsMetrics.sidebarWidth)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: SettingsMetrics.sectionGap) {
                    PageHeader(page: selection)
                    page
                }
                .frame(maxWidth: SettingsMetrics.contentMaxWidth, alignment: .leading)
                .padding(.horizontal, SettingsMetrics.pageGutter)
                .padding(.top, SettingsMetrics.pageTop)
                .padding(.bottom, SettingsMetrics.pageBottom)
                .frame(maxWidth: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 780, minHeight: 540)
        .onChange(of: selection) { page in model.setMicrophonePaneVisible(page == .microphone) }
        .alert("Clear transcript history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) {
                Task { historyError = !(await model.clearHistory()) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes all saved transcripts from this Mac.")
        }
        .alert("Couldn’t Clear History", isPresented: $historyError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The history could not be saved. Please try again.")
        }
    }

    @ViewBuilder
    private var page: some View {
        switch selection {
        case .general: GeneralPage(model: model)
        case .microphone: MicrophonePage(model: model)
        case .model: ModelPage(model: model)
        case .corrections: CorrectionsPage(model: model)
        case .history: HistoryPage(model: model, confirmClear: $confirmClear)
        case .meetings:
            if let meetings = model.meetings {
                MeetingsPage(controller: meetings)
            } else {
                SettingsEmptyState(
                    symbol: "hourglass",
                    title: "Meetings aren’t ready yet",
                    detail: "Meetings are unavailable until Speakeasy finishes starting."
                )
            }
        case .stats:
            StatsPage(
                shortcut: model.shortcut.displayName,
                summary: model.summary,
                insights: model.insights,
                typingWordsPerMinute: $model.typingWordsPerMinute,
                openCorrections: model.openCorrections
            )
        }
    }
}

private struct SettingsSidebar: View {
    @Binding var selection: SettingsPage

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(nsImage: SpeakeasyBrand.appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Speakeasy").font(.system(size: 13, weight: .semibold))
                    Text(Self.version).font(SettingsType.rowDetail).foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 44)
            .padding(.bottom, 12)
            .accessibilityElement(children: .combine)

            ForEach(Array(SettingsPage.allCases.enumerated()), id: \.element.id) { index, page in
                SidebarRow(page: page, shortcutNumber: index + 1, isSelected: page == selection) {
                    selection = page
                }
            }
            Spacer(minLength: 0)
            Label("Private · on-device", systemImage: "lock")
                .font(SettingsType.rowDetail)
                .foregroundColor(.secondary)
                .padding(8)
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(SidebarMaterial().ignoresSafeArea())
    }

    private static let version: String = {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return short.map { "Version \($0)" } ?? "Local dictation"
    }()
}

private struct SidebarRow: View {
    let page: SettingsPage
    /// 1–9 selects the page with ⌘ and that digit.
    let shortcutNumber: Int
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: page.symbol)
                    .font(.system(size: 13))
                    .foregroundColor(isSelected ? .primary : .secondary)
                    .frame(width: SettingsMetrics.rowIconWidth)
                Text(page.rawValue)
                    .font(SettingsType.sidebarItem.weight(isSelected ? .medium : .regular))
                    .foregroundColor(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: SettingsMetrics.controlRadius, style: .continuous)
                    .fill(isSelected ? SettingsColors.selectedFill : hovering ? SettingsColors.hoverFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(SidebarShortcut(number: shortcutNumber))
        .onHover { hovering = $0 }
        .accessibilityLabel(page.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Binds ⌘1–⌘9 to the first nine pages.
private struct SidebarShortcut: ViewModifier {
    let number: Int

    @ViewBuilder
    func body(content: Content) -> some View {
        if (1...9).contains(number), let digit = String(number).first {
            content
                .keyboardShortcut(KeyEquivalent(digit), modifiers: .command)
                .help("⌘\(number)")
        } else {
            content
        }
    }
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct PageHeader: View {
    let page: SettingsPage

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(page.rawValue)
                .font(SettingsType.pageTitle)
                .accessibilityAddTraits(.isHeader)
            Text(page.subtitle)
                .font(SettingsType.pageSubtitle)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, SettingsMetrics.rowInset)
    }
}

// MARK: - General

private struct GeneralPage: View {
    private static let emojiPickerNote: LocalizedStringKey = """
    If fn also opens the emoji picker, set “Press 🌐 key to” to “Do Nothing”. \
    [Open Keyboard Settings…](x-apple.systempreferences:com.apple.preference.keyboard)
    """

    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.labelGap) {
            dictationCard
            if !model.canChangeShortcut {
                SettingsNote(
                    text: "Finish the current dictation to change the shortcut.",
                    symbol: "exclamationmark.circle",
                    color: .orange
                )
            }
            if model.shortcut == .functionKey {
                Text(Self.emojiPickerNote)
                    .font(SettingsType.rowDetail)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, SettingsMetrics.rowInset)
            }
        }

        SettingsCard(title: "While you speak") {
            HStack(spacing: 12) {
                ForEach(OverlayStyle.allCases) { style in
                    OverlayChoice(style: style, isSelected: model.overlayStyle == style) {
                        model.chooseOverlayStyle(style)
                    }
                }
            }
            Divider()
            ToggleRow(
                title: "Show live transcript",
                detail: "Your latest words in one line beside the indicator.",
                isOn: Binding(get: { model.showsLiveTranscript }, set: { model.chooseLiveTranscript($0) })
            )
        }

        if let markup = model.markup {
            SettingsCard(title: "Draw while dictating") {
                SettingsRow(
                    "Mark up the screen",
                    detail: model.markupEnabled
                        ? "While dictating, hold ⇧ and move the pointer to draw."
                        : "Hold ⇧ while dictating to draw on screen. Needs Screen Recording."
                ) {
                    if model.markupEnabled {
                        Label("On", systemImage: "checkmark.circle.fill")
                            .font(SettingsType.rowDetail)
                            .foregroundColor(.green)
                    } else {
                        Button("Allow Screen Recording…", action: markup.enable)
                    }
                }
            }
        }
    }
    private var dictationCard: some View {
        SettingsCard(title: "Dictation") {
            SettingsRow(
                "Shortcut",
                detail: model.mode == .pushToTalk
                    ? "Hold to dictate, release to insert text."
                    : "Press to start dictating, press again to insert text."
            ) {
                HStack(spacing: 8) {
                    KeycapGroup(keys: [model.shortcut.displayName], compact: true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Current shortcut: \(model.shortcut.displayName)")
                    if model.shortcut != .defaultShortcut {
                        Button("Reset to fn") { model.resetShortcutNow() }
                    }
                    Button("Change…") { model.changeShortcutNow() }
                        .accessibilityLabel("Change shortcut")
                }
                .fixedSize()
                .disabled(!model.canChangeShortcut)
            }
            Divider()
            SettingsRow(
                "Mode",
                detail: model.mode == .pushToTalk
                    ? "Hold the shortcut while you speak."
                    : "Press once to start, press again to stop."
            ) {
                Picker("Mode", selection: Binding(get: { model.mode }, set: { model.chooseMode($0) })) {
                    Text("Hands-Free").tag(DictationInvocationMode.toggle)
                    Text("Push to Talk").tag(DictationInvocationMode.pushToTalk)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            if model.mode == .pushToTalk && model.shortcut == .functionKey {
                Divider()
                ToggleRow(
                    title: "Double-tap fn to lock",
                    detail: "Tap fn twice quickly to keep dictating without holding it. Press fn again to finish.",
                    isOn: $model.doubleTapLockEnabled
                )
            }
        }
    }
}

private struct OverlayChoice: View {
    let style: OverlayStyle
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                preview
                    .frame(height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(style.title).font(.system(size: 13, weight: .semibold))
                        Text(style.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    SelectionMark(isSelected: isSelected)
                }
            }
            .padding(10)
            .selectableTileBackground(isSelected: isSelected)
        }
        .buttonStyle(.plain)
    }

    private var preview: some View {
        ZStack(alignment: style == .top ? .top : .bottom) {
            Color.primary.opacity(0.07)
            DesktopSketch()
            switch style {
            case .top:
                MiniWave(gap: 16)
                    .padding(.horizontal, 7)
                    .frame(height: 11)
                    .background(
                        UnevenRoundedRectangle(bottomLeadingRadius: 4, bottomTrailingRadius: 4, style: .continuous)
                            .fill(Color.black)
                    )
            case .bottom:
                MiniWave()
                    .padding(.horizontal, 7)
                    .frame(height: 13)
                    .background(Capsule().fill(Color.black))
                    .padding(.bottom, 8)
            }
        }
    }
}

/// A menu bar and a window with a few lines of text, in neutral tones.
private struct DesktopSketch: View {
    private static let lineWidths: [CGFloat] = [64, 82, 46]

    var body: some View {
        VStack(spacing: 12) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 9)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Self.lineWidths, id: \.self) { width in
                    Capsule().fill(Color.primary.opacity(0.14)).frame(width: width, height: 3)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .frame(width: 130, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 6, topTrailingRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
        }
        .accessibilityHidden(true)
    }
}

/// The indicator in miniature: a recording dot and five level bars.
private struct MiniWave: View {
    private static let heights: [CGFloat] = [4, 6, 7, 5, 3]
    /// Extra room between the dot and bars, for the notch.
    var gap: CGFloat = 0

    var body: some View {
        HStack(spacing: 4 + gap) {
            Circle().fill(Color.red).frame(width: 4, height: 4)
            HStack(spacing: 1.5) {
                ForEach(Array(Self.heights.enumerated()), id: \.offset) { item in
                    Capsule().fill(Color.white).frame(width: 1.5, height: item.element)
                }
            }
        }
    }
}

// MARK: - Shortcut keys

extension DictationShortcut {
    /// One label per physical key, for keycap-style displays.
    var keycapLabels: [String] {
        switch self {
        case .functionKey:
            return ["fn"]
        case .keyCombination(_, let modifiers, let keyLabel):
            return modifiers.displaySymbols.map(String.init) + [keyLabel.uppercased()]
        }
    }
}

/// A shortcut's keys side by side.
struct KeycapGroup: View {
    let keys: [String]
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 4 : 6) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Keycap(label: key, compact: compact)
            }
        }
    }
}

struct Keycap: View {
    let label: String
    /// Row-sized keys for settings rows; the large size is for onboarding.
    var compact = false

    private var radius: CGFloat { compact ? 5 : 12 }

    var body: some View {
        Text(label)
            .font(compact
                  ? .system(size: 12, weight: .medium, design: .rounded)
                  : .system(size: 26, weight: .semibold, design: .rounded))
            .frame(minWidth: compact ? 24 : 64, minHeight: compact ? 22 : 64)
            .padding(.horizontal, compact ? 5 : 8)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.25), radius: 0, x: 0, y: compact ? 1 : 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12))
            )
    }
}

// MARK: - Microphone

private struct MicrophonePage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        SettingsCard {
            SettingsRow("Input device", detail: "Switch when dictation is idle.") {
                Picker("Input device", selection: Binding(
                    get: { model.selectedDeviceUID ?? "" },
                    set: { model.chooseDevice($0) }
                )) {
                    Text("System Default").tag("")
                    ForEach(model.devices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                .disabled(!model.canChangeDevice)
            }
            Divider()
            ToggleRow(
                title: "Keep AirPods out of call mode",
                detail: "When the system input is a Bluetooth headset, record from the Mac's built-in microphone so your headphones keep full audio quality. Only applies to System Default.",
                isOn: $model.avoidsBluetoothMicrophone
            )
            Divider()
            ToggleRow(
                title: "Keep audio of dropped dictations",
                detail: "Save the last 50 takes that produced no text, so soft or whispered speech can be replayed and tuned. Stored only on this Mac.",
                isOn: $model.keepsRejectedAudio
            )
            SettingsRow("Dropped dictations", detail: "WAV files with a JSON note on why each was dropped.") {
                Button("Show in Finder") { model.revealRejectedAudio() }
            }
        }

        SettingsCard(title: "Input level") {
            SettingsMicrophoneLevelView(meter: model.microphoneMeter, shortcut: model.shortcut.displayName)
        }
    }
}

struct SettingsMicrophoneLevelView: View {
    @ObservedObject var meter: SettingsMicrophoneMeter
    let shortcut: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                StatusPill(text: meter.isLive ? "Listening" : "Idle", tint: meter.isLive ? .green : .gray)
                Spacer()
                Text("\(Int(meter.level * 100))%")
                    .font(SettingsType.meta)
                    .foregroundStyle(.secondary)
            }
            SegmentedLevelMeter(level: meter.level, isLive: meter.isLive)
                .frame(height: 36)
                .accessibilityElement()
                .accessibilityLabel("Microphone input level")
                .accessibilityValue("\(Int(meter.level * 100)) percent")
            Text(meter.isLive
                 ? "Speak normally — the bars should reach the yellow on louder words."
                 : "Waiting for audio. Press \(shortcut) and speak to test your microphone.")
                .font(SettingsType.rowDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SegmentedLevelMeter: View {
    let level: Float
    let isLive: Bool
    private static let count = 40

    var body: some View {
        GeometryReader { proxy in
            let gap: CGFloat = 3
            let width = (proxy.size.width - gap * CGFloat(Self.count - 1)) / CGFloat(Self.count)
            let lit = Int((CGFloat(level) * CGFloat(Self.count)).rounded(.up))
            HStack(alignment: .center, spacing: gap) {
                ForEach(0..<Self.count, id: \.self) { index in
                    let fraction = CGFloat(index) / CGFloat(Self.count - 1)
                    Capsule()
                        .fill(isLive && index < lit ? Self.color(fraction) : SettingsColors.subtleFill)
                        .frame(width: width, height: proxy.size.height * (0.4 + 0.6 * sin(fraction * .pi)))
                }
            }
            .frame(maxHeight: .infinity)
            .animation(.linear(duration: 0.08), value: lit)
        }
    }

    static func color(_ fraction: CGFloat) -> Color {
        switch fraction {
        case ..<0.6: return .green
        case ..<0.82: return .yellow
        default: return .orange
        }
    }
}

// MARK: - Model

private struct ModelPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if let error = model.modelError {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                    .accessibilityHidden(true)
                Text(error)
                    .font(SettingsType.rowTitle)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Retry") { model.retryModel() }
            }
            .padding(.horizontal, SettingsMetrics.rowInset)
            .padding(.vertical, SettingsMetrics.cardPaddingY)
            .background(
                RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                    .fill(Color.red.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                    .strokeBorder(Color.red.opacity(0.25))
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Model error")
        }

        VStack(alignment: .leading, spacing: SettingsMetrics.labelGap) {
            VStack(spacing: 0) {
                ModelTableHeader()
                ForEach(ASRModelKind.allCases, id: \.preferenceValue) { kind in
                    Divider()
                    ModelRow(
                        kind: kind,
                        isActive: kind == model.modelKind,
                        isRequested: model.requestedModel == kind,
                        isBusy: model.requestedModel != nil,
                        usage: model.insights.usage(of: kind)
                    ) { model.chooseModel(kind) }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
            .settingsCardBackground()
            SettingsNote(
                text: "Switching downloads the model if needed, then warms it up. Your current model keeps working until the new one is ready."
            )
        }
    }
}

/// Column widths shared by the model table's header and rows.
private enum ModelColumns {
    static let mark: CGFloat = 18
    static let rating: CGFloat = 60
    static let size: CGFloat = 54
    static let action: CGFloat = 88
    static let spacing: CGFloat = 12
}

private struct ModelTableHeader: View {
    var body: some View {
        HStack(spacing: ModelColumns.spacing) {
            Color.clear.frame(width: ModelColumns.mark, height: 1)
            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
            Text("Speed").frame(width: ModelColumns.rating, alignment: .leading)
            Text("Accuracy").frame(width: ModelColumns.rating, alignment: .leading)
            Text("Size").frame(width: ModelColumns.size, alignment: .trailing)
            Color.clear.frame(width: ModelColumns.action, height: 1)
        }
        .font(SettingsType.rowDetail)
        .foregroundColor(.secondary)
        .padding(.horizontal, SettingsMetrics.rowInset)
        .padding(.vertical, 7)
        .accessibilityHidden(true)
    }
}

private struct ModelRow: View {
    let kind: ASRModelKind
    let isActive: Bool
    let isRequested: Bool
    let isBusy: Bool
    let usage: Int
    let select: () -> Void

    private var facts: String {
        var parts = [
            kind.displayName,
            kind.artifact.license,
            kind.settingsParameters,
        ]
        if usage > 0 { parts.append("\(usage.formatted()) dictations") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: ModelColumns.spacing) {
            Button(action: select) { SelectionMark(isSelected: isActive) }
                .buttonStyle(.plain)
                .disabled(isBusy && !isActive)
                .allowsHitTesting(!isActive)
                .frame(width: ModelColumns.mark)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.settingsTitle).font(SettingsType.rowTitleEmphasis)
                Text(kind.settingsTagline)
                    .font(SettingsType.rowDetail)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isActive {
                    Text(facts)
                        .font(SettingsType.meta)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            RatingDots(title: "Speed", value: kind.settingsSpeed, tint: ratingTint)
                .frame(width: ModelColumns.rating, alignment: .leading)
            RatingDots(title: "Accuracy", value: kind.settingsAccuracy, tint: ratingTint)
                .frame(width: ModelColumns.rating, alignment: .leading)
            Text(SettingsFormat.bytes(kind.artifact.expectedByteCount))
                .font(SettingsType.meta)
                .foregroundColor(.secondary)
                .frame(width: ModelColumns.size, alignment: .trailing)
            Group {
                if isActive {
                    Label("Active", systemImage: "checkmark")
                        .font(SettingsType.rowTitleEmphasis)
                        .foregroundColor(.accentColor)
                } else if isRequested {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Preparing…").font(SettingsType.rowDetail).foregroundColor(.secondary)
                    }
                } else {
                    Button("Use", action: select)
                        .disabled(isBusy)
                        .accessibilityLabel("Use \(kind.settingsTitle)")
                }
            }
            .frame(width: ModelColumns.action, alignment: .trailing)
        }
        .padding(.horizontal, SettingsMetrics.rowInset)
        .padding(.vertical, SettingsMetrics.cardPaddingY)
        .background(isActive ? Color.accentColor.opacity(0.08) : Color.clear)
        .accessibilityElement(children: .contain)
    }

    /// Colour marks the active model only.
    private var ratingTint: Color { isActive ? .accentColor : .secondary.opacity(0.7) }
}

extension ASRModelKind {
    var settingsTitle: String {
        switch self {
        case .parakeet110M: return "Parakeet Fast"
        case .parakeetUnified: return "Parakeet Accurate"
        case .cohereNano: return "Cohere Transcribe 2"
        case .tinyASR: return "TinyASR"
        }
    }

    var settingsTagline: String {
        switch self {
        case .parakeet110M: return "Small and quick. Great for everyday dictation and short messages."
        case .parakeetUnified: return "Larger and more precise with names, jargon, and long passages."
        case .cohereNano: return "Close to Parakeet Accurate, faster, and half the download."
        case .tinyASR: return "The smallest download. Better with technical words than Parakeet Fast."
        }
    }

    var settingsParameters: String {
        switch self {
        case .parakeet110M: return "110M params"
        case .parakeetUnified: return "600M params"
        case .cohereNano: return "450M params"
        case .tinyASR: return "66M params"
        }
    }

    var settingsSymbol: String {
        switch self {
        case .parakeet110M: return "bolt.fill"
        case .parakeetUnified: return "sparkles"
        case .cohereNano: return "waveform"
        case .tinyASR: return "leaf.fill"
        }
    }

    var settingsTint: Color {
        switch self {
        case .parakeet110M: return .teal
        case .parakeetUnified: return .purple
        case .cohereNano: return .orange
        case .tinyASR: return .green
        }
    }

    var settingsSpeed: Int {
        switch self {
        case .parakeet110M: return 5
        case .parakeetUnified: return 3
        case .cohereNano: return 4
        case .tinyASR: return 4
        }
    }

    var settingsAccuracy: Int {
        switch self {
        case .parakeet110M: return 3
        case .parakeetUnified: return 5
        case .cohereNano: return 5
        case .tinyASR: return 4
        }
    }
}

/// A score out of five; its column header names it.
private struct RatingDots: View {
    let title: String
    let value: Int
    let tint: Color

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                Capsule()
                    .fill(index < value ? tint : SettingsColors.subtleFill)
                    .frame(width: 10, height: 4)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("\(title) \(value) of 5")
    }
}

// MARK: - Corrections

/// Offers a correction rule for fixes the user has made by hand twice.
private struct CorrectionSuggestionsCard: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if !model.correctionSuggestions.isEmpty {
            VStack(alignment: .leading, spacing: SettingsMetrics.labelGap) {
                SettingsCard(title: "Suggested corrections") {
                    ForEach(Array(model.correctionSuggestions.enumerated()), id: \.element) { index, suggestion in
                        if index > 0 { Divider() }
                        SettingsRow("“\(suggestion.heard)” → “\(suggestion.written)”") {
                            HStack(spacing: 8) {
                                Button("Dismiss") { model.dismissSuggestion(suggestion) }
                                Button("Always Replace") { model.acceptSuggestion(suggestion) }
                            }
                        }
                    }
                }
                SettingsNote(text: "You fixed these by hand at least twice.")
            }
        }
    }
}

private struct FixTranscriptSheet: View {
    let original: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(original: String, save: @escaping (String) -> Void) {
        self.original = original
        self.save = save
        _text = State(initialValue: original)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fix transcript").font(.headline)
            TextEditor(text: $text)
                .font(.body)
                .frame(minWidth: 420, minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    save(text)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text == original)
            }
        }
        .padding(20)
    }
}

private struct CorrectionsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        CorrectionSuggestionsCard(model: model)

        SettingsCard {
            SettingsRow(
                "Personal corrections",
                detail: "Replace exact words or phrases after transcription — names, product terms, acronyms. Rules stay on this Mac."
            ) {
                Button("Edit Corrections…", action: model.openCorrections)
            }
            Divider()
            ToggleRow(
                title: "Fuzzy-match my correction terms",
                detail: "Experimental. Catches similar-sounding words; may occasionally substitute the wrong one. Applies after the next edit or restart.",
                isOn: $model.fuzzyCorrectionsEnabled
            )
        }

        CorrectionsImpact(records: model.records)
    }
}

private struct CorrectionsImpact: View {
    let records: [TranscriptRecord]

    private var changed: Int { records.filter { !($0.stageChanges ?? []).isEmpty }.count }

    private var stages: [(name: String, count: Int)] {
        let counts = Dictionary(records.flatMap { $0.stageChanges ?? [] }.map { ($0.stage, $0.count) }, uniquingKeysWith: +)
        return counts.map { ($0.key, $0.value) }.sorted { $0.count > $1.count }
    }

    var body: some View {
        SettingsCard(title: "Recent impact") {
            if records.isEmpty {
                Text("Dictate a few times to see how often corrections kick in.")
                    .font(SettingsType.rowDetail)
                    .foregroundColor(.secondary)
            } else {
                HStack(spacing: 14) {
                    RingGauge(fraction: Double(changed) / Double(max(records.count, 1)), tint: .accentColor)
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(changed) of \(records.count)")
                            .font(.system(size: 17, weight: .semibold, design: .rounded).monospacedDigit())
                        Text("recent dictations were cleaned up")
                            .font(SettingsType.rowDetail)
                            .foregroundColor(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                let ranked = stages
                let top = ranked.first?.count ?? 1
                ForEach(ranked, id: \.name) { stage in
                    BarRow(
                        title: stage.name.capitalized,
                        value: "\(stage.count)",
                        fraction: Double(stage.count) / Double(max(top, 1)),
                        tint: .accentColor
                    )
                }
            }
        }
    }
}

// MARK: - History

private struct HistoryPage: View {
    @ObservedObject var model: SettingsModel
    @Binding var confirmClear: Bool
    @State private var query = ""
    @State private var editing: TranscriptRecord?

    private var filtered: [TranscriptRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return model.records }
        return model.records.filter { $0.finalText.localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        if model.records.isEmpty {
            SettingsEmptyState(
                symbol: "text.bubble",
                title: "No transcripts yet",
                detail: "Dictate with \(model.shortcut.displayName) and your transcripts will appear here."
            )
        } else {
            HStack(spacing: 8) {
                SearchField(prompt: "Search \(model.records.count) transcripts", query: $query)
                Button(role: .destructive) { confirmClear = true } label: {
                    Label("Clear All…", systemImage: "trash")
                }
            }
            .sheet(item: $editing) { record in
                FixTranscriptSheet(original: record.finalText) { fixed in
                    model.fixTranscript(record, text: fixed)
                }
            }
            if let feedback = model.historyFeedback {
                SettingsNote(text: feedback, symbol: "info.circle")
            }
            CorrectionSuggestionsCard(model: model)
            let records = filtered
            if records.isEmpty {
                SettingsEmptyState(
                    symbol: "magnifyingglass",
                    title: "No matches",
                    detail: "No transcripts match “\(query)”."
                )
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(records) { record in
                        if record.id != records.first?.id { Divider() }
                        HistoryRow(
                            record: record,
                            actionTitle: model.hasPasteTarget ? "Paste" : "Copy",
                            action: { model.pasteHistory(record.finalText) },
                            fix: { editing = record }
                        )
                    }
                }
                .padding(.horizontal, SettingsMetrics.rowInset)
                .padding(.vertical, 2)
                .settingsCardBackground()
            }
        }
    }
}

/// A search well; Escape clears it.
private struct SearchField: View {
    let prompt: String
    @Binding var query: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $query)
                .textFieldStyle(.plain)
                .onExitCommand { query = "" }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .accessibilityLabel("Clear search")
            }
        }
        .font(SettingsType.rowTitle)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: SettingsMetrics.controlRadius, style: .continuous)
                .fill(SettingsColors.subtleFill)
        )
    }
}

private struct HistoryRow: View {
    let record: TranscriptRecord
    let actionTitle: String
    let action: () -> Void
    let fix: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(record.finalText)
                    .font(SettingsType.rowTitle)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(SettingsFormat.historyDate.string(from: record.createdAt)) · \(Self.wordCount(record.finalText)) words")
                    .font(SettingsType.meta)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Button("Fix…", action: fix)
                    .help("Correct this transcript. Fix the same words twice and Speakeasy offers a correction rule.")
                Button(actionTitle, action: action)
            }
            .controlSize(.small)
            .opacity(hovering ? 1 : 0.6)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }
}

// MARK: - Stats

private struct StatsPage: View {
    let shortcut: String
    let summary: ProductivitySummary
    let insights: SettingsInsights
    @Binding var typingWordsPerMinute: Double
    let openCorrections: () -> Void

    var body: some View {
        if summary.lifetimeDictations == 0 {
            SettingsCard {
                SettingsEmptyState(
                    symbol: "chart.bar",
                    title: "No dictations yet",
                    detail: "Press \(shortcut) and speak. Time saved, your last 14 days, the words Speakeasy fixed and the apps you dictate into show up here."
                )
            }
            SettingsCard(title: "Estimate") {
                SettingsRow("Your typing speed", detail: "Used to work out time saved. Most people type 40.") {
                    TypingSpeedStepper(wordsPerMinute: $typingWordsPerMinute, font: SettingsType.rowTitle.monospacedDigit())
                }
            }
        } else {
            SavedCard(summary: summary, insights: insights, typingWordsPerMinute: $typingWordsPerMinute)
            ActivityCard(days: insights.days)
            FixedWordsCard(words: insights.fixedWords, openCorrections: openCorrections)
            AppsCard(apps: insights.apps, total: insights.appTotal)
        }
    }
}

private struct TypingSpeedStepper: View {
    @Binding var wordsPerMinute: Double
    let font: Font

    var body: some View {
        Stepper(value: $wordsPerMinute, in: TypingSpeedPreference.range, step: 5) {
            Text("\(Int(wordsPerMinute)) wpm").font(font)
        }
        .fixedSize()
    }
}

/// Hours saved, recomputed live from the typing speed the user sets.
private struct SavedCard: View {
    let summary: ProductivitySummary
    let insights: SettingsInsights
    @Binding var typingWordsPerMinute: Double

    var body: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 2) {
                Text(SettingsFormat.savedHeadline(summary.timeSavedMs(typingWordsPerMinute: typingWordsPerMinute)))
                    .font(.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
                Text("\(summary.lifetimeWords.formatted()) words in \(summary.lifetimeDictations.formatted()) dictations, all time")
                    .font(SettingsType.rowDetail)
                    .foregroundColor(.secondary)
            }
            .accessibilityElement(children: .combine)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                Fact(
                    title: "You speak",
                    value: summary.speakingWordsPerMinute.map { "\(Int($0.rounded())) wpm" } ?? "—",
                    detail: "measured"
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("You type").font(SettingsType.rowDetail).foregroundColor(.secondary)
                    TypingSpeedStepper(
                        wordsPerMinute: $typingWordsPerMinute,
                        font: .system(size: 17, weight: .semibold, design: .rounded).monospacedDigit()
                    )
                    Text("most people type 40").font(SettingsType.rowDetail).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Fact(title: "Per dictation", value: "\(insights.averageWordsPerDictation) words", detail: "on average")
            }
        }
    }
}

private struct Fact: View {
    let title: String
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(SettingsType.rowDetail).foregroundColor(.secondary)
            Text(value).font(.system(size: 17, weight: .semibold, design: .rounded).monospacedDigit())
            Text(detail).font(SettingsType.rowDetail).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ActivityCard: View {
    let days: [SettingsInsights.Day]

    var body: some View {
        SettingsCard(title: "Last \(SettingsInsights.chartDayCount) days") {
            DayBars(days: days).frame(height: 130)
        }
    }
}

/// Dictations per day, count above each bar; hover shows words.
private struct DayBars: View {
    let days: [SettingsInsights.Day]

    var body: some View {
        let peak = max(days.map(\.dictations).max() ?? 0, 1)
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(days) { day in
                let summary = "\(SettingsFormat.dayTooltip.string(from: day.date)): \(day.dictations) dictations, \(day.words.formatted()) words"
                VStack(spacing: 4) {
                    Spacer(minLength: 0)
                    if day.dictations > 0 {
                        Text("\(day.dictations)")
                            .font(.system(size: 10, weight: day.isToday ? .semibold : .regular).monospacedDigit())
                            .foregroundColor(day.isToday ? .primary : .secondary)
                    }
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Self.fill(for: day))
                        .frame(height: max(3, 84 * CGFloat(day.dictations) / CGFloat(peak)))
                    Text(SettingsFormat.weekdayInitial.string(from: day.date))
                        .font(.system(size: 10, weight: day.isToday ? .semibold : .regular))
                        .foregroundColor(day.isToday ? .primary : .secondary)
                }
                .frame(maxWidth: .infinity)
                .help(summary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(summary)
            }
        }
    }

    /// One accent: today at full strength, other days softer, empty days a well.
    private static func fill(for day: SettingsInsights.Day) -> Color {
        guard day.dictations > 0 else { return SettingsColors.subtleFill }
        return day.isToday ? Color.accentColor : Color.accentColor.opacity(0.55)
    }
}

private struct FixedWordsCard: View {
    let words: [SettingsInsights.Tally]
    let openCorrections: () -> Void

    var body: some View {
        SettingsCard(title: "Words Speakeasy fixed for you") {
            if words.isEmpty {
                Text("Fills in as your dictionary corrects new dictations.")
                    .font(SettingsType.rowDetail)
                    .foregroundColor(.secondary)
            } else {
                let peak = Double(max(words.first?.count ?? 1, 1))
                ForEach(words) { word in
                    BarRow(
                        title: word.id,
                        value: "\(word.count.formatted())×",
                        fraction: Double(word.count) / peak,
                        tint: .accentColor
                    )
                }
            }
            Button("Edit dictionary", action: openCorrections)
                .buttonStyle(.link)
                .font(SettingsType.rowDetail)
        }
    }
}

private struct AppsCard: View {
    let apps: [SettingsInsights.Tally]
    let total: Int

    var body: some View {
        SettingsCard(title: "Where you dictate") {
            if apps.isEmpty || total == 0 {
                Text("Fills in as you dictate into apps.")
                    .font(SettingsType.rowDetail)
                    .foregroundColor(.secondary)
            } else {
                ForEach(apps) { app in
                    let share = Double(app.count) / Double(total)
                    BarRow(
                        title: app.id,
                        value: "\(Int((share * 100).rounded()))%",
                        fraction: share,
                        tint: .accentColor
                    )
                }
            }
        }
    }
}

// MARK: - Building blocks

/// A settings section: an optional sentence-case label on the row text edge,
/// above a raised card. Rows inside are separated with `Divider()`, which the
/// card's padding insets to the row text edge.
struct SettingsCard<Content: View>: View {
    let title: String?
    @ViewBuilder let content: Content

    init(title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.labelGap) {
            if let title {
                Text(title)
                    .font(SettingsType.sectionLabel)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, SettingsMetrics.rowInset)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: SettingsMetrics.cardSpacing) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, SettingsMetrics.rowInset)
                .padding(.vertical, SettingsMetrics.cardPaddingY)
                .settingsCardBackground()
        }
    }
}

struct IconTile: View {
    let symbol: String
    let tint: Color
    let size: CGFloat

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(LinearGradient(colors: [tint.opacity(0.85), tint], startPoint: .top, endPoint: .bottom))
            )
            .accessibilityHidden(true)
    }
}

struct SelectionMark: View {
    let isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 16))
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
    }
}

extension View {
    func selectableTileBackground(isSelected: Bool) -> some View {
        background(
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.10) : SettingsColors.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor : SettingsColors.cardStroke, lineWidth: isSelected ? 1.5 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
    }
}

/// A switch row: title and detail on the left, a small switch on the right.
struct ToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(title, detail: detail) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityHint(detail)
        }
    }
}

/// A status tag: a dot and a word, never clickable.
struct StatusPill: View {
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.12)))
        .accessibilityElement(children: .combine)
    }
}

private struct BarRow: View {
    let title: String
    let value: String
    let fraction: Double
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(value).foregroundColor(.secondary).monospacedDigit()
            }
            .font(SettingsType.rowDetail)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(SettingsColors.subtleFill)
                    Capsule()
                        .fill(tint)
                        .frame(width: max(6, proxy.size.width * CGFloat(min(max(fraction, 0), 1))))
                }
            }
            .frame(height: 6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value)")
    }
}

private struct RingGauge: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        ZStack {
            Circle().stroke(SettingsColors.subtleFill, lineWidth: 5)
            Circle()
                .trim(from: 0, to: CGFloat(min(max(fraction, 0), 1)))
                .stroke(tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int((fraction * 100).rounded()))%")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
        }
    }
}

// MARK: - Formatting

enum SettingsFormat {
    static let historyDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    static let weekdayInitial: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEEE")
        return formatter
    }()

    static let dayTooltip: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEE MMM d")
        return formatter
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func bytes(_ count: Int64) -> String { byteFormatter.string(fromByteCount: count) }

    /// "6.6 hours saved", or minutes under an hour.
    static func savedHeadline(_ milliseconds: Double) -> String {
        let minutes = max(milliseconds, 0) / 60_000
        if minutes < 60 { return "\(Int(minutes.rounded())) min saved" }
        let hours = minutes / 60
        return String(format: "%.1f hours saved", hours)
    }
}
