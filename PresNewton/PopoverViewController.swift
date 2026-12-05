// PopoverViewController.swift
//
// The app's entire user interface: a small popover hanging off the menu bar
// item, laid out like a System Settings pane. Built programmatically with
// Auto Layout rather than a nib, since it is one screen and a nib would be
// the larger thing to maintain.
//
// It has two mutually exclusive states, both constructed up front and
// swapped by hiding one and showing the other: the normal state with the
// settings rows, and the warning state shown when the Accessibility
// permission is missing. Each state is a vertical stack of sections whose
// height is measured from its content, and AppDelegate sizes the popover to
// whichever is showing (normalContentSize / warningContentSize).

import Cocoa
import ServiceManagement

/// Everything the popover asks the app to do about the remap itself: the
/// enable toggle, quit, the Accessibility settings pane, and relaunch. Keeping
/// those here leaves all permission and tap logic in AppDelegate. Launch at
/// Login, Fix Clipboard and About are self-contained and handled in this file.
protocol PopoverDelegate: AnyObject {
    /// The remap switch was flipped to `enabled`.
    func popoverDidToggleEnabled(_ enabled: Bool)
    /// Quit was clicked, in either state.
    func popoverDidRequestQuit()
    /// Open Settings was clicked on the warning screen.
    func popoverDidRequestOpenSettings()
    /// Restart was clicked on the warning screen.
    func popoverDidRequestRestart()
}

/// The popover's content: builds both states and handles their controls.
class PopoverViewController: NSViewController {
    /// The popover's width, and the single source of truth for it. Heights
    /// are measured from the content rather than declared.
    static let contentWidth: CGFloat = 340

    /// Space around each state's stack, and between its sections.
    private static let margin: CGFloat = 14
    private static let sectionSpacing: CGFloat = 12
    /// Padding inside a group box row, and the gap between its text and its
    /// control.
    private static let rowInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
    private static let rowSpacing: CGFloat = 12

    // The Fix Clipboard button's titles: at rest, and its two brief results.
    private static let resetTitle = "Reset"
    private static let resetDoneTitle = "Done"
    private static let resetNotRunningTitle = "Not Running"

    weak var delegate: PopoverDelegate?

    private var normalView: NSStackView!
    private var accessibilityView: NSStackView!
    private var normalHeader: StatusHeader!
    private var warningHeader: StatusHeader!
    private var enabledSwitch: NSSwitch!
    private var launchAtLoginSwitch: NSSwitch!

    /// The size the popover needs for each state: the fixed width, and the
    /// height that state's stack measures to plus the margin above and below
    /// it. Valid once the view is loaded.
    var normalContentSize: NSSize { contentSize(for: normalView) }
    /// The same, for the warning state.
    var warningContentSize: NSSize { contentSize(for: accessibilityView) }
    /// The size for whichever state is showing now.
    var currentContentSize: NSSize { normalView.isHidden ? warningContentSize : normalContentSize }

    /// Lays the view out, then measures one state's stack and adds the
    /// margins.
    private func contentSize(for stack: NSStackView) -> NSSize {
        view.layoutSubtreeIfNeeded()
        return NSSize(width: Self.contentWidth, height: ceil(stack.fittingSize.height) + 2 * Self.margin)
    }

    /// Builds the container and both states up front. The warning state
    /// starts hidden.
    override func loadView() {
        // The height here is a placeholder; the popover sets the real one.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 300))
        self.view = container

        normalView = makeStateStack(in: container)
        accessibilityView = makeStateStack(in: container)
        accessibilityView.isHidden = true
        buildNormalView()
        buildAccessibilityView()
    }

    // Track desired state so we can re-apply when the view appears on screen.
    private var pendingEnabled: Bool = true

    /// Runs each time the popover opens: re-syncs both switches with the
    /// real state.
    override func viewWillAppear() {
        super.viewWillAppear()
        // Re-apply switch state once the view has a display context,
        // which forces NSSwitch to render the accent color correctly.
        if !normalView.isHidden {
            enabledSwitch.state = pendingEnabled ? .on : .off
            // Login Items can change externally (System Settings → General →
            // Login Items) while we run; resync on every open so the switch
            // doesn't display a stale value. The click itself is safe either
            // way, since toggleLaunchAtLogin branches on the live status.
            refreshLaunchAtLoginSwitch()
        }
    }

