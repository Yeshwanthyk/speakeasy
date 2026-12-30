import AppKit
import Foundation

private enum MenuBarActivity {
    case ready
    case listening
    case transcribing

    var title: String {
        switch self {
        case .ready:
            return "Ready to dictate"
        case .listening:
            return "Listening"
        case .transcribing:
            return "Transcribing…"
        }
    }

    var color: NSColor {
        switch self {
        case .ready:
            return .systemGreen
        case .listening:
            return .systemRed
        case .transcribing:
            return .controlAccentColor
        }
    }
}

/// One native-looking row: a status dot in the leading gutter, the status
/// in line with the item titles, and the shortcut where key equivalents sit.
/// While recording, a level bar takes the shortcut's place.
private final class MenuHeaderView: NSView {
    private static let height: CGFloat = 30
    /// Where icon-less menu item titles start, measured on macOS 26.
    private static let titleInset: CGFloat = 18
    private static let trailingInset: CGFloat = 14
    private static let levelBarWidth: CGFloat = 64

    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let shortcutLabel: NSTextField
    private let levelBar = MenuLevelBar()

    init(width: CGFloat, activity: MenuBarActivity, shortcut: DictationShortcut) {
        shortcutLabel = NSTextField(labelWithString: shortcut.displayName)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        // NSMenu widens custom views to the widest row; keep the right edge pinned.
        autoresizingMask = [.width]

        let font = NSFont.menuFont(ofSize: 0)
        let lineHeight = ceil(font.ascender - font.descender + font.leading) + 2
        let textY = (Self.height - lineHeight) / 2

        statusDot.frame = NSRect(x: 7, y: (Self.height - 6) / 2, width: 6, height: 6)
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3
        addSubview(statusDot)

        statusLabel.font = .systemFont(ofSize: font.pointSize, weight: .medium)
        statusLabel.textColor = .labelColor
        // Label cells inset their text by 2 pt.
        statusLabel.frame = NSRect(x: Self.titleInset - 2, y: textY, width: width / 2, height: lineHeight)
        addSubview(statusLabel)

        shortcutLabel.font = font
        shortcutLabel.textColor = .tertiaryLabelColor
        shortcutLabel.alignment = .right
        shortcutLabel.toolTip = "\(shortcut.accessibilityName) starts and stops dictation"
        let shortcutWidth = min(ceil(shortcutLabel.intrinsicContentSize.width), 140)
        shortcutLabel.frame = NSRect(
            x: width - Self.trailingInset - shortcutWidth + 2,
            y: textY,
            width: shortcutWidth,
            height: lineHeight
        )
        shortcutLabel.autoresizingMask = [.minXMargin]
        addSubview(shortcutLabel)

        levelBar.frame = NSRect(
            x: width - Self.trailingInset - Self.levelBarWidth,
            y: (Self.height - 4) / 2,
            width: Self.levelBarWidth,
            height: 4
        )
        levelBar.autoresizingMask = [.minXMargin]
        levelBar.setAccessibilityLabel("Microphone input level")
        addSubview(levelBar)

        update(activity: activity, level: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func update(activity: MenuBarActivity, level: Float) {
        statusDot.layer?.backgroundColor = activity.color.cgColor
        if statusLabel.stringValue != activity.title {
            statusLabel.stringValue = activity.title
            setAccessibilityLabel("Speakeasy, \(activity.title)")
        }
        let recording = activity == .listening
        shortcutLabel.isHidden = recording
        levelBar.isHidden = !recording
        levelBar.level = recording ? level : 0
    }
}

/// A thin capsule meter shown in the header while recording.
private final class MenuLevelBar: NSView {
    var level: Float = 0 {
        didSet { if oldValue != level { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        let width = max(bounds.height, bounds.width * CGFloat(min(max(level, 0), 1)))
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height), xRadius: radius, yRadius: radius).fill()
    }
}

/// Owns the status-bar item and its menu. Rebuilds the menu lazily via
/// `NSMenuDelegate.menuNeedsUpdate`, so no work runs on the transcription path.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    /// Leaves room for the ⇧⌘V key equivalent on the newest row.
    private static let titleMaxWidth: CGFloat = 228
    private static let recentTranscriptLimit = 5
    private static let menuWidth: CGFloat = 300

    private let store: TranscriptStore
    private let diagnosticsStore: DiagnosticsStore?
    private let pasteTranscript: (String) -> Void
    private let copyLastTranscript: () -> Void
    private let pasteLastTranscript: () -> Void
    private let loadCorrections: CorrectionEditorModel.Loader
    private let saveCorrections: CorrectionEditorModel.Saver
    private let currentASRModelKind: () -> ASRModelKind
    private let selectASRModel: (ASRModelKind) -> Void
    private let currentInvocationMode: () -> DictationInvocationMode
    private let selectInvocationMode: (DictationInvocationMode) -> Void
    private let currentDictationShortcut: () -> DictationShortcut
    private let setDictationShortcut: (DictationShortcut) -> DictationShortcutUpdateResult
    private let setShortcutCaptureActive: (Bool) -> Void
    private let canChangeDictationShortcut: () -> Bool
    private let toggleDictation: () -> Void
    private let isModelInstalled: (ASRModelKind) -> Bool
    private let cancelDictation: () -> Void
    private let canCancelDictation: () -> Bool
    private let isRecording: () -> Bool
    private let retryLastFailedCapture: () -> Void
    private let discardFailedCapture: () -> Void
    private let canRetryFailedCapture: () -> Bool
    private let canDiscardFailedCapture: () -> Bool
    private let availableInputDevices: () -> [MicrophoneDevice]
    private let selectedInputDeviceUID: () -> String?
    private let selectInputDevice: (String) -> Void
    private let canSelectInputDevice: () -> Bool
    private let microphoneLevelSnapshot: () -> MicrophoneLevelSnapshot
    private var levelTimer: Timer?
    private weak var headerView: MenuHeaderView?
    private var levelSampler = LiveLevelSampler()
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var transientFeedback: UserFeedbackEvent?
    private var feedbackGeneration = 0
    private var correctionEditorController: CorrectionEditorWindowController?
    private var settingsController: SettingsWindowController?
    /// Reopens first-run setup; the menu item is hidden when nil.
    var openSetupGuide: (() -> Void)?
    /// Draw-while-dictating state; the markup menu row is hidden when nil.
    var isMarkupEnabled: (() -> Bool)?
    var enableMarkup: (() -> Void)?
    /// Re-applies the Bluetooth microphone preference to the system route.
    var refreshMicrophoneRoute: (() -> Void)?
    /// Undo of the last automatic paste; the menu row shows only while possible.
    var canUndoLastPaste: (() -> Bool)?
    var undoLastPaste: (() -> Void)?
    /// Pastes the last transcript as heard, before corrections; hidden when nil.
    var undoLastCorrections: (() -> Void)?
    /// History fixes and the correction rules they suggest.
    var fixTranscript: ((UUID, String) -> [LearnedSubstitution])?
    var correctionSuggestions: (() -> [LearnedSubstitution])?
    var acceptCorrectionSuggestion: ((LearnedSubstitution) async -> Bool)?
    var dismissCorrectionSuggestion: ((LearnedSubstitution) -> Void)?
    /// "Check for Updates…" appears only in Sparkle builds.
    var softwareUpdater: SoftwareUpdater?
    /// Meeting recording; the menu section shows only when meetings are on.
    var meetingController: MeetingController?
    private var meetingWindowController: MeetingLiveWindowController?

    init(
        store: TranscriptStore,
        diagnosticsStore: DiagnosticsStore? = nil,
        paster: Pasting? = nil,
        pasteTranscript: ((String) -> Void)? = nil,
        currentASRModelKind: @escaping () -> ASRModelKind = { .parakeet110M },
        selectASRModel: @escaping (ASRModelKind) -> Void = { _ in },
        copyLastTranscript: @escaping () -> Void = {},
        pasteLastTranscript: @escaping () -> Void = {},
        loadCorrections: @escaping CorrectionEditorModel.Loader = { [] },
        saveCorrections: @escaping CorrectionEditorModel.Saver = { _ in false },
        currentInvocationMode: @escaping () -> DictationInvocationMode = { .toggle },
        selectInvocationMode: @escaping (DictationInvocationMode) -> Void = { _ in },
        currentDictationShortcut: @escaping () -> DictationShortcut = { .defaultShortcut },
        setDictationShortcut: @escaping (DictationShortcut) -> DictationShortcutUpdateResult = { _ in .success },
        setShortcutCaptureActive: @escaping (Bool) -> Void = { _ in },
        canChangeDictationShortcut: @escaping () -> Bool = { true },
        toggleDictation: @escaping () -> Void = {},
        isModelInstalled: @escaping (ASRModelKind) -> Bool = { _ in true },
        cancelDictation: @escaping () -> Void = {},
        canCancelDictation: @escaping () -> Bool = { false },
        isRecording: @escaping () -> Bool = { false },
        retryLastFailedCapture: @escaping () -> Void = {},
        discardFailedCapture: @escaping () -> Void = {},
        canRetryFailedCapture: @escaping () -> Bool = { false },
        canDiscardFailedCapture: @escaping () -> Bool = { false },
        availableInputDevices: @escaping () -> [MicrophoneDevice] = { [] },
        selectedInputDeviceUID: @escaping () -> String? = { nil },
        selectInputDevice: @escaping (String) -> Void = { _ in },
        canSelectInputDevice: @escaping () -> Bool = { true },
        microphoneLevelSnapshot: @escaping () -> MicrophoneLevelSnapshot = { MicrophoneLevelSnapshot(normalizedLevel: 0, sequence: 0) }
    ) {
        self.store = store
        self.diagnosticsStore = diagnosticsStore
        self.pasteTranscript = pasteTranscript ?? { text in
            _ = paster?.paste(text)
        }
        self.copyLastTranscript = copyLastTranscript
        self.pasteLastTranscript = pasteLastTranscript
        self.loadCorrections = loadCorrections
        self.saveCorrections = saveCorrections
        self.currentASRModelKind = currentASRModelKind
        self.selectASRModel = selectASRModel
        self.currentInvocationMode = currentInvocationMode
        self.selectInvocationMode = selectInvocationMode
        self.currentDictationShortcut = currentDictationShortcut
        self.setDictationShortcut = setDictationShortcut
        self.setShortcutCaptureActive = setShortcutCaptureActive
        self.canChangeDictationShortcut = canChangeDictationShortcut
        self.toggleDictation = toggleDictation
        self.isModelInstalled = isModelInstalled
        self.cancelDictation = cancelDictation
        self.canCancelDictation = canCancelDictation
        self.isRecording = isRecording
        self.retryLastFailedCapture = retryLastFailedCapture
        self.discardFailedCapture = discardFailedCapture
        self.canRetryFailedCapture = canRetryFailedCapture
        self.canDiscardFailedCapture = canDiscardFailedCapture
        self.availableInputDevices = availableInputDevices
        self.selectedInputDeviceUID = selectedInputDeviceUID
        self.selectInputDevice = selectInputDevice
        self.canSelectInputDevice = canSelectInputDevice
        self.microphoneLevelSnapshot = microphoneLevelSnapshot
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = SpeakeasyBrand.statusBarImage
            button.toolTip = statusToolTip
        }

        menu.delegate = self
        menu.autoenablesItems = false
        menu.minimumWidth = Self.menuWidth
        statusItem.menu = menu
    }

