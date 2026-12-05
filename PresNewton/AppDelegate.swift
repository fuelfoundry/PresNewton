// AppDelegate.swift
//
// The app's shell: the menu bar item, the popover, and the permission
// lifecycle around the event tap.
//
// Most of the complexity here is recovery rather than startup. PresNewton
// depends on an Accessibility grant that the user can add or revoke at any
// moment, and macOS does not notify us when that happens, so four separate
// mechanisms converge on the same goal of getting the tap running:
//
//  * a 2s poll after a failed start, for the user granting the permission
//  * a 15s watchdog, for a tap that dies later without any user gesture
//  * an opportunistic check when the popover opens, since opening it is the
//    natural "I just fixed it" gesture
//  * a health check when the user turns the switch back on, since the
//    watchdog rebuilds nothing while it is off
//
// All four end in startTap, the only recovery path that paints the UI as
// active. (Turning the switch back on over a tap that is still healthy
// brightens the icon directly.)
// Correction is eventually consistent rather than immediate: a tap that dies
// mid-session keeps an undimmed icon until the next watchdog tick.

import Cocoa
import ApplicationServices
import os.log

/// The app's bundle identifier, and the one place it is spelled out in
/// source: the subsystem for every Logger and the identity main.swift's
/// single-instance guard looks for. The literal is the fallback for a bare
/// executable run outside the .app, and must match PRODUCT_BUNDLE_IDENTIFIER.
/// A global in this file rather than in main.swift, whose top-level
/// variables initialize in statement order; this one is lazy, so any file
/// can use it at any point.
let appBundleIdentifier = Bundle.main.bundleIdentifier ?? "io.fuelfoundry.PresNewton"

private let logger = Logger(subsystem: appBundleIdentifier, category: "AppDelegate")

/// The app's delegate: owns the menu bar item, the popover, and the event
/// tap's lifecycle.
class AppDelegate: NSObject, NSApplicationDelegate, PopoverDelegate {
    private var statusItem: NSStatusItem!
    private let eventTapManager = EventTapManager()
    private var popover: NSPopover!
    private var popoverVC: PopoverViewController!

    /// Fast poll that runs only while the tap is failing to start, so the app
    /// comes alive on its own moments after the permission is granted.
    private var permissionTimer: Timer?
    /// Slow poll that runs for the app's whole life, catching a tap that dies
    /// after a successful start.
    private var healthTimer: Timer?
    private var permissionPollCount = 0
    private let maxPermissionPolls = 150 // 5 minutes at 2s intervals
    /// The start failure most recently written to the log. The retry poll
    /// and the watchdog call startTap every few seconds, so a cause is logged
    /// when it first appears or changes, not on every tick, and recovery from
    /// a logged failure is logged once.
    private var loggedStartFailure: String?

    /// Builds the menu bar item and the popover, makes the first start
    /// attempt, and starts the watchdog.
    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupPopover()
        attemptStart()

