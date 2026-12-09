import ApplicationServices
import Cocoa

// #COMPLETION_DRIVE: Granola 7.907.0's tooltip and aria-label identify the stop button in Electron's AX tree.
// #SUGGEST_VERIFY: On hardware, confirm the labels are exposed after AXManualAccessibility and AXPress stops recording.
private let granolaStopLabels = ["Stop transcript", "Transcribing"]

final class AppControlsGranolaPanel: NSView, AppControlsPanel {
    static let id = "granola"
    static let name = "Granola"
    let refreshInterval: TimeInterval = 0

    static func icon() -> NSImage {
        return AppControlsApps.icon(GranolaRoomRecording.bundleIdentifier)
            ?? TouchBarIcon.symbol("record.circle", box: TouchBarIcon.appBox)
            ?? appControlsTextBadge("G")
    }

    private static let recordImage = TouchBarIcon.symbol("record.circle")
    private static let recordingImage = TouchBarIcon.symbol("circle.fill", tint: AppControlsStyle.bad)
    private let toggle = NSButton(title: "", target: nil, action: nil)
    private let roomRecording = GranolaRoomRecording.shared
    private var elapsedTimer: Timer?
    private var availabilityTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toggle.bezelStyle = .rounded
        toggle.alignment = .center
        toggle.imageScaling = .scaleNone
        toggle.target = self
        toggle.action = #selector(toggleTapped)
        addSubview(toggle)
        NotificationCenter.default.addObserver(self, selector: #selector(recordingChanged(_:)), name: GranolaRoomRecording.changed, object: nil)
    }

    required init?(coder: NSCoder) { return nil }

    deinit {
        elapsedTimer?.invalidate()
        availabilityTimer?.invalidate()
    }

    override func layout() {
        super.layout()
        toggle.frame = bounds
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }

    @objc private func recordingChanged(_: Notification) { refresh() }

    func refresh() {
        let application = roomRecording.runningApplication
        roomRecording.reconcileRecording(with: application?.processIdentifier)
        let running = application != nil
        let startedAt = roomRecording.startedAt
        toggle.isEnabled = !roomRecording.stopping
        toggle.isBordered = running
        toggle.imagePosition = running ? .imageLeft : .noImage
        if let startedAt = startedAt {
            let seconds = Int(ProcessInfo.processInfo.systemUptime - startedAt)
            show(String(format: "%d:%02d  Stop", seconds / 60, seconds % 60), image: Self.recordingImage, colour: AppControlsStyle.primaryText)
        } else if running {
            show("Record room", image: Self.recordImage, colour: AppControlsStyle.primaryText)
        } else {
            show("Granola not running", image: nil, colour: AppControlsStyle.secondaryText)
        }
        updateElapsedTimer()
        let shouldCheckAvailability = window != nil && !running
        updateAvailabilityTimer(shouldCheck: shouldCheckAvailability)
    }

    private var isVisibleRecording: Bool {
        return window != nil && roomRecording.startedAt != nil
    }

    private func show(_ title: String, image: NSImage?, colour: NSColor) {
        toggle.image = image
        toggle.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: colour,
        ])
    }

    private func updateElapsedTimer() {
        guard isVisibleRecording else {
            elapsedTimer?.invalidate()
            elapsedTimer = nil
            return
        }
        guard elapsedTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        elapsedTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateAvailabilityTimer(shouldCheck: Bool) {
        guard shouldCheck else {
            availabilityTimer?.invalidate()
            availabilityTimer = nil
            return
        }
        guard availabilityTimer == nil else { return }
        // #COMPLETION_DRIVE: The live lookup can find Granola even if its workspace launch event was missed.
        // #SUGGEST_VERIFY: On hardware, leave the panel visible and confirm it recovers after a missed launch event.
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() }
        availabilityTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func toggleTapped() { roomRecording.toggle() }
}

/// Layout and panel instances are recreated; the bar's own recording state lives for this MTMR process only.
private final class GranolaRoomRecording {
    static let bundleIdentifier = "com.granola.app"
    static let shared = GranolaRoomRecording()
    static let changed = Notification.Name("MTMRGranolaRoomRecordingChanged")

    private var recordingProcessIdentifier: pid_t?
    private(set) var startedAt: TimeInterval?
    private(set) var stopping = false

