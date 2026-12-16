## Installation

Download `Clip-<version>.zip` below and extract `Clip.app`.

Because GitHub release artifacts are ad-hoc signed and not notarized, macOS Gatekeeper will block launching on first double-click. Clear the quarantine attribute before opening:

```bash
xattr -dr com.apple.quarantine /Applications/Clip.app
open /Applications/Clip.app
```

## First-Run Setup

1. Follow the onboarding window to enable **Clip** under `System Settings → Privacy & Security → Accessibility`. Without Accessibility permission, selecting an item still copies it to the system pasteboard, but automatic `⌘V` pasting is disabled.
2. The default global hotkey is `⌃⌥⌘V` (customizable in `Preferences → Hotkey`).

## Known Limitations

- **Ad-hoc signing**: Upgrading to a new release changes the binary `cdhash`, so macOS TCC requires re-enabling Accessibility permission after updates.
- **Not notarized**: Running `xattr -dr com.apple.quarantine` is required once after download.
