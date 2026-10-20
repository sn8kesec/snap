# Snap

Snap is a small, local-only macOS menu bar utility for capturing pentest evidence. It captures a selected region, asks for a short evidence name, and appends your configured engagement/date/time suffix automatically.

## Build and install

Requires macOS 13 or later and Apple's Command Line Tools.

```bash
xcode-select --install   # only if swiftc is not already installed
chmod +x build.sh
./build.sh
ditto Snap.app /Applications/Snap.app
open /Applications/Snap.app
```

On the first capture, macOS asks for Screen Recording permission. Snap does not need Automation, Accessibility, network, microphone, or camera access. If macOS asks you to restart the app after granting access, quit and reopen it.

Rebuilding an ad-hoc signed app can make macOS treat it as a new app for privacy permissions. For a stable local signature, create a Code Signing certificate in Keychain Access and build with:

```bash
SIGN_ID="Snap Local Signing" ./build.sh
```

## Use

Click the viewfinder in the menu bar, then:

- **Capture Region** — drag over the area to capture; press Escape to cancel.
- **⌘⇧S** — starts Capture Region globally while Snap is running, without Accessibility or Input Monitoring permission. This overrides the usual Save As shortcut in other apps.
- **Set Engagement…** — changes the current engagement and keeps `~/.current_engagement` compatible with the earlier shell workflow.
- **Choose Evidence Folder…** — sets a custom destination for the current engagement. The default is `~/engagements/<engagement>/evidence`.
- **Settings…** — changes the suffix appended after the name you enter and whether saved captures open in Preview. Available suffix tokens are `{engagement}`, `{date}`, `{time}`, and `{timestamp}`. Date and 24-hour time are rendered in UTC; `Z` marks UTC.
- **Open Evidence Folder** — opens the active engagement's destination in Finder.

After each capture, enter a name such as `login-bypass`. With the default suffix, Snap saves it directly to the current evidence folder as `login-bypass_acme_2026-09-16_203045Z.png`. Existing files are never overwritten; Snap adds `-2`, `-3`, and so on when needed.

All settings remain on the Mac in standard user defaults. Snap makes no network requests. For sensitive evidence, use opaque boxes rather than blur or pixelation when redacting in Preview or another editor.
