# PresNewton

**Press Return to open files in Finder, the way every other OS does it.**

By default, pressing <kbd>Return</kbd> on a selected file in macOS Finder renames it instead of opening it. PresNewton is a tiny menu bar app that fixes that: while it's running, <kbd>Return</kbd> opens the selection, exactly as if you'd pressed <kbd>⌘O</kbd>.

A play on Brian Kendall's classic [PresButan](https://briankendall.net/presButan/index.htm), rebuilt for modern macOS.

## How it works

PresNewton installs a CGEvent tap (which is why it needs the Accessibility permission) and watches for <kbd>Return</kbd>/<kbd>Enter</kbd> presses while Finder is frontmost. When you press Return on a selection, it swallows the keystroke and sends Finder <kbd>⌘O</kbd> instead.

It stays out of the way when Return has a real job to do:

- Renaming a file, or typing in the search box or "Go to Folder"? Return still confirms your text.
- A dialog or sheet is up (say, the Empty Trash confirmation)? Return still activates the default button.
- Holding <kbd>⌘</kbd>/<kbd>⌥</kbd>/<kbd>⌃</kbd>/<kbd>⇧</kbd>? The shortcut passes through untouched.
- Non-QWERTY layout (Dvorak, Colemak, AZERTY, …)? The synthesized shortcut is resolved against your active layout.

Nothing is sent anywhere, and keystrokes are never recorded or stored. For each key event the tap reads only the key code; for Return and Enter it also reads the modifier and autorepeat flags, which is enough to recognize an unmodified press. It acts only when Finder is frontmost and holds keyboard focus (if the accessibility server can't say within 100 ms, frontmost is enough), and only after asking Finder's accessibility tree whether a text field, menu, or dialog should receive the keystroke instead.

## Features

- Menu bar toggle to enable or disable on the fly
- Launch at Login
- "Fix Clipboard" utility that restarts the macOS pasteboard service (`pboard`) if copy/paste ever gets stuck
- No Dock icon, no windows, negligible resource usage

## Requirements

- macOS 13 (Ventura) or later

## Install

Build from source with Xcode 15 or later:

```sh
git clone https://github.com/FuelFoundry/PresNewton.git
cd PresNewton
open PresNewton.xcodeproj   # then build & run (⌘R)
```

On first launch, macOS will prompt you to grant the Accessibility permission: **System Settings → Privacy & Security → Accessibility → enable PresNewton**.

If you previously had an older build of PresNewton enabled, remove the old entry first (select it and click the − button), then re-add the new one.

## Credits

Inspired by [PresButan](https://briankendall.net/presButan/index.htm) by Brian Kendall. The menu bar glyph is ᚹ, the rune *wynn*, which stood for the W sound in Old English until the letter W replaced it. Fittingly, its name means joy.

## License

[MIT](LICENSE)
