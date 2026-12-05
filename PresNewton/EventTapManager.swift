// EventTapManager.swift
//
// The remap engine. Installs a session-wide CGEvent tap and, while Finder is
// frontmost and actually holds keyboard focus, swallows an unmodified Return
// and posts Cmd+O in its place, so the selection opens instead of entering
// inline rename.
//
// Three constraints shape everything below:
//
//  1. eventTapCallback runs while the WindowServer is synchronously blocked
//     waiting for its verdict on the keystroke. Every branch must be a cheap
//     comparison or a bounded IPC. An early version called the text input
//     system from the callback and deadlocked for 27 seconds, after which
//     macOS disabled the tap and delivered the keystroke unmodified. Nothing
//     unbounded may be added there: no TIS calls, no uncapped AX queries.
//  2. The tap is a C API that holds a raw pointer to this object, so its
//     ownership is managed by hand through Unmanaged rather than by ARC.
//  3. The tap is serviced on a dedicated thread (see spawnTapThread), not the
//     main thread, so no main-thread work (a layout lookup, a modal alert, an
//     XPC round-trip) can sit in front of a keystroke the WindowServer is
//     waiting on. Everything the callback reads is therefore either fixed
//     before any tap exists or behind a lock.

import Cocoa
import ApplicationServices
import Carbon.HIToolbox
import os

private let logger = Logger(subsystem: appBundleIdentifier, category: "EventTap")

/// Owns the event tap's lifecycle and the state its callback reads.
///
/// Subclasses NSObject only so it can observe notifications: keyboard layout
/// changes and app activations.
class EventTapManager: NSObject {
    // Lifecycle bookkeeping, main thread only: start(), stop() and isHealthy
    // read and write these, and the callback never touches them.
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retainedSelf: Unmanaged<EventTapManager>?
    private(set) var isRunning = false

    /// Run loop of the thread that services the tap. Set once in init, before
    /// any tap exists, and never changed.
    private let tapRunLoop: CFRunLoop

    /// The live tap as the callback sees it, for re-arming after a system
    /// disable. A lock of its own because the main thread publishes it in
    /// start() and clears it in stop() while a callback may be running.
    /// CFMachPort is not Sendable, hence the unchecked lock API; the lock is
    /// the synchronization.
    private let liveTap = OSAllocatedUnfairLock<CFMachPort?>(uncheckedState: nil)

    // State the callback reads. The callback runs on the tap thread while the
    // main thread writes isEnabled, oKeyCode and finderFrontPID, so this lock
    // is load-bearing; it also keeps each read of the group atomic and cheap.
    private let state = OSAllocatedUnfairLock(initialState: TapState())

    /// Everything the callback needs to reach. Kept in one struct behind one
    /// lock so a single acquisition yields every field a decision needs
    /// (isEnabled, finderFrontPID and oKeyCode together), rather than taking
    /// a lock per field while the WindowServer waits. The suppression set
    /// still costs its own acquisition on every Return/Enter key-up and
    /// autorepeat, and on the key-down that swallows.
    struct TapState {
        var isEnabled: Bool = true
        /// Finder's PID while Finder is the frontmost app, else nil. Cached by
        /// the main thread from NSWorkspace activation notifications, because
        /// frontmostApplication is updated by the main run loop and documents
        /// no thread safety for the tap thread to lean on.
        var finderFrontPID: pid_t?
        // Key codes (Return / keypad Enter) whose key-down we swallowed and
        // whose key-up must therefore be swallowed too. Tracked per key code
        // so overlapping Return + keypad Enter presses pair each key-up with
        // its own key-down instead of consuming a shared flag out of order.
        var suppressedKeyUps: Set<Int> = []
        /// Key code that produces "o" with Command held in the active layout,
        /// resolved on the main thread and cached here because the lookup
        /// itself is forbidden inside the callback.
        var oKeyCode: CGKeyCode = CGKeyCode(kVK_ANSI_O)
    }

