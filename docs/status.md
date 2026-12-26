# Status

Updated on 2026-12-26. Version 0.2, in daily use on one Mac. The source is public; there is no ready-made download.

**Waiting for:** nothing. The work asked for so far is finished.

## Not tested in real use

- [ ] The real OBS. Only a simulated server was used, in the tests and by hand
- [ ] Spotify: next, previous and starting a playlist. Play/pause, shuffle and repeat worked
- [ ] The button that mutes you on Discord, with Discord in a language other than Portuguese
- [ ] "Open Window…" in the menu bar menu. It runs the same code as opening the app again, which was tested
- [ ] Opening at login, after a restart
- [ ] Intel Macs, and using the device on macOS 14, 15 or 26. GitHub only builds the app and runs the tests on 15 and 26

## Open decisions

- **Ready-made download.** `./build.sh --zip` makes one for Apple Silicon and Intel, without a certificate, so macOS blocks it on the first opening. Notarizing avoids that, but needs a paid Apple account, shows the name of its owner, and needs the hardened runtime, which was never tried with this app.

## Done

- Knobs, buttons, screen, pages, profiles, brightness, microphone bar, Discord, Spotify, crossfader and OBS, as listed in the README
- Closing the window leaves the app in the menu bar only, with the device working. Opening it again brings the window back
- Changing the sound output, including Bluetooth headsets turned off and on: the apps get their sound back in about half a second, and their volumes are kept
- Sleep and wake: on 2026-12-26 the Mac slept with the app open, and the sound and the device came back by themselves
- Tests: 53, about 17% of the lines. They cover the screen commands, the device reports, saved settings, volume and mute rules, and OBS. Twelve bugs added on purpose were all caught. GitHub runs them on every push, after the push, so a failure warns but does not block
- `build.sh` always prefers the Apple Development certificate, so a second certificate on the Mac does not reset the permissions

## Decisions

| Subject | Decision |
|---|---|
| Language | App, code and commits in English |
| Generic | Nothing about one person's devices or settings, in code or docs |
| Not included | Twitch, Discord member volumes and voice effects |
| Microphone | 100% on the knob is the normal level, not a boost |
| Window | ⌘W leaves the Dock, ⌘Q quits and turns the device off |
| Branches | Only `main` stays; merged branches are deleted |

## Learned

- A build signed with a certificate carries its owner's name, and an Apple Development one also the e-mail. That is why `--zip` signs without one.
- While the app is closed, every other app plays at full volume. Lower the Mac's volume before reinstalling.
- Two copies of the app fight over the USB device. Close the installed one before running a test build.
- Discord's process has no usable ID in `NSRunningApplication`; look for it by name.
- SwiftUI never builds an empty `Commands`, so it can't be used to keep `openWindow`. The menu bar icon is always there, and keeps it.
- New settings must be optional, or older settings files stop loading.
- Older Swift versions give up on long expressions that the newest one accepts. Only GitHub shows that.