        // Watchdog: a tap can die without any user gesture (Accessibility
        // revoked, or a system disable the callback couldn't undo). Reflect
        // that in the icon and keep trying to rebuild, without prompting.
        let watchdog = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.healIfNeeded(prompt: false)
        }
        watchdog.tolerance = 5
        healthTimer = watchdog
    }

    /// Stops both timers and tears the tap down on the way out.
    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        healthTimer?.invalidate()
        eventTapManager.stop()
    }

    /// The app was opened again while already running: show the popover.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Launching the app again while it's running (Finder double-click,
        // `open`) otherwise does nothing visible for a menu-bar app.
        if !popover.isShown { togglePopover(nil) }
        return false
    }

    /// Opts in to secure state restoration, which AppKit otherwise warns
    /// about. The app itself restores no state.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    // MARK: - Startup

    /// Tries to start the remap, and if that fails, shows the warning state,
    /// asks macOS for the permission, and leaves a retry poll running. The
    /// full-ceremony entry point: use it for launch and for user gestures,
    /// not for background health checks, since it can raise a system prompt.
    private func attemptStart() {
        if startTap() { return }

        setRuneIcon(active: false)
        showWarningState()

        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
        }

        // Retry in BOTH failure modes: waiting for the permission to be
        // granted, and waiting for tap creation to recover when it failed
        // even though we're trusted (e.g. a stale Accessibility entry from
        // an older build that the user is busy fixing).
        schedulePermissionRetry()
    }

    /// Starts the tap and updates the UI on success. False when the
    /// Accessibility permission is missing or tap creation failed; the cause
    /// goes to the log (see loggedStartFailure), since the warning shown for
    /// both looks the same and the two need different fixes.
    private func startTap() -> Bool {
        guard AXIsProcessTrusted() else {
            // Tear down any tap still registered. Untrusted, its accessibility
            // queries fail, so it would remap blind, and macOS may drop the
            // Cmd+O it posts. And while it stays enabled, isHealthy reads true,
            // so after a re-grant the health checks would skip the rebuild and
            // leave the warning up. No-op when no tap is running.
            eventTapManager.stop()
            noteStartFailure("Accessibility permission is not granted to this process", isError: false)
            return false
        }
        guard eventTapManager.start() else {
            noteStartFailure(eventTapManager.lastStartFailure?.rawValue ?? "unknown cause", isError: true)
            return false
        }
        if loggedStartFailure != nil {
            logger.notice("Event tap running again")
            loggedStartFailure = nil
        }
        setRuneIcon(active: true)
        showNormalState()
        return true
    }

    /// Logs why the tap is not running, unless that cause was the last one
    /// logged. A missing permission is routine on first launch, so it logs at
    /// notice; a trusted process whose tap is refused is the unexpected case
    /// attemptStart describes, so it logs as an error.
    private func noteStartFailure(_ cause: String, isError: Bool) {
        guard cause != loggedStartFailure else { return }
        loggedStartFailure = cause
        if isError {
            logger.error("Event tap not running: \(cause, privacy: .public)")
        } else {
            logger.notice("Event tap not running: \(cause, privacy: .public)")
        }
    }

    // The two popover states differ in height, and each is measured from its
    // own content, so the popover is resized to match whichever state is
    // being shown.

    /// Shows the normal controls and sizes the popover to them.
    private func showNormalState() {
        popoverVC.showNormalState(enabled: true)
        popover.contentSize = popoverVC.normalContentSize
    }

    /// Shows the permission instructions and sizes the popover to them.
    private func showWarningState() {
        popoverVC.showAccessibilityWarning()
        popover.contentSize = popoverVC.warningContentSize
    }

    /// Starts (or restarts) the 2s retry poll. Invalidating first keeps a
    /// second call from orphaning a running timer.
    private func schedulePermissionRetry() {
        permissionTimer?.invalidate()
        permissionPollCount = 0
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.checkPermissionAndRetry()
        }
    }

    /// One tick of the retry poll. Gives up after five minutes so a machine
    /// where the permission is never granted isn't polled forever; the 15s
    /// watchdog still covers a grant that arrives after that.
    private func checkPermissionAndRetry() {
        permissionPollCount += 1

        if permissionPollCount >= maxPermissionPolls {
            logger.notice("Permission poll timed out after \(self.maxPermissionPolls) attempts")
            permissionTimer?.invalidate()
            permissionTimer = nil
            return
        }

        // Poll until the tap actually starts, not merely until the permission
        // appears; the single-shot start attempt would otherwise dead-end.
        guard startTap() else { return }

        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    /// Recovers a tap that should be running but isn't: permission revoked
    /// and re-granted, granted after the retry window expired, or a system
    /// disable the callback's re-enable couldn't undo. Rebuilds nothing while
    /// the user's toggle is off (a disable must stick) or while the retry
    /// timer is already polling. With prompt, a user gesture gets the full
    /// path (permission prompt + fast retry); without it the watchdog rebuilds
    /// silently and paints the warning state only if that attempt fails.
    private func healIfNeeded(prompt: Bool) {
        let trusted = AXIsProcessTrusted()
        guard eventTapManager.isEnabled else {
            // Switch off: still tear down a tap whose grant is gone (silently;
            // the switch already shows off), so turning the switch back on
            // after a re-grant finds it dead and builds a fresh one instead of
            // trusting a tap that lived through the revocation.
            if !trusted { eventTapManager.stop() }
            return
        }
        guard permissionTimer == nil, !(eventTapManager.isHealthy && trusted) else { return }
        if prompt {
            attemptStart()
        } else if !startTap() {
            setRuneIcon(active: false)
            showWarningState()
        }
    }

    // MARK: - Status Item

    /// Builds the menu bar item. The app has no Dock icon or windows, so this
    /// is its entire presence on screen.
    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setRuneIcon(active: true)

        if let button = statusItem.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            // The title is a lone rune, which VoiceOver would read by its
            // Unicode name (or not at all); name the item instead.
            button.setAccessibilityLabel("PresNewton")
            button.toolTip = "PresNewton"
        }
    }

    /// Draws the menu bar glyph, dimmed when the remap is not actually
    /// running, and gives VoiceOver the same active/inactive state. The glyph
    /// is ᚹ, the rune wynn, which wrote the W sound in Old English.
    private func setRuneIcon(active: Bool) {
        guard let button = statusItem.button else { return }
        // No explicit color: the status bar draws the title in the menu bar's
        // text color for the current appearance and keeps it current when the
        // appearance changes. A baked-in NSColor (withAlphaComponent resolves
        // the dynamic color) would freeze whichever appearance was active
        // when this last ran. appearsDisabled is the status bar's own dimming.
        button.attributedTitle = NSAttributedString(
            string: "\u{16B9}",
            attributes: [
                .font: NSFont.systemFont(ofSize: 18, weight: .bold),
                .strokeWidth: -4.0,
            ]
        )
        button.appearsDisabled = !active
        button.setAccessibilityValue(active ? "Active" : "Inactive")
    }

    // MARK: - Popover

    /// Builds the popover once, up front. Its view is forced to load here so
    /// that attemptStart can drive the UI immediately afterwards without
    /// touching nil subviews.
    private func setupPopover() {
        popoverVC = PopoverViewController()
        popoverVC.delegate = self
        _ = popoverVC.view

        popover = NSPopover()
        popover.contentSize = popoverVC.normalContentSize
        popover.behavior = .transient
        // Appear and disappear instantly. The default fade-and-scale reads as
        // sluggish for a menu bar item, where the expectation is set by NSMenu,
        // which does not animate at all.
        popover.animates = false
        popover.contentViewController = popoverVC
    }

    /// Opens or closes the popover. Also the app's only activation point, so
    /// it doubles as a recovery trigger.
    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            // Opening the popover is the natural "I fixed it" gesture, so take
            // the full recovery path, prompting for the permission when we
            // aren't trusted. A no-op while the retry poll is already running
            // or the user's toggle is off; see healIfNeeded.
            healIfNeeded(prompt: true)
            NSApp.activateCompat()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // Measured again now that the content is in a window: controls
            // can report a different size before their first real layout.
            popover.contentSize = popoverVC.currentContentSize
            popover.contentViewController?.view.window?.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - PopoverDelegate

    /// The switch was flipped: apply it to the tap and repaint the icon. When
    /// turning on, first make sure the tap is still alive.
    func popoverDidToggleEnabled(_ enabled: Bool) {
        eventTapManager.isEnabled = enabled
        // Re-check tap health when re-enabling: Accessibility permission may
        // have been revoked while we were disabled. That can leave the tap
        // dead while isRunning still reads true, or alive but untrusted, so
        // probe the live tap state and the permission itself, and rebuild from
        // scratch if either is gone.
        if enabled && !(eventTapManager.isHealthy && AXIsProcessTrusted()) {
            attemptStart() // start() itself tears down a dead tap and rebuilds
            return
        }
        setRuneIcon(active: enabled)
    }

    /// Quit was clicked.
    func popoverDidRequestQuit() {
        NSApp.terminate(nil)
    }

    /// Open Settings was clicked: open the Accessibility pane and make sure
    /// the retry poll is running.
    func popoverDidRequestOpenSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        // Recovery is usually automatic once the permission is fixed: the
        // retry timer polls until the tap starts. Make sure it is polling
        // (it may have timed out). The Restart button covers the cases where
        // macOS won't apply a new grant to a running process.
        if permissionTimer == nil { schedulePermissionRetry() }
    }

    /// Restart was clicked: quit and reopen the app.
    func popoverDidRequestRestart() {
        relaunch()
    }

    // MARK: - Relaunch (quit, then a detached process reopens us)

    /// Quits and reopens the app. Needed because removing and re-adding
    /// PresNewton in System Settings writes a new permission record that
    /// macOS often won't apply to an already running process.
    private func relaunch() {
        let bundlePath = Bundle.main.bundlePath

        // Never terminate unless we know we can come back: the bundle may
        // have been moved, deleted, or unmounted (a disk image ejected after
        // launch), in which case quitting would simply lose the app.
        guard FileManager.default.fileExists(atPath: bundlePath) else {
            warn("PresNewton can't find its own application bundle, so it can't reopen itself. " +
                 "Quit and launch it again from wherever it is installed.")
            return
        }

        // A detached shell waits for this process to actually exit, then
        // reopens the app. Polling (bounded at about 30 seconds) rather than
        // a fixed sleep: if `open` ran while the old instance was still
        // exiting, the new instance's duplicate check would see it and give
        // up, leaving nothing running. The PID and bundle path are passed as
        // $0/$1 rather than interpolated into the command string, so a path
        // containing quotes or shell metacharacters can't be read as code.
        let script = "i=0; while /bin/kill -0 \"$0\" 2>/dev/null && [ \"$i\" -lt 150 ]; do sleep 0.2; i=$((i+1)); done; exec /usr/bin/open \"$1\""
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script, String(ProcessInfo.processInfo.processIdentifier), bundlePath]
        do {
            try task.run()
        } catch {
            // Terminating now would leave the user with no app at all.
            // .public: a system error string, not user data; the default
            // redaction would leave this, the path's only diagnostic, empty.
            logger.error("Failed to spawn relauncher: \(error.localizedDescription, privacy: .public)")
            warn("PresNewton couldn't start its relauncher. Quit and launch it again manually.")
            return
        }
        NSApp.terminate(nil)
    }

    /// Modal alert for the two cases where a restart was asked for but cannot
    /// be delivered. Always paired with returning early rather than quitting.
    private func warn(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Can't Restart PresNewton"
        alert.informativeText = text
        alert.alertStyle = .warning
        NSApp.activateCompat()
        alert.runModal()
    }
}

/// Activation that works on both sides of the macOS 14 API change.
extension NSApplication {
    /// activate(ignoringOtherApps:) is deprecated as of macOS 14; the
    /// parameterless activate() is its replacement.
    func activateCompat() {
        if #available(macOS 14.0, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}