    /// Turns the menu bar mark red while the microphone records.
    func showRecordingIcon(_ recording: Bool) {
        statusItem.button?.image = recording
            ? SpeakeasyBrand.statusBarRecordingImage
            : SpeakeasyBrand.statusBarImage
    }

    func showFeedback(_ event: UserFeedbackEvent) {
        settingsController?.handleFeedback(event)
        transientFeedback = event
        feedbackGeneration &+= 1
        let generation = feedbackGeneration

        if let button = statusItem.button {
            button.title = " \(event.message)"
            button.toolTip = event.message
        }

        let duration: TimeInterval
        switch event {
        case .status:
            duration = 3
        case .error, .modelSwitchFailed:
            duration = 6
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.feedbackGeneration == generation else {
                return
            }
            self.transientFeedback = nil
            if let button = self.statusItem.button {
                button.title = ""
                button.toolTip = self.statusToolTip
            }
        }
    }


    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.minimumWidth = Self.menuWidth

        addHeader(to: menu)

        if let transientFeedback {
            let feedbackItem = NSMenuItem(title: transientFeedback.message, action: nil, keyEquivalent: "")
            let symbol = transientFeedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
            feedbackItem.image = Self.symbol(symbol, accessibilityDescription: transientFeedback.message)
            feedbackItem.isEnabled = false
            menu.addItem(feedbackItem)
        }