    // MARK: - Public state

    /// Shows the normal controls. `enabled` is the remap's real state, which
    /// is not always what the switch last showed: the app may have started
    /// the tap on its own after a permission fix.
    func showNormalState(enabled: Bool) {
        pendingEnabled = enabled
        enabledSwitch.state = enabled ? .on : .off
        normalHeader.apply(enabled ? .active : .paused)
        refreshLaunchAtLoginSwitch()
        normalView.isHidden = false
        accessibilityView.isHidden = true
    }

    /// Points the switch at the live SMAppService status. The single source
    /// of truth for that control; nothing else may set its state.
    private func refreshLaunchAtLoginSwitch() {
        launchAtLoginSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    /// Replaces the controls with the permission instructions and its Quit,
    /// Restart and Open Settings buttons.
    func showAccessibilityWarning() {
        normalView.isHidden = true
        accessibilityView.isHidden = false
    }

    // MARK: - Normal view

    /// Builds the normal state, top to bottom: the header with its status
    /// pill, a group with the remap switch and Launch at Login, a group with
    /// Fix Clipboard, and a footer with the version, About and Quit.
    private func buildNormalView() {
        normalHeader = StatusHeader()
        addSection(normalHeader.view, to: normalView)

        enabledSwitch = makeSwitch(label: "Open files with Return", action: #selector(toggleEnabled(_:)))
        enabledSwitch.state = .on
        // Its state is synced from SMAppService in showNormalState and
        // viewWillAppear before it can ever become visible.
        launchAtLoginSwitch = makeSwitch(label: "Launch at Login", action: #selector(toggleLaunchAtLogin(_:)))
        addSection(makeGroup([
            makeRow(
                title: "Open files with Return",
                caption: "Return opens the selection in Finder instead of renaming it.",
                control: enabledSwitch
            ),
            makeRow(title: "Launch at Login", control: launchAtLoginSwitch),
        ]), to: normalView)

        // Created with its widest title and pinned to that width, so the
        // brief result titles never resize the button and reflow the row.
        let resetButton = makeActionButton(title: Self.resetNotRunningTitle, action: #selector(fixClipboard(_:)))
        resetButton.widthAnchor.constraint(equalToConstant: ceil(resetButton.intrinsicContentSize.width)).isActive = true
        resetButton.title = Self.resetTitle
        resetButton.setAccessibilityLabel("Reset Clipboard")
        addSection(makeGroup([
            makeRow(
                title: "Fix Clipboard",
                caption: "Restarts the pasteboard service when copy and paste gets stuck. Clears the clipboard.",
                control: resetButton
            ),
        ]), to: normalView)

        let version = NSTextField(labelWithString: Self.versionText)
        version.font = .systemFont(ofSize: 11)
        version.textColor = .secondaryLabelColor
        // The one stretchy item in the footer, so the buttons sit right.
        version.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let footer = NSStackView(views: [
            version,
            makeActionButton(title: "About", action: #selector(showAbout)),
            makeActionButton(title: "Quit", action: #selector(quit)),
        ])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.distribution = .fill
        footer.spacing = 8
        addSection(footer, to: normalView)
    }

    /// "Version 1.0", from the bundle. Empty for a bare executable run
    /// outside the .app, which has no Info.plist to ask.
    private static var versionText: String {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return ""
        }
        return "Version \(version)"
    }

    // MARK: - Accessibility warning view

    /// Builds the warning state shown while the Accessibility permission is
    /// missing: the header, what to do, and the three ways out.
    private func buildAccessibilityView() {
        warningHeader = StatusHeader()
        warningHeader.apply(.needsPermission)
        addSection(warningHeader.view, to: accessibilityView)

        let symbol = NSImageView()
        symbol.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        symbol.contentTintColor = .systemOrange
        symbol.setAccessibilityElement(false)
        let title = NSTextField(labelWithString: "Accessibility Required")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let titleRow = NSStackView(views: [symbol, title])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.distribution = .fill
        titleRow.spacing = 6

        let message = makeCaption(
            "PresNewton needs the Accessibility permission to work. Turn it on in " +
            "System Settings → Privacy & Security → Accessibility.\n\n" +
            "If an older copy is listed there, remove it first (select it and click −), " +
            "then add this one. Use Restart if the change doesn't take effect.",
            width: Self.contentWidth - 2 * Self.margin - Self.rowInsets.left - Self.rowInsets.right
        )

        let instructions = NSStackView(views: [titleRow, message])
        instructions.orientation = .vertical
        instructions.alignment = .leading
        instructions.distribution = .fill
        instructions.spacing = 6
        instructions.translatesAutoresizingMaskIntoConstraints = false
        let box = FillView.make(.popoverGroupFill, cornerRadius: 10)
        box.addSubview(instructions)
        pin(instructions, to: box, insets: Self.rowInsets)
        addSection(box, to: accessibilityView)

        // Removing and re-adding the app in System Settings creates a fresh
        // permission record, which macOS often won't apply to an already
        // running process. Relaunching is the only fix in that case, so give
        // it a button rather than making the user quit and find the app.
        let restartButton = makeActionButton(title: "Restart", action: #selector(restart))
        // The step almost everyone needs, so it is the default button.
        let openSettingsButton = makeActionButton(title: "Open Settings", action: #selector(openSettings))
        openSettingsButton.keyEquivalent = "\r"
        let footer = NSStackView(views: [
            makeActionButton(title: "Quit", action: #selector(quit)),
            restartButton,
            NSView(), // takes the slack, so Open Settings sits right
            openSettingsButton,
        ])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.distribution = .fill
        footer.spacing = 8
        addSection(footer, to: accessibilityView)
    }

    // MARK: - Actions

    /// The remap switch was flipped: update the status pill and tell the app.
    @objc private func toggleEnabled(_ sender: NSSwitch) {
        let enabled = sender.state == .on
        // Keep pendingEnabled in sync, or viewWillAppear will reset the
        // switch to a stale value the next time the popover opens.
        pendingEnabled = enabled
        normalHeader.apply(enabled ? .active : .paused)
        delegate?.popoverDidToggleEnabled(enabled)
    }

    /// Flips the login item, branching on the live status rather than on the
    /// switch, since the two can disagree after an external change.
    @objc private func toggleLaunchAtLogin(_ sender: NSSwitch) {
        do {
            switch SMAppService.mainApp.status {
            case .enabled:
                try SMAppService.mainApp.unregister()
            case .requiresApproval:
                // Registered, but the user revoked it in System Settings.
                // register() would just throw kSMErrorLaunchDeniedByUser
                // (an error-alert dead end) because only the user can
                // re-approve it, so take them to the Login Items pane.
                SMAppService.openSystemSettingsLoginItems()
            default:
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
        // Reflect the resulting status, not the action just attempted:
        // register() can leave the item pending approval, and the switch
        // must not claim launch-at-login is on when it isn't.
        refreshLaunchAtLoginSwitch()
    }

    /// Opens the standard About panel, crediting PresButan, the app this one
    /// reimplements for modern macOS.
    @objc private func showAbout() {
        let credits = NSMutableAttributedString()

        credits.append(NSAttributedString(
            string: "Press Return to Open in Finder.\nInspired by ",
            attributes: [.font: NSFont.systemFont(ofSize: 11)]
        ))

        let link = NSAttributedString(
            string: "PresButan",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .link: URL(string: "https://briankendall.net/presButan/index.htm")!,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]
        )
        credits.append(link)

        credits.append(NSAttributedString(
            string: " by Brian Kendall.",
            attributes: [.font: NSFont.systemFont(ofSize: 11)]
        ))

        NSApp.activateCompat()
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .credits: credits,
            // A documented key of the standard About panel that has no named
            // constant.
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): Self.copyrightText(forYear: Self.currentYear),
        ]
        if let icon = NSImage(named: "AppIcon") {
            options[.applicationIcon] = icon
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    /// The first year of the copyright range, and the end year to show when
    /// this Mac's clock reads earlier than that, which only a wrong clock
    /// can. scripts/release.sh holds the same two years for its check.
    static let copyrightStartYear = 2024
    static let copyrightFallbackEndYear = 2026

    /// The current year by this Mac's clock, counted on the Gregorian
    /// calendar whatever calendar the user's region uses.
    private static var currentYear: Int {
        Calendar(identifier: .gregorian).component(.year, from: Date())
    }

    /// The About panel's copyright line, its range running to `year`.
    /// Info.plist carries the same line as static text, for Finder's Get
    /// Info and as the panel's default; this replaces only the panel's copy,
    /// so a build opened in a later year shows that year.
    static func copyrightText(forYear year: Int) -> String {
        let endYear = year < copyrightStartYear ? copyrightFallbackEndYear : year
        let range = endYear == copyrightStartYear
            ? "\(copyrightStartYear)"
            : "\(copyrightStartYear)-\(endYear)"
        return "Copyright \(range) FuelFoundry, Ltd."
    }

    private static let fixClipboardSuppressKey = "SuppressFixClipboardWarning"

    /// Restarts the macOS pasteboard server, which occasionally wedges and
    /// breaks copy and paste system-wide. Unrelated to the remap, but it is
    /// the kind of thing a menu bar utility is a convenient home for. Warns
    /// first, since it discards whatever is on the clipboard.
    @objc private func fixClipboard(_ sender: NSButton) {
        if !UserDefaults.standard.bool(forKey: Self.fixClipboardSuppressKey) {
            let alert = NSAlert()
            alert.messageText = "Fix Clipboard"
            alert.informativeText = "This will restart the macOS clipboard service (pboard). " +
                "Any content currently on your clipboard will be lost.\n\n" +
                "This is a safe operation: macOS starts the service again automatically the next time the clipboard is used."
            alert.alertStyle = .informational
            alert.addButton(withTitle: Self.resetTitle)
            alert.addButton(withTitle: "Cancel")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't show this again"

            let response = alert.runModal()
            guard response == .alertFirstButtonReturn else { return }
            // Honor the suppression checkbox only on confirmation: a
            // cancelled alert must not disable future confirmations.
            if alert.suppressionButton?.state == .on {
                UserDefaults.standard.set(true, forKey: Self.fixClipboardSuppressKey)
            }
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["pboard"]
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            NSAlert(error: error).runModal()
            return
        }

        // The confirmation alert (if shown) closes the transient popover, so
        // the button may no longer be on screen; only animate feedback when
        // it is. A closed popover can keep its window, so test visibility,
        // not just that a window exists. Status 0 means the signal was
        // delivered. Anything else is almost always "no such process", which
        // is what the fallback title says; killall doesn't distinguish that
        // from a failure to signal.
        guard sender.window?.isVisible == true else { return }
        sender.title = task.terminationStatus == 0 ? Self.resetDoneTitle : Self.resetNotRunningTitle
        sender.isEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            sender.title = Self.resetTitle
            sender.isEnabled = true
        }
    }

    /// Quit was clicked: hand it to the app.
    @objc private func quit() {
        delegate?.popoverDidRequestQuit()
    }

    /// Open Settings was clicked: hand it to the app.
    @objc private func openSettings() {
        delegate?.popoverDidRequestOpenSettings()
    }

    /// Restart was clicked: hand it to the app.
    @objc private func restart() {
        delegate?.popoverDidRequestRestart()
    }

    // MARK: - Layout helpers

    /// One of the two state views: a vertical stack of full-width sections,
    /// anchored to the top of the popover at its fixed content width. Its
    /// bottom is left free, so its height is whatever its sections need,
    /// which is what contentSize(for:) measures.
    private func makeStateStack(in container: NSView) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = Self.sectionSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.margin),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.margin),
            stack.widthAnchor.constraint(equalToConstant: Self.contentWidth - 2 * Self.margin),
        ])
        return stack
    }

    /// Appends a section to a vertical stack and stretches it to the stack's
    /// full width.
    private func addSection(_ section: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    /// A rounded box of rows with hairlines between them, like a group in
    /// System Settings.
    private func makeGroup(_ rows: [NSView]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, row) in rows.enumerated() {
            if index > 0 { addSection(makeRowSeparator(), to: stack) }
            addSection(row, to: stack)
        }
        let box = FillView.make(.popoverGroupFill, cornerRadius: 10)
        box.addSubview(stack)
        pin(stack, to: box)
        return box
    }

    /// One row of a group: a title, an optional wrapping caption under it,
    /// and a control on the right.
    private func makeRow(title: String, caption: String? = nil, control: NSView) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13)
        let text = NSStackView(views: [titleLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.distribution = .fill
        text.spacing = 2
        if let caption {
            text.addArrangedSubview(makeCaption(caption, width: textWidth(beside: control)))
        }
        // The text takes whatever the control leaves.
        text.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        let content = NSStackView(views: [text, control])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.distribution = .fill
        content.spacing = Self.rowSpacing
        content.translatesAutoresizingMaskIntoConstraints = false
        // A switch reports a larger size before it has been laid out in a
        // window than after (54x24, then 44x20). Reserving the earlier height
        // keeps the row, and so the popover, the same height whenever it is
        // measured.
        content.heightAnchor.constraint(greaterThanOrEqualToConstant: ceil(control.fittingSize.height)).isActive = true
        let row = NSView()
        row.addSubview(content)
        pin(content, to: row, insets: Self.rowInsets)
        return row
    }

    /// The width left for a row's text once the popover margins, the row's
    /// padding, the gap and the control are taken out. Captions wrap to
    /// exactly this, which is what lets each state's height be measured
    /// before the popover has ever been laid out on screen.
    private func textWidth(beside control: NSView) -> CGFloat {
        Self.contentWidth - 2 * Self.margin
            - Self.rowInsets.left - Self.rowInsets.right
            - Self.rowSpacing - ceil(control.fittingSize.width)
    }

    /// Small secondary text that wraps at `width`.
    private func makeCaption(_ string: String, width: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false // wrapping labels are selectable by default
        label.preferredMaxLayoutWidth = width
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }

    /// The hairline between two rows of a group, inset to line up with the
    /// rows' text.
    private func makeRowSeparator() -> NSView {
        let line = FillView.make(.separatorColor, cornerRadius: 0)
        let container = NSView()
        container.addSubview(line)
        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.rowInsets.left),
            line.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            line.topAnchor.constraint(equalTo: container.topAnchor),
            line.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    /// A small switch for a row. The row's title is a separate label, so the
    /// switch carries the same words for VoiceOver.
    private func makeSwitch(label: String, action: Selector) -> NSSwitch {
        let toggle = NSSwitch()
        toggle.controlSize = .small
        toggle.target = self
        toggle.action = action
        toggle.setAccessibilityLabel(label)
        return toggle
    }

    /// Standard push button for this popover: small, with the rounded bezel,
    /// and no wider than its title needs.
    private func makeActionButton(title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

}

/// Pins a child inside its parent, `insets` in from each edge. All padding in
/// this file is done this way, with explicit constraints, rather than with
/// NSStackView.edgeInsets: a horizontal stack did not pad its top and bottom
/// around a tall arranged view, which left captions touching their box.
private func pin(_ child: NSView, to parent: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
    NSLayoutConstraint.activate([
        child.topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom),
    ])
}

// MARK: - Header

/// The top row of both states: the rune badge, the app's name, and a pill
/// that says in words what the remap is doing. The dot repeats the state for
/// a glance; the words carry it, so nothing rests on color alone.
private final class StatusHeader {
    /// What the pill can say.
    enum Status {
        case active
        case paused
        case needsPermission
    }

    let view = NSStackView()
    private let badge = RuneBadgeView()
    private let dot = FillView.make(.systemGray, cornerRadius: 3.5)
    private let label = NSTextField(labelWithString: "")

    /// Builds the row: the badge, the name, and the pill at the trailing
    /// edge. Starts as Active.
    init() {
        let title = NSTextField(labelWithString: "PresNewton")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        // The one stretchy item, so the pill sits at the trailing edge.
        title.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        label.font = .systemFont(ofSize: 11, weight: .semibold)
        let pillContent = NSStackView(views: [dot, label])
        pillContent.orientation = .horizontal
        pillContent.alignment = .centerY
        pillContent.distribution = .fill
        pillContent.spacing = 6
        pillContent.translatesAutoresizingMaskIntoConstraints = false
        // A radius larger than the pill is tall: FillView caps it at half
        // the height, which makes the ends fully round.
        let pill = FillView.make(.popoverPillFill, cornerRadius: 100)
        pill.addSubview(pillContent)
        pill.setContentHuggingPriority(.required, for: .horizontal)

        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.setAccessibilityElement(false)

        view.addArrangedSubview(badge)
        view.addArrangedSubview(title)
        view.addArrangedSubview(pill)
        view.orientation = .horizontal
        view.alignment = .centerY
        view.distribution = .fill
        view.spacing = 9

        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 26),
            badge.heightAnchor.constraint(equalToConstant: 26),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
        ])
        pin(pillContent, to: pill, insets: NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 9))
        apply(.active)
    }

    /// Sets the badge color, the dot and the pill's words for a status.
    func apply(_ status: Status) {
        switch status {
        case .active:
            badge.isActive = true
            dot.fillColor = .systemGreen
            label.stringValue = "Active"
        case .paused:
            badge.isActive = false
            dot.fillColor = .systemGray
            label.stringValue = "Paused"
        case .needsPermission:
            badge.isActive = false
            dot.fillColor = .systemOrange
            label.stringValue = "Needs Permission"
        }
    }
}

