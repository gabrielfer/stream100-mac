# Status

Updated on 2027-01-01. Version 0.2, in daily use on one Mac. The source is public.

**Waiting for:** nothing. The work asked for so far is finished.

## Not tested in real use

- [ ] The real OBS. Only a simulated server was used, in the tests and by hand
- [ ] The button that mutes you on Discord, with Discord in a language other than Portuguese
- [ ] Opening at login, after a restart
- [ ] VoiceOver itself. What it reads was checked: every control has its own name, and the copy of the screen also tells the volume, what is muted and what is selected
- [ ] Intel Macs, and using the device on macOS 14, 15 or 26. GitHub only builds the app and runs the tests, on Intel Macs with 15 and 26

## Done

- Knobs, buttons, screen, pages, profiles, brightness, microphone bar, Discord, Spotify, crossfader and OBS, as listed in the README
- Closing the window leaves the app in the menu bar only, with the device working. Opening it again, or "Open Window…" in the menu bar menu, brings the window back
- The main window works from the keyboard, with a visible outline, in light and dark. So does the Settings window, checked in dark, with Keyboard navigation on in macOS
- Spotify: every action, including next, previous and starting a playlist, with the real app
- Picking a control never replaces a knob or button that was not selected
- Changing the sound output, including Bluetooth headsets turned off and on: the apps get their sound back in about half a second, and their volumes are kept
- Sleep and wake: on 2026-12-26 the Mac slept with the app open, and the sound and the device came back by themselves
- Tests: 258. They go through about 91% of the whole app, windows and USB included (goal: 90%, measured by `./coverage.sh`). The rest is mostly orders to macOS that only the real thing can answer for. Of the 99 bugs added on purpose, 97 were caught: one of the other two changes nothing a person could notice, and the other (the app taking itself for the app in front) cannot happen inside the tests. GitHub runs them on every push, after the push, so a failure warns but does not block
- Fixed on 2027-01-01, found by the tests: a shortcut with Home, End, Page Up, Page Down, Forward Delete or Enter was saved without a name; when macOS refused to leave a Bluetooth microphone, the app showed the wrong microphone for half a second; the warning that Spotify may not be controlled only showed up when something else changed
- Fixed on 2026-12-31, found by the tests: if Discord's button came back unmuted while the microphone was muted in its place, the app asked Discord again without end and closed
- With the Mac locked, the search for Discord's button no longer goes around in circles, which only wasted energy
- `build.sh` always prefers the Apple Development certificate, so a second certificate on the Mac does not reset the permissions

## Decisions

| Subject | Decision |
|---|---|
| Download | None. Whoever wants the app builds it from the source |
| Language | App, code and commits in English |
| Generic | Nothing about one person's devices or settings, in code or docs |
| Not included | Twitch, Discord member volumes and voice effects |
| Microphone | 100% on the knob is the normal level, not a boost |
| Look | Neutral grays, system font and one purple accent, in light and dark |
| Window | ⌘W leaves the Dock, ⌘Q quits and turns the device off |
| GitHub | Tests run on its Intel Macs, and not when only documents change. The Apple Silicon ones are sometimes all taken, and after 15 minutes of waiting GitHub reports a failure without running anything. Run `./coverage.sh` on an Apple Silicon Mac before publishing |
| Branches | Only `main` stays; merged branches are deleted |

## Learned

- A build signed with a certificate carries its owner's name, and an Apple Development one also the e-mail. That is why `--zip` signs without one.
- While the app is closed, every other app plays at full volume. Lower the Mac's volume before reinstalling.
- Two copies of the app fight over the USB device. Close the installed one before running a test build.
- Discord's process has no usable ID in `NSRunningApplication`; look for it by name.
- SwiftUI never builds an empty `Commands`, so it can't be used to keep `openWindow`. The menu bar icon is always there, and keeps it.
- New settings must be optional, or older settings files stop loading.
- A test that fails once in a hundred runs is a wrong test. Run them many times at once, on a busy Mac, before publishing.
- A test waits for what should happen, never for an amount of time: GitHub's Macs are several times slower. `taskpolicy -b xcrun xctest <bundle>`, a few at once, shows here what would fail there.
- On a virtual Mac, asking macOS for an app's icon may never return. The tests draw their own.
- Older Swift versions give up on long expressions that the newest one accepts. Only GitHub shows that.