    /// The user-facing on/off switch. Read by the callback once per
    /// non-autorepeat Return/Enter key-down; a press already in flight keeps
    /// the fate its key-down got, so its key-up and autorepeats ignore a
    /// toggle that lands mid-press.
    var isEnabled: Bool {
        get { state.withLock { $0.isEnabled } }
        set { state.withLock { $0.isEnabled = newValue } }
    }

    /// Live probe of the tap, unlike the bookkeeping flag isRunning: a disable
    /// the callback's re-enable couldn't recover leaves isRunning true while
    /// the tap itself is dead, and a revoked Accessibility grant may too.
    /// (AppDelegate tears the tap down whenever a check finds the grant
    /// missing, the watchdog included while the switch is off, so a revoke
    /// and re-grant rebuild the tap unless both land between two checks.)
    /// Main thread only.
    var isHealthy: Bool {
        guard isRunning, let tap = eventTap else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// Why start() can fail once the process is trusted. The raw value is the
    /// cause as written to the log.
    enum StartFailure: String {
        case tapRefused = "the WindowServer refused to create the event tap"
        case runLoopSourceFailed = "the event tap's run loop source could not be created"
    }

    /// Why the most recent start() returned false, for the app's log; nil
    /// once a start succeeds. Main thread only, like start() itself.
    private(set) var lastStartFailure: StartFailure?

    /// Starts the tap thread, resolves the layout's key code, and begins
    /// observing layout changes and app activations. It does not create the
    /// tap; start() does.
    override init() {
        tapRunLoop = Self.spawnTapThread()
        super.init()
        refreshOKeyCode()
        // The keyboard layout can change at runtime. Re-resolve when it does,
        // always here on the main thread, never inside the event tap callback:
        // TIS round-trips through the text input system, which can block
        // behind the keyboard event pipeline the callback is holding up. With
        // the tap on its own thread, a slow lookup here delays only the main
        // thread, never a keystroke.
        // deliverImmediately matters: a menu-bar app is almost never the
        // active application, and the default suspension behavior would hold
        // the notification until it is (i.e. until the popover next opened),
        // leaving the cached key code stale after a layout switch.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(inputSourceDidChange),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        // Track whether Finder is frontmost, for the callback (see
        // TapState.finderFrontPID). Activations are delivered by the main run
        // loop, the same one that updates frontmostApplication, so the cache
        // is about as fresh as reading that property on the main thread was.
        // Terminations clear it too: a Finder that quits or crashes while
        // frontmost must not stay cached until some other app activates.
        noteFrontmost(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationDidActivate(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationDidTerminate(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    /// Stops observing. In practice this never runs: the app keeps one
    /// manager for its whole life.
    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// The keyboard layout changed: re-resolve the key code for "o".
    @objc private func inputSourceDidChange() {
        refreshOKeyCode()
    }

    /// An app came to the front: note whether it is Finder.
    @objc private func applicationDidActivate(_ notification: Notification) {
        noteFrontmost(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }

    /// An app quit: if it was the cached frontmost Finder, forget it.
    @objc private func applicationDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        state.withLock { state in
            if state.finderFrontPID == pid { state.finderFrontPID = nil }
        }
    }

    /// Caches Finder's PID while it is frontmost, nil otherwise.
    private func noteFrontmost(_ app: NSRunningApplication?) {
        let finderPID = app?.bundleIdentifier == "com.apple.finder" ? app?.processIdentifier : nil
        state.withLock { $0.finderFrontPID = finderPID }
    }

    /// Starts the thread that services the tap and returns its run loop. The
    /// thread lives as long as the process, parked in its run loop between
    /// taps; start() and stop() attach and detach the tap's source from the
    /// main thread, which CFRunLoop supports from any thread.
    private static func spawnTapThread() -> CFRunLoop {
        // Carries the run loop out of the thread's closure.
        final class RunLoopBox { var runLoop: CFRunLoop? }
        let box = RunLoopBox()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.runLoop = CFRunLoopGetCurrent()
            // A run loop with no sources returns at once; this port, which
            // never fires, keeps it parked while no tap is attached.
            RunLoop.current.add(NSMachPort(), forMode: .default)
            ready.signal()
            while true { CFRunLoopRun() }
        }
        thread.name = "PresNewton event tap"
        // The WindowServer waits on every callback: never queue it behind
        // lower-priority work.
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return box.runLoop!
    }

    /// Resolves the key code that produces "o" with ⌘ held in the current
    /// layout and caches it for the callback. Falls back to the ANSI position
    /// for layouts with no such key (macOS applies its own Latin fallback for
    /// Cmd-shortcuts on such layouts).
    private func refreshOKeyCode() {
        let resolved = resolvedKeyCode(for: 0x6F) ?? CGKeyCode(kVK_ANSI_O) // 0x6F = "o"
        state.withLock { $0.oKeyCode = resolved }
    }

    /// Creates the tap, wires it to the tap thread's run loop, and enables it.
    /// Returns false when the Accessibility permission is missing or the
    /// WindowServer refuses the tap; callers treat that as "not running yet"
    /// and retry. Safe to call repeatedly: a live tap is left in place and a
    /// dead one is rebuilt.
    func start() -> Bool {
        // A live tap is left alone: stop() below would otherwise tear down and
        // rebuild a working tap whenever a caller retries while it is still
        // alive, dropping keystrokes in the gap. (Rebuilding is safe, since
        // stop() balances the retained self and invalidates the port; it is
        // just wasteful.) But a dead tap still bookkept as running (revoked
        // permission, a disable the callback's re-enable couldn't recover) is
        // torn down and rebuilt rather than reported as success, so no caller
        // paints active UI over a corpse.
        if isHealthy {
            lastStartFailure = nil
            return true
        }
        stop()

        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)

        // Retain self for the lifetime of the tap to prevent use-after-free.
        let retained = Unmanaged.passRetained(self)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: retained.toOpaque()
        ) else {
            retained.release() // Balance the retain since tap creation failed
            lastStartFailure = .tapRefused
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            retained.release()
            lastStartFailure = .runLoopSourceFailed
            return false
        }

        self.retainedSelf = retained
        self.eventTap = tap
        self.runLoopSource = source
        // Publish before scheduling, so a disable notice that arrives first
        // finds a tap to re-arm.
        liveTap.withLockUnchecked { $0 = tap }
        CFRunLoopAddSource(tapRunLoop, source, .commonModes)
        CFRunLoopWakeUp(tapRunLoop)
        CGEvent.tapEnable(tap: tap, enable: true)
        isRunning = true
        lastStartFailure = nil
        return true
    }

    /// Tears the tap down and releases everything start() claimed, leaving the
    /// object reusable. Called on quit, and by start() before rebuilding a tap
    /// that died.
    func stop() {
        // Idempotent: safe to call multiple times.
        guard isRunning else { return }

        // Unpublish first, so a callback still running on the tap thread
        // finds nothing to re-arm.
        liveTap.withLockUnchecked { $0 = nil }
        // Detach before disabling: tapEnable(false) makes the WindowServer
        // send a disable notice to this tap's own port, and with the source
        // still on the tap thread's run loop the callback would take our own
        // disable for the system's.
        if let source = runLoopSource {
            CFRunLoopRemoveSource(tapRunLoop, source, .commonModes)
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            // Tear the tap down explicitly rather than trusting the port's
            // last release to do it: a self-heal rebuild must not leave a
            // disabled tap registered with the WindowServer.
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        eventTap = nil
        isRunning = false

        // Balance the retain from start(), but on the tap thread, queued
        // behind any callback still running there: the callback reaches the
        // manager only through the pointer that retain keeps valid.
        if let retained = retainedSelf {
            retainedSelf = nil
            CFRunLoopPerformBlock(tapRunLoop, CFRunLoopMode.commonModes.rawValue) {
                retained.release()
            }
            CFRunLoopWakeUp(tapRunLoop)
        }

        // Per-press suppression state is scoped to a tap session. A key-up
        // released while the tap was down can never arrive to consume its
        // entry, and a stale entry would swallow an unrelated key-up (and
        // mute its autorepeats) after the next start().
        state.withLock { $0.suppressedKeyUps.removeAll() }
    }

    // MARK: - Lock-protected state access for the callback

    // These exist so the callback never touches `state` directly, and so each
    // access it makes is exactly one lock acquisition.

    /// Snapshots the whole state for a fresh (non-autorepeat) Return/Enter
    /// key-down, below the hot paths that only need a single field, and in
    /// the same lock acquisition drops any suppression still pending for that
    /// key code. A fresh press proves the key was released since its last
    /// key-down, so a leftover entry belongs to a key-up the tap never saw
    /// (Secure Event Input was on, or the system disabled the tap mid-press
    /// and the callback re-armed it in place). Left alone, it would swallow
    /// this press's key-up and mute its autorepeats in whatever app is front.
    fileprivate func beginKeyDown(of keyCode: Int) -> TapState {
        state.withLock { state in
            state.suppressedKeyUps.remove(keyCode)
            return state
        }
    }

    /// Records that this key code's key-down was swallowed, so its matching
    /// key-up must be swallowed too.
    fileprivate func suppressKeyUp(of keyCode: Int) {
        state.withLock { _ = $0.suppressedKeyUps.insert(keyCode) }
    }

    /// Atomically consumes (removes and reports) a pending key-up
    /// suppression. One lock acquisition and no TapState snapshot: this is
    /// the callback's hot path for every Return/Enter key-up, run while the
    /// WindowServer waits on us.
    fileprivate func consumeSuppressedKeyUp(of keyCode: Int) -> Bool {
        state.withLock { $0.suppressedKeyUps.remove(keyCode) != nil }
    }

    /// Tests the suppression without consuming it, for autorepeat key-downs:
    /// they must mirror the initial press but must not consume the entry the
    /// eventual key-up still needs.
    fileprivate func isKeyUpSuppressed(_ keyCode: Int) -> Bool {
        state.withLock { $0.suppressedKeyUps.contains(keyCode) }
    }

    /// Re-arms a tap the system disabled, e.g. after a callback overran its
    /// deadline. Called from the callback itself, on the tap thread, on the
    /// disable notification, so it reads the tap through liveTap rather than
    /// the main thread's bookkeeping. Returns false when there is no live tap
    /// to re-arm: stop() already unpublished it, so the disable was ours.
    fileprivate func reEnableTap() -> Bool {
        guard let tap = liveTap.withLockUnchecked({ $0 }) else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }
}

// MARK: - Event Tap Callback (C-convention free function)

/// Decides the fate of every key event in the session. Runs on the tap thread
/// (see EventTapManager.spawnTapThread), never the main thread.
///
/// Returns the event to let it through, or nil to swallow it. A free function
/// rather than a method because CGEvent.tapCreate takes a C function pointer;
/// the manager arrives through `userInfo` as an Unmanaged pointer.
///
/// The branch order is deliberate rather than incidental. The cheapest and
/// most common rejections come first, so a keystroke that is not Return is
/// rejected by a handful of integer comparisons plus one CGEvent key-code
/// field read: no allocation, no IPC, no lock. Only a real candidate for
/// remapping reaches the accessibility queries near the bottom, and those are
/// capped; see the file header for why that matters.
private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo = userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let manager = Unmanaged<EventTapManager>.fromOpaque(userInfo).takeUnretainedValue()

    // Re-enable if the system disabled our tap (e.g. callback took too long).
    // Logged only when there was a live tap to re-arm, so a disable notice
    // that stop() itself caused never reads as a system disable.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if manager.reEnableTap() {
            logger.error("Event tap disabled by system (event type \(type.rawValue)); re-enabled")
        }
        return Unmanaged.passUnretained(event)
    }