/// The app's mark: the rune from the menu bar item, white on a rounded
/// square that takes the accent color while the remap is active and goes
/// gray while it is not.
private final class RuneBadgeView: NSView {
    var isActive = true {
        didSet { needsDisplay = true }
    }

    /// Draws the rounded square, then the rune on top of it.
    override func draw(_ dirtyRect: NSRect) {
        // Resolved here, at draw time, so the accent color and the appearance
        // are always the current ones.
        (isActive ? NSColor.controlAccentColor : NSColor.systemGray).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()

        // The rune as two strokes on a 24-unit grid with y pointing down
        // (the stem, then the bowl), scaled to a 15pt glyph in a 26pt badge
        // and centered.
        let glyphSize = bounds.width * 15 / 26
        let unit = glyphSize / 24
        let origin = NSPoint(x: (bounds.width - glyphSize) / 2, y: (bounds.height - glyphSize) / 2)
        // Maps a grid position to a point in this view, whose y points up.
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: origin.x + x * unit, y: origin.y + (24 - y) * unit)
        }
        let rune = NSBezierPath()
        rune.move(to: point(8, 3))
        rune.line(to: point(8, 21))
        rune.move(to: point(8, 4))
        rune.line(to: point(16, 9))
        rune.line(to: point(8, 14))
        rune.lineWidth = 2.6 * unit
        rune.lineCapStyle = .round
        rune.lineJoinStyle = .round
        NSColor.white.setStroke()
        rune.stroke()
    }
}

