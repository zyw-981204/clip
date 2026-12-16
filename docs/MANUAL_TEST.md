# Manual Smoke Test Checklist

Run through these checks before cutting a release. Every box represents an observed end-to-end interaction.

## Core Clipboard & Panel

- [ ] Clean install → first-run onboarding → Accessibility grant auto-advances
- [ ] Revoke Accessibility → permission indicator alerts → recovery flow works
- [ ] Global hotkey opens floating panel near cursor promptly
- [ ] Copy text in Safari → entry appears in panel
- [ ] Copy secret from password manager (`Concealed` marker) → entry does **not** appear
- [ ] Add an app to the bundle-ID blacklist → existing entries remain; new copies are ignored
- [ ] `↑` / `↓` + `Return` pastes into Safari address bar
- [ ] `⌘1`–`⌘9` pastes directly by slot
- [ ] `⌘P` toggles pin status
- [ ] `⌘D` on a pinned entry prompts for confirmation before deleting
- [ ] Switching to another app automatically dismisses the panel
- [ ] System sleep → wake resumes polling cleanly
- [ ] Screen lock → unlock resumes polling cleanly
- [ ] Double-clicking `Clip.app` while running does not launch a second instance
- [ ] Copying large text (>256 KB, <5 MB) keeps UI responsive and marks the entry truncated
- [ ] Image preview opens, closes with `Space` / `Esc` or window close button, and reopens cleanly
- [ ] Self-paste does not create duplicate echo entries; failed image read never clears the system pasteboard

## Self-Hosted Encrypted Sync (Optional)

Requires two Macs (A and B) pointed at the same self-hosted sync endpoint using synthetic test data:

- [ ] Configure server HTTPS URL, access token, and sync password on Mac A → connects and displays sync toggle and pending count
- [ ] Join the same profile on Mac B with the same password; entering a wrong password does not overwrite existing credentials, master key, or cursor
- [ ] Copy text on Mac A → visible on Mac B within one poll cycle; duplicate copies do not create duplicate rows
- [ ] 1 MiB image syncs to Mac B and remains available offline for preview, copy, and paste
- [ ] 3 MiB image remains local-only and is not uploaded
- [ ] Normal delete propagates to Mac B; deleting a pinned entry still prompts for confirmation
- [ ] `⌘N` marks an entry local-only on Mac A (kept locally, removed on Mac B); pinning or restarting does not re-upload it
- [ ] Explicit restore re-shares the entry; concurrent remote deletion surfaces a conflict rather than silently resurrecting
- [ ] Disabling sync stops network requests while preserving queued delete intents; newly copied items require explicit backfill after re-enabling
- [ ] Offline edits, app restart, and network recovery flush pending outbox entries cleanly
- [ ] Clearing local history does not delete remote copies on other devices