    guard type == .keyDown || type == .keyUp else {
        return Unmanaged.passUnretained(event)
    }

    // Fast path: everything except Return / numpad Enter passes straight through.
    let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
    guard keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter else {
        return Unmanaged.passUnretained(event)
    }

    // A key-up whose key-down we swallowed must be swallowed too, even if the
    // front app or the enabled state changed between the two events.
    if type == .keyUp {
        return manager.consumeSuppressedKeyUp(of: keyCode) ? nil : Unmanaged.passUnretained(event)
    }

    // Autorepeat mirrors the initial key-down's fate: if that one was swallowed
    // (its key-up is still pending suppression), swallow the repeats too rather
    // than posting another Cmd+O per repeat: holding Return must open the
    // selection once, not re-open it ~15 times a second. If the initial press
    // passed through (text field, dialog, disabled, ...), let the repeats pass.
    if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
        return manager.isKeyUpSuppressed(keyCode) ? nil : Unmanaged.passUnretained(event)
    }

    let tapState = manager.beginKeyDown(of: keyCode)

    guard tapState.isEnabled else {
        return Unmanaged.passUnretained(event)
    }

    // Don't intercept if modifier keys are held (Cmd+Enter, Ctrl+Enter, Shift+Enter, etc.)
    guard event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty else {
        return Unmanaged.passUnretained(event)
    }

    guard let finderPID = tapState.finderFrontPID else {
        return Unmanaged.passUnretained(event)
    }

    // LaunchServices' frontmost app is not always the keystroke's receiver:
    // a non-activating panel (Spotlight, launchers, the emoji picker) can
    // own keyboard focus while Finder stays "frontmost". Ask the
    // accessibility server which app actually has focus; if it answers and
    // it isn't Finder, leave the keystroke alone. If it can't answer within
    // the timeout, fall back to the frontmost check rather than break the
    // core behavior.
    if let focusedPID = focusedApplicationPID(), focusedPID != finderPID {
        return Unmanaged.passUnretained(event)
    }

    // Let Return through where it has a native job to do: confirming text
    // entry (rename, search, Go to Folder), activating a highlighted menu
    // item, or activating a dialog's default button (e.g. the Empty Trash
    // confirmation).
    if shouldLetEnterThrough(pid: finderPID) {
        return Unmanaged.passUnretained(event)
    }

    // Swallow the Return key and post Cmd+O instead. If the synthetic event
    // can't be created, let the keystroke through rather than eat it: a
    // native rename beats nothing happening at all.
    guard postCommandO(virtualKey: tapState.oKeyCode) else {
        return Unmanaged.passUnretained(event)
    }
    manager.suppressKeyUp(of: keyCode)
    return nil
}