        let cancelAvailable = canCancelDictation()
        let retryAvailable = canRetryFailedCapture()
        let discardAvailable = canDiscardFailedCapture()
        menu.addItem(.separator())
        let recording = isRecording()
        let dictate = actionItem(
            title: recording ? "Stop Dictation" : "Start Dictation",
            action: #selector(toggleDictationAction)
        )
        dictate.image = Self.symbol(recording ? "stop.circle" : "record.circle", accessibilityDescription: dictate.title)
        // While a transcription runs, only cancelling is possible.
        dictate.isEnabled = recording || !cancelAvailable
        menu.addItem(dictate)
        if cancelAvailable || retryAvailable || discardAvailable {
            if cancelAvailable {
                let cancel = actionItem(
                    title: recording ? "Cancel Recording" : "Cancel Transcription",
                    action: #selector(cancelDictationAction)
                )
                cancel.keyEquivalent = "\u{1b}"
                cancel.keyEquivalentModifierMask = []
                menu.addItem(cancel)
            }
            if retryAvailable {
                menu.addItem(actionItem(title: "Retry Failed Capture", action: #selector(retryLastFailedCaptureAction)))
            }
            if discardAvailable {
                menu.addItem(actionItem(title: "Discard Failed Capture", action: #selector(discardFailedCaptureAction)))
            }
        }

        menu.addItem(.separator())
        let records = Array(store.allRecords().reversed().prefix(Self.recentTranscriptLimit))
        if records.isEmpty {
            let empty = NSMenuItem(title: "No transcripts yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            addSectionHeader("Recent", to: menu)
            addRecentTranscripts(records, to: menu)
            addHistoryActions(to: menu)
        }

        if let meetingController, MeetingPreferences.isEnabled() {
            menu.addItem(.separator())
            addSectionHeader("Meetings", to: menu)
            if let recording = meetingController.recording {
                let elapsed = MeetingFormat.clock(Date().timeIntervalSince(recording.startedAt))
                menu.addItem(actionItem(title: "Stop Recording · \(elapsed)", action: #selector(stopMeetingAction)))
            } else {
                let start = actionItem(title: "Record Meeting", action: #selector(startMeetingAction))
                start.isEnabled = !meetingController.isFinishing
                menu.addItem(start)
            }
            menu.addItem(actionItem(title: "Live Transcript…", action: #selector(showMeetingTranscriptAction)))
            menu.addItem(actionItem(title: "All Meetings…", action: #selector(showMeetingsAction)))
        }

        menu.addItem(.separator())
        addPickers(to: menu)

        menu.addItem(.separator())
        if let isMarkupEnabled, !isMarkupEnabled() {
            menu.addItem(actionItem(title: "Enable Draw While Dictating…", action: #selector(enableMarkupAction)))
        }
        let settings = actionItem(title: "Settings…", action: #selector(showSettings))
        settings.keyEquivalent = ","
        settings.keyEquivalentModifierMask = [.command]
        menu.addItem(settings)
        if openSetupGuide != nil {
            menu.addItem(actionItem(title: "Setup Guide…", action: #selector(showSetupGuide)))
        }
        if softwareUpdater?.isAvailable == true {
            menu.addItem(actionItem(title: "Check for Updates…", action: #selector(checkForUpdatesAction)))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            title: "Quit Speakeasy",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ))
    }

    // MARK: - Menu construction

    private func addHeader(to menu: NSMenu) {
        let item = NSMenuItem(title: "Speakeasy", action: nil, keyEquivalent: "")
        let header = MenuHeaderView(
            width: Self.menuWidth,
            activity: currentActivity(),
            shortcut: currentDictationShortcut()
        )
        item.view = header
        headerView = header
        levelSampler = LiveLevelSampler()
        menu.addItem(item)
    }

    private func updateHeader() {
        let level = levelSampler.next(microphoneLevelSnapshot())
        headerView?.update(activity: currentActivity(), level: level)
    }

    /// Transcript rows are plain text; the newest carries ⇧⌘V, and holding
    /// Option swaps it for the uncorrected paste.
    private func addRecentTranscripts(_ records: [TranscriptRecord], to menu: NSMenu) {
        for (index, record) in records.enumerated() {
            let item = NSMenuItem(
                title: Self.displayTitle(for: record.finalText),
                action: #selector(pasteHistoryItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = record.finalText
            item.toolTip = record.finalText
            guard index == 0 else {
                menu.addItem(item)
                continue
            }
            item.keyEquivalent = "v"
            item.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(item)
            if undoLastCorrections != nil {
                let raw = actionItem(title: "Paste Without Corrections", action: #selector(undoLastCorrectionsAction))
                raw.keyEquivalent = "v"
                raw.keyEquivalentModifierMask = [.command, .shift, .option]
                raw.isAlternate = true
                menu.addItem(raw)
            }
        }
    }

    private func addHistoryActions(to menu: NSMenu) {
        let copyLast = actionItem(title: "Copy Last Transcript", action: #selector(copyLastTranscriptAction))
        copyLast.keyEquivalent = "c"
        copyLast.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(copyLast)
        if canUndoLastPaste?() == true {
            menu.addItem(actionItem(title: "Undo Last Dictation", action: #selector(undoLastPasteAction)))
        }
    }

    private func addPickers(to menu: NSMenu) {
        let enabled = canSelectInputDevice()

        let microphones = NSMenu()
        microphones.autoenablesItems = false
        let selectedUID = selectedInputDeviceUID() ?? ""
        let devices = [MicrophoneDevice(uid: "", name: "System Default")] + availableInputDevices()
        for device in devices {
            let item = actionItem(title: device.name, action: #selector(selectMicrophoneAction(_:)))
            item.representedObject = device.uid
            item.state = device.uid == selectedUID ? .on : .off
            item.isEnabled = enabled
            microphones.addItem(item)
        }
        menu.addItem(submenuItem(title: "Microphone", symbol: "mic", submenu: microphones))

        let models = NSMenu()
        models.autoenablesItems = false
        let selectedKind = currentASRModelKind()
        // Picking a model here never starts a download; Settings does that.
        for kind in ASRModelKind.allCases where kind == selectedKind || isModelInstalled(kind) {
            let item = actionItem(title: kind.settingsTitle, action: #selector(selectModelAction(_:)))
            item.representedObject = kind
            item.state = kind == selectedKind ? .on : .off
            item.isEnabled = enabled
            models.addItem(item)
        }
        models.addItem(.separator())
        models.addItem(actionItem(title: "All Models…", action: #selector(showModelsAction)))
        menu.addItem(submenuItem(title: "Speech Model", symbol: "waveform", submenu: models))
    }

    private func submenuItem(title: String, symbol: String, submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = Self.symbol(symbol, accessibilityDescription: title)
        item.submenu = submenu
        return item
    }

    private func addSectionHeader(_ title: String, to menu: NSMenu) {
        if #available(macOS 14.0, *) {
            menu.addItem(.sectionHeader(title: title))
        } else {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
    }

    private func actionItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func pasteHistoryItem(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        pasteTranscript(text)
    }

    @objc private func checkForUpdatesAction() {
        softwareUpdater?.checkForUpdates()
    }

    @objc private func startMeetingAction() {
        meetingController?.start()
        showMeetingTranscriptAction()
    }

    @objc private func stopMeetingAction() {
        meetingController?.stop()
    }

    @objc private func showMeetingTranscriptAction() {
        guard let meetingController else { return }
        if meetingWindowController == nil {
            meetingWindowController = MeetingLiveWindowController(controller: meetingController)
        }
        meetingWindowController?.present()
    }

    @objc private func showMeetingsAction() {
        presentSettings(page: .meetings)
    }

    @objc private func undoLastPasteAction() {
        undoLastPaste?()
    }

    @objc private func undoLastCorrectionsAction() {
        undoLastCorrections?()
    }

    @objc private func copyLastTranscriptAction() {
        copyLastTranscript()
    }

    @objc private func pasteLastTranscriptAction() {
        pasteLastTranscript()
    }

    @objc private func toggleDictationAction() {
        toggleDictation()
    }

    @objc private func selectMicrophoneAction(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String, sender.state == .off else { return }
        selectInputDevice(uid)
    }

    @objc private func selectModelAction(_ sender: NSMenuItem) {
        guard let kind = sender.representedObject as? ASRModelKind else { return }
        selectASRModel(kind)
    }

    @objc private func showModelsAction() {
        presentSettings(page: .model)
    }

    @objc private func cancelDictationAction() {
        cancelDictation()
    }

    @objc private func retryLastFailedCaptureAction() {
        retryLastFailedCapture()
    }

    @objc private func discardFailedCaptureAction() {
        discardFailedCapture()
    }

    @objc private func changeShortcutAction() {
        guard canChangeDictationShortcut() else { return }

        setShortcutCaptureActive(true)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApplication.shared.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.presentShortcutRecorder()
            }
        }
    }

    @objc private func showSetupGuide() {
        openSetupGuide?()
    }

    @objc private func enableMarkupAction() {
        enableMarkup?()
    }

    /// Opens the shortcut recorder, e.g. from first-run setup.
    func changeShortcut() {
        changeShortcutAction()
    }

    @objc private func resetShortcutAction() {
        guard canChangeDictationShortcut() else { return }
        applyShortcut(.defaultShortcut)
    }

    @objc private func showSettings() {
        presentSettings(page: nil)
    }

    private func presentSettings(page: SettingsPage?) {
        if page != nil, settingsController != nil {
            settingsController?.close()
            settingsController = nil
        }
        if settingsController == nil {
            let model = SettingsModel(
                store: store,
                diagnosticsStore: diagnosticsStore,
                currentMode: currentInvocationMode,
                setMode: selectInvocationMode,
                currentShortcut: currentDictationShortcut,
                changeShortcut: { [weak self] in self?.changeShortcutAction() },
                resetShortcut: { [weak self] in self?.resetShortcutAction() },
                shortcutEnabled: canChangeDictationShortcut,
                availableDevices: availableInputDevices,
                selectedDevice: selectedInputDeviceUID,
                selectDevice: selectInputDevice,
                deviceEnabled: canSelectInputDevice,
                currentModel: currentASRModelKind,
                selectModel: selectASRModel,
                openCorrections: { [weak self] in self?.showCorrections() },
                pasteTranscript: pasteTranscript,
                levelSnapshot: microphoneLevelSnapshot,
                refreshMicrophoneRoute: { [weak self] in self?.refreshMicrophoneRoute?() },
                corrections: SettingsCorrectionActions(
                    fix: { [weak self] id, text in self?.fixTranscript?(id, text) ?? [] },
                    suggestions: { [weak self] in self?.correctionSuggestions?() ?? [] },
                    accept: { [weak self] suggestion in await self?.acceptCorrectionSuggestion?(suggestion) ?? false },
                    dismiss: { [weak self] suggestion in self?.dismissCorrectionSuggestion?(suggestion) },
                    list: loadCorrections
                )
            )
            model.meetings = meetingController
            if let isMarkupEnabled, let enableMarkup {
                model.markup = SettingsMarkupActions(isEnabled: isMarkupEnabled, enable: enableMarkup)
            }
            settingsController = SettingsWindowController(model: model, initialPage: page ?? .general)
        }
        settingsController?.present()
    }

    @objc private func showCorrections() {
        if correctionEditorController == nil {
            correctionEditorController = CorrectionEditorWindowController(
                loadCorrections: loadCorrections,
                saveCorrections: saveCorrections
            )
        }
        correctionEditorController?.present()
    }

    // MARK: - Helpers

    private var statusToolTip: String {
        "Speakeasy — press \(currentDictationShortcut().accessibilityName) to dictate"
    }

    private func presentShortcutRecorder() {
        defer { setShortcutCaptureActive(false) }

        guard let shortcut = ShortcutRecorder.record(
            currentShortcut: currentDictationShortcut()
        ) else {
            return
        }
        applyShortcut(shortcut)
    }

    private func applyShortcut(_ shortcut: DictationShortcut) {
        switch setDictationShortcut(shortcut) {
        case .success:
            statusItem.button?.toolTip = statusToolTip
        case .failure(let message):
            NSApplication.shared.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Couldn’t Change Shortcut"
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        levelTimer?.invalidate()
        // Timer callbacks arrive on the main run loop (including menu tracking mode).
        levelTimer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHeader() }
        }
        if let levelTimer { RunLoop.main.add(levelTimer, forMode: .common) }
    }

    func menuDidClose(_ menu: NSMenu) {
        levelTimer?.invalidate()
        levelTimer = nil
        headerView = nil
    }


    private func currentActivity() -> MenuBarActivity {
        if isRecording() {
            return .listening
        }
        if canCancelDictation() {
            return .transcribing
        }
        return .ready
    }

    /// One line that fits the menu, cut at a word boundary.
    private static func displayTitle(for text: String) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0)]
        func width(_ string: String) -> CGFloat { (string as NSString).size(withAttributes: attributes).width }
        guard width(collapsed) > titleMaxWidth else { return collapsed }
        var words: [Substring] = []
        for word in collapsed.split(separator: " ") {
            let candidate = (words + [word]).joined(separator: " ") + "…"
            if width(candidate) > titleMaxWidth { break }
            words.append(word)
        }
        // A single overlong word still gets a character cut.
        guard !words.isEmpty else {
            var cut = collapsed
            while !cut.isEmpty, width(cut + "…") > titleMaxWidth { cut.removeLast() }
            return cut + "…"
        }
        return words.joined(separator: " ") + "…"
    }

    private static func symbol(_ name: String, accessibilityDescription: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)
        image?.isTemplate = true
        return image
    }

}

private extension UserFeedbackEvent {
    var isError: Bool {
        if case .error = self {
            return true
        }
        if case .modelSwitchFailed = self { return true }
        return false
    }
}