    var runningApplication: NSRunningApplication? {
        return NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).first { !$0.isTerminated }
    }

    private init() {
        let notificationCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            _ = notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.applicationChanged()
            }
        }
    }

    private func applicationChanged() {
        reconcileRecording(with: runningApplication?.processIdentifier)
        publishChange()
    }

    func reconcileRecording(with processIdentifier: pid_t?) {
        if processIdentifier != recordingProcessIdentifier { clearRecording() }
    }

    func toggle() {
        guard !stopping else { return }
        guard let application = runningApplication else {
            openGranola()
            return
        }
        if application.processIdentifier == recordingProcessIdentifier {
            stopRecording(processIdentifier: application.processIdentifier)
        } else {
            startRecording(processIdentifier: application.processIdentifier)
        }
    }

    private func startRecording(processIdentifier: pid_t) {
        guard let url = URL(string: "granola://new-document?creation_source=touchbar"), NSWorkspace.shared.open(url) else {
            debugLog("MTMR-notif: Granola recording link could not be opened")
            return
        }
        recordingProcessIdentifier = processIdentifier
        startedAt = ProcessInfo.processInfo.systemUptime
        publishChange()
    }

    private func stopRecording(processIdentifier: pid_t) {
        stopping = true
        publishChange()
        DispatchQueue.global(qos: .userInitiated).async {
            let stopped = GranolaAccessibility.stop(processIdentifier: processIdentifier)
            DispatchQueue.main.async { [weak self] in
                self?.finishStopping(processIdentifier: processIdentifier, stopped: stopped)
            }
        }
    }

    private func finishStopping(processIdentifier: pid_t, stopped: Bool) {
        guard processIdentifier == recordingProcessIdentifier else { return }
        if !stopped, runningApplication?.processIdentifier == processIdentifier {
            debugLog("MTMR-notif: Bringing Granola forward for manual stop")
            openGranola()
        }
        clearRecording()
        publishChange()
    }

    private func clearRecording() {
        recordingProcessIdentifier = nil
        startedAt = nil
        stopping = false
    }

    private func openGranola() {
        guard let url = AppControlsApps.url(Self.bundleIdentifier) else {
            debugLog("MTMR-notif: Granola is not installed")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error = error { debugLog("MTMR-notif: Could not open Granola: \(error)") }
        }
    }

    private func publishChange() {
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}

private enum GranolaAccessibility {
    static func stop(processIdentifier: pid_t) -> Bool {
        guard AXIsProcessTrusted() else {
            debugLog("MTMR-notif: Granola stop requires Accessibility trust")
            return false
        }
        let application = AXUIElementCreateApplication(processIdentifier)
        // #COMPLETION_DRIVE: A 1 s messaging timeout and 5 s traversal budget allow the AX tree to respond without a long stop delay.
        // #SUGGEST_VERIFY: Check stop latency and debug logs with a large Granola window on hardware.
        let timeoutStatus = AXUIElementSetMessagingTimeout(application, 1)
        if timeoutStatus != .success { debugLog("MTMR-notif: Granola AX timeout setup: \(timeoutStatus.rawValue)") }
        let manualStatus = AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if manualStatus != .success { debugLog("MTMR-notif: Granola AXManualAccessibility: \(manualStatus.rawValue)") }

        var search = StopControlSearch(deadline: ProcessInfo.processInfo.systemUptime + 5)
        let windows: [AXUIElement] = attribute(kAXWindowsAttribute, on: application) ?? []
        guard let button = search.find(in: windows) else {
            debugLog("MTMR-notif: Granola AX stop control not found within search limits")
            return false
        }
        let pressStatus = AXUIElementPerformAction(button, kAXPressAction as CFString)
        debugLog("MTMR-notif: Granola AX stop press: \(pressStatus.rawValue) (0 means success)")
        return pressStatus == .success
    }

    private static func attribute<Value>(_ name: String, on element: AXUIElement) -> Value? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? Value
    }

    private struct StopControlSearch {
        let deadline: TimeInterval
        private var remainingNodes = 20_000
        private var fallback: AXUIElement?

        init(deadline: TimeInterval) { self.deadline = deadline }

        mutating func find(in windows: [AXUIElement]) -> AXUIElement? {
            for window in windows {
                if let preferred = visit(window, depth: 0) { return preferred }
            }
            return fallback
        }

        private var canVisit: Bool {
            return remainingNodes > 0 && ProcessInfo.processInfo.systemUptime < deadline
        }

        private mutating func visit(_ element: AXUIElement, depth: Int) -> AXUIElement? {
            guard canVisit, depth <= 40 else { return nil }
            remainingNodes -= 1
            if let priority = matchPriority(of: element) {
                if priority == 0 { return element }
                if fallback == nil { fallback = element }
            }
            guard depth < 40, canVisit else { return nil }
            let children: [AXUIElement] = attribute(kAXChildrenAttribute, on: element) ?? []
            for child in children {
                guard canVisit else { break }
                if let preferred = visit(child, depth: depth + 1) { return preferred }
            }
            return nil
        }

        private func matchPriority(of element: AXUIElement) -> Int? {
            let role: String? = attribute(kAXRoleAttribute, on: element)
            guard role == kAXButtonRole else { return nil }
            let labels: [String] = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute].compactMap {
                attribute($0, on: element)
            }
            return granolaStopLabels.firstIndex { match in
                labels.contains { $0.range(of: match, options: .caseInsensitive) != nil }
            }
        }
    }
}