/// PID of the application that owns keyboard focus according to the
/// accessibility server, or nil if it can't be determined within the
/// messaging timeout.
private func focusedApplicationPID() -> pid_t? {
    let systemWide = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(systemWide, axMessagingTimeout)
    var appRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
          let appRef = appRef,
          CFGetTypeID(appRef) == AXUIElementGetTypeID() else {
        return nil
    }
    var pid: pid_t = 0
    guard AXUIElementGetPid(appRef as! AXUIElement, &pid) == .success else { return nil } // safe: type ID checked above
    return pid
}

// MARK: - Accessibility helpers

/// Cap for every AX round-trip on the callback path: the system-wide focus
/// query in focusedApplicationPID(), and each of shouldLetEnterThrough()'s
/// round-trips to Finder. Worst case is four of these back to back. The
/// default is 6 seconds, which would stall the event tap far past the point
/// where the system kills it. On timeout we fail toward remapping, the app's
/// core behavior.
private let axMessagingTimeout: Float = 0.1

/// Returns true when Return should keep its native meaning in Finder:
/// a text control is focused, a menu is being tracked (Return activates the
/// highlighted item), or a dialog/sheet is front.
///
/// Round-trips are batched with AXUIElementCopyMultipleAttributeValues so the
/// worst case is 3 bounded IPCs, not one per attribute.
private func shouldLetEnterThrough(pid: pid_t) -> Bool {
    let appElement = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)

    // Round-trip 1: both top-level elements in one call.
    let elements = copyElementAttributes(
        [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute], of: appElement)

    if let focused = elements[0],
       let role = copyStringAttribute(kAXRoleAttribute, of: focused) { // round-trip 2
        // Text entry: Return confirms it (rename, search, Go to Folder).
        if role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole {
            return true
        }
        // Menu tracking (e.g. a context menu with an item highlighted):
        // Return activates the highlighted item.
        if role == kAXMenuItemRole || role == kAXMenuRole || role == kAXMenuBarItemRole {
            return true
        }
    }

    if let window = elements[1] {
        // Round-trip 3: window role and subrole in one call.
        let attributes = copyStringAttributes([kAXRoleAttribute, kAXSubroleAttribute], of: window)
        if attributes[0] == kAXSheetRole {
            return true
        }
        if let subrole = attributes[1],
           subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole {
            return true
        }
    }

    return false
}