// MARK: - Fills

/// A rounded, filled rectangle: the group boxes, the hairlines, the status
/// pill and its dot. Layer-backed and painted through updateLayer, where
/// AppKit has the view's appearance current, so a dynamic color is resolved
/// for light or dark each time rather than frozen at creation.
private final class FillView: NSView {
    var fillColor: NSColor = .clear {
        didSet { needsDisplay = true }
    }
    var cornerRadius: CGFloat = 0 {
        didSet { needsDisplay = true }
    }

    /// Creates a layer-backed fill with the given color and corner radius,
    /// ready for Auto Layout.
    static func make(_ color: NSColor, cornerRadius: CGFloat) -> FillView {
        let view = FillView()
        view.wantsLayer = true
        view.fillColor = color
        view.cornerRadius = cornerRadius
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }

    /// Paint through updateLayer rather than draw(_:).
    override var wantsUpdateLayer: Bool { true }

    /// Paints the fill. AppKit calls this whenever the view needs display,
    /// including after a light/dark change.
    override func updateLayer() {
        layer?.cornerRadius = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        layer?.backgroundColor = fillColor.cgColor
    }

    /// Repaints after a resize, since the corner radius is capped by the size.
    override func layout() {
        super.layout()
        needsDisplay = true
    }
}

/// The popover's two custom fills, each defined for light and for dark.
private extension NSColor {
    /// The faint lift of a group box off the popover's own material.
    static let popoverGroupFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.06)
            : NSColor(white: 0, alpha: 0.04)
    }

    /// The status pill, a step stronger than a group box.
    static let popoverPillFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.1)
            : NSColor(white: 0, alpha: 0.07)
    }
}
