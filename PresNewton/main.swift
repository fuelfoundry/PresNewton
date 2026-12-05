// main.swift
//
// Entry point. Runs the single-instance guard before any UI exists, then
// hands off to AppDelegate.
//
// The guard matters more here than in most apps: each instance installs its
// own session tap and its own menu bar item. The taps do not double the remap,
// since whichever sits at the head of the chain swallows a remapped Return
// before the other sees it, but each switch controls only its own copy's
// tap: turning the head copy off hands Return to the other, which keeps
// remapping. Written as top-level code rather than inside the delegate so a
// duplicate exits before it can claim a tap or a menu bar slot.

import Cocoa
import UserNotifications

// Check if another instance of PresNewton is already running (by bundle
// identifier). This catches any copy with this identifier, whatever its version.
let myPID = ProcessInfo.processInfo.processIdentifier
let runningCopies = NSRunningApplication.runningApplications(withBundleIdentifier: appBundleIdentifier)
    .filter { $0.processIdentifier != myPID }

// Seniority for the survivor rule below: the earlier launch is senior, PID
// breaks ties. When either side has no launch date (nil for processes not
// launched through LaunchServices, such as a direct exec or an Xcode run), fall
// back to PID order alone, which approximates launch order on a running
// system until the kernel's PID counter wraps, after which the older copy can
// hold the higher PID and both instances survive. That residual window is
// accepted: ranking an undated copy as always-senior or always-junior lets
// the two-instance case through far more often, in one direction or the other.
private func isSenior(_ other: NSRunningApplication, to me: NSRunningApplication) -> Bool {
    if let theirs = other.launchDate, let mine = me.launchDate, theirs != mine {
        return theirs < mine
    }
    return other.processIdentifier < me.processIdentifier
}

// Only defer to a *senior* copy that is still alive. If both copies simply
// checked "does another copy exist", two instances launched near-simultaneously
// (e.g. Launch at Login racing a manual open) would each see the other and
// BOTH exit, leaving the user with none. The junior instance exits; the senior
// stays. The kill(2) probe skips a stale LaunchServices entry whose process
// has already exited, which would otherwise make the fresh instance defer to
// a corpse. The pid > 0 test is not redundant: a terminated
// NSRunningApplication reports a pid of -1, and kill(-1, 0) is the broadcast
// form, which succeeds, so without it the probe would report a corpse alive.
let me = NSRunningApplication.current
if let senior = runningCopies.first(where: {
    isSenior($0, to: me) && $0.processIdentifier > 0 && kill($0.processIdentifier, 0) == 0
}) {
    // Show the user the copy that is running: opening its bundle sends it a
    // reopen event, and its applicationShouldHandleReopen opens the popover,
    // just as double-clicking the running copy would. This is the visible
    // answer to the second launch; the notification below only reaches
    // Notification Center. The wait is bounded like the notification
    // hand-off below, and its completion handler only signals, for the
    // reason given there.
    if let seniorURL = senior.bundleURL {
        let reopened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: seniorURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            reopened.signal()
        }
        _ = reopened.wait(timeout: .now() + 3)
    }

    // Post a system notification saying why this instance won't start, but
    // only from a real bundle: UNUserNotificationCenter.current() raises
    // NSInternalInconsistencyException in a bundle-less process (the bare
    // executable run outside the .app), which must still exit cleanly.
    if Bundle.main.bundleIdentifier != nil {
        let center = UNUserNotificationCenter.current()
        // .provisional delivers quietly without ever showing a permission
        // prompt: straight to Notification Center, with no banner or sound
        // until the user promotes it there. A prompt would be useless here:
        // this process exits within seconds, which would tear the prompt down
        // before the user could answer it (and the notification would never
        // be authorized, let alone delivered).
        let delivered = DispatchSemaphore(value: 0)
        center.requestAuthorization(options: [.alert, .provisional]) { granted, _ in
            guard granted else {
                delivered.signal()
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "PresNewton Already Running"
            content.body = "PresNewton is already running. Look for the ᚹ in your menu bar."
            let request = UNNotificationRequest(identifier: "already-running", content: content, trigger: nil)
            center.add(request) { _ in
                delivered.signal()
            }
        }
        // Bounded wait for the hand-off to the notification daemon, then exit
        // exactly once, from this thread: the completion handlers above run on
        // a background queue, and letting them call exit(1) concurrently with
        // a main-thread exit(1) would be undefined behavior during teardown.
        _ = delivered.wait(timeout: .now() + 3)
    }
    exit(1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