/// Shared fetch for the batch helpers below: several attributes in one AX
/// round-trip. nil when the call fails outright or the reply has an
/// unexpected shape; individual missing attributes come back as AX error
/// sentinels *within* the array and are filtered by the typed wrappers,
/// exactly like a failed single-attribute copy.
private func copyRawAttributes(_ attributes: [String], of element: AXUIElement) -> [CFTypeRef]? {
    var valuesRef: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(), &valuesRef) == .success,
          let values = valuesRef as? [CFTypeRef], values.count == attributes.count else {
        return nil
    }
    return values
}

/// Fetches several attributes in a single AX round-trip, keeping only values
/// that are AXUIElements, with the messaging timeout applied to each.
private func copyElementAttributes(_ attributes: [String], of element: AXUIElement) -> [AXUIElement?] {
    guard let values = copyRawAttributes(attributes, of: element) else {
        return attributes.map { _ in nil }
    }
    return values.map { value in
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let el = value as! AXUIElement // safe: type ID checked above
        AXUIElementSetMessagingTimeout(el, axMessagingTimeout)
        return el
    }
}

/// Fetches several string attributes in a single AX round-trip. Non-string
/// values (including AX error sentinels for missing attributes) map to nil.
private func copyStringAttributes(_ attributes: [String], of element: AXUIElement) -> [String?] {
    guard let values = copyRawAttributes(attributes, of: element) else {
        return attributes.map { _ in nil }
    }
    return values.map { $0 as? String }
}

/// Single-attribute copy, for the one call site that needs just a role and
/// would gain nothing from batching.
private func copyStringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
    var valueRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success else {
        return nil
    }
    return valueRef as? String
}

// MARK: - Synthetic Cmd+O

/// Simulates pressing Cmd+O (Open) via CGEvent, using the cached key code
/// for "o" in the user's layout. Both events are created before either is
/// posted to avoid stuck modifiers. Returns false if the events could not
/// be created (nothing was posted).
private func postCommandO(virtualKey: CGKeyCode) -> Bool {
    guard let source = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
        return false
    }
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.post(tap: .cgSessionEventTap)
    up.post(tap: .cgSessionEventTap)
    return true
}

/// Finds the virtual key code that produces `character` with the Command
/// key held in the current keyboard layout, the table macOS consults when
/// matching ⌘ key equivalents. The distinction matters for layouts such as
/// "Dvorak - QWERTY ⌘", which type Dvorak but switch to QWERTY positions
/// under ⌘: resolving against the unmodified table there would post ⌘S.
/// Returns nil for layouts that can't produce it. Main thread only, and
/// never from the event tap callback.
private func resolvedKeyCode(for character: UniChar) -> CGKeyCode? {
    guard let inputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
          let rawLayoutData = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
        return nil
    }

    return withExtendedLifetime(inputSource) {
        let layoutData = Unmanaged<CFData>.fromOpaque(rawLayoutData).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layoutData) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())

        for code in 0..<128 {
            var deadKeyState: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                layout,
                UInt16(code),
                UInt16(kUCKeyActionDown),
                UInt32(cmdKey >> 8), // Command held (EventRecord.modifiers >> 8, per UCKeyTranslate)
                keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
            if status == noErr && length == 1 && chars[0] == character {
                return CGKeyCode(code)
            }
        }
        return nil
    }
}
