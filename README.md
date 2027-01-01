# Stream 100 for macOS

An unofficial Mac app for the **Hercules Stream 100** audio controller. The official software only runs on Windows; this one makes the knobs, buttons and screen work on a Mac.

![The app window, with a live copy of the device screen](docs/screenshot.png)

> This project is not affiliated with, endorsed by or supported by Hercules or Guillemot Corporation. It does not contain any of their software. Use it at your own risk.

## What it does

- **Knobs:** system volume, microphone, one or more apps, the app in front, all other apps, or an OBS source. Press a knob to mute it.
- **Buttons:** mute (microphone, one channel, system, everything), mute yourself on Discord, hold to mute, hold to talk, solo a channel, play/pause and tracks, pages and profiles, keyboard shortcuts, open an app, file or website, turn off the screen, and OBS actions.
- **Spotify:** play/pause, next, previous, shuffle, repeat, or start a playlist, with the Spotify app on this Mac. No login.
- **Crossfader:** one knob between two apps. Turning it one way lowers the other app; pressing it goes back to the middle.
- **Discord microphone warning:** Discord sometimes keeps listening to an old microphone while its menu shows the right one. When Discord listens to a microphone other than the Mac’s main one, the microphone knob shows “Not on Discord”, because it does not control what Discord hears.
- **Screen:** icons, names, volume and live sound level for each knob, with your own colors, icons and background.
- **Microphone bar:** follows the Mac's main microphone. While any app is using a microphone, the bar rises and the icon turns green when you speak, even if you are muted on Discord.
- **Pages and profiles:** as many layouts as you want.
- **Brightness:** saved, and applied every time the app or the device starts.

## Requirements

- A Hercules Stream 100 (USB `06f8:e053`)
- macOS 14.4 or later
- Xcode 16 or later, to build it

It has been used on one Apple Silicon Mac with macOS 27. GitHub also builds it and runs the tests on Intel Macs with macOS 15 and 26, without the device. Nobody has used it with the device on an Intel Mac yet.

## Install

There is no ready-made download, so you build it yourself:

```bash
git clone https://github.com/gabrielfer/stream100-mac.git
cd stream100-mac
./build.sh --install
open "/Applications/Stream 100.app"
```

No driver is needed. If you have an Apple Development certificate, the script uses it and macOS remembers the permissions between builds. Without one, macOS may ask for them again after each build.

## How to use

The middle of the window is a live copy of the device screen: four knobs on top, four buttons below.

1. Click a knob or a button on that copy to select it.
2. Click a control in the list on the left to use it there, or drag it to a knob or button of your choice. Knob controls only go on knobs, and button controls on buttons.
3. Adjust it on the right: which apps it controls, name, color, icon. Changes are saved as you make them.

If the control is of the other kind, for example a knob control while a button is selected, it goes to the first empty place. When there is none, the app only beeps: nothing you did not select is replaced.

**Keyboard:** Tab moves between the parts of the window, the arrow keys pick a knob, a button or a control in the list, and Return uses the picked control. To reach every button and slider with Tab, turn on Keyboard navigation in System Settings > Keyboard.

**Settings (⌘,):** brightness and dimming when idle, turning the screen off when the Mac is locked, bar style, knob sensitivity, microphone options, opening at login, and the OBS connection.

**Closing:** ⌘W closes the window and takes the app out of the Dock, but the device keeps working. To get the window back, open the app again, from Spotlight for example, or use its menu bar icon. ⌘Q quits the app and turns the device off.

## Permissions

macOS asks for these when they are needed. Each one is optional, and only the feature next to it stops working without it.

| Permission | Used for |
| --- | --- |
| System audio recording | Changing the volume of each app |
| Microphone | The microphone level bar |
| Accessibility | Muting yourself on Discord, and keyboard shortcuts |
| Automation (Spotify) | The Spotify buttons |

## Privacy

The app has no analytics and no account. Sound is processed in memory and never recorded or sent. The only network connection it makes is to OBS, if you turn that on. The OBS password is kept in the macOS Keychain, and your settings are in `~/Library/Application Support/Stream100`.

## Known limits

- **Less tested:** OBS, only against a simulated OBS server. The button that mutes you on Discord has only been used with Discord in Portuguese.
- **Discord:** if something in Discord covers its mute button, the app sends Discord's own shortcut (⌘⇧M) and also mutes the microphone Discord is using, because it can't confirm the result. If you quit Stream 100 in that state, the microphone stays muted; open it again and press the button.
- **Bluetooth headsets:** if the headset's own microphone is the Mac's main one, macOS switches it to call mode whenever an app listens to it, and all sound gets worse or cuts for a moment. macOS also picks that microphone by itself every time the headset connects. Turn on **Settings > Never use a Bluetooth microphone** and Stream 100 goes back to the last microphone you used.
- **Volume above 100%** is not available for apps.
- **Not included** from the Windows software: Twitch, Streamlabs, Philips Hue, Discord member volumes, voice effects, and liking a song on Spotify.
- When the app closes, every app goes back to its own full volume.

## How it works

- `Sources/CStream100`: USB transport in C. Knobs and buttons arrive on an interrupt endpoint; the screen is fed by an isochronous endpoint, 50 frames per second, and goes dark if the frames stop.
- `Sources/Stream100Kit`: the screen commands (icons, labels, bars, background, brightness).
- `Sources/Stream100App`: the app itself. The volume of each app uses Core Audio process taps. What decides is kept apart from what only passes orders to macOS (`CoreAudio.swift`, `SystemActions.swift`, `DiscordWindow.swift`, `SpotifyApp.swift`), so the tests can check every decision.
- `Tests`: the tests, with a stand-in for everything outside the app: the USB device (`Tests/FakeUSB`), the Mac's sound, Discord, Spotify and OBS.
- `Sources/s100test`: a small command-line test for the device (`swift run s100test`).
- `make-icon.swift`: draws the app icon. The command to run it is in the file.

The app also uses two private macOS frameworks, for media keys and for checking the audio permission, so it can't go on the App Store and a future macOS update may break those parts.

## Tests

`swift test` checks the whole app, on a Mac, a device, a Discord, a Spotify and an OBS that exist only in the tests: what each knob and button does, down to the bytes that leave through USB, and every window. A small robot opens the windows out of sight and uses them as a person would, by the names a screen reader gets. It needs Xcode, changes no sound, listens to no microphone, shows nothing on the screen and never opens your settings.

`./coverage.sh` runs the same tests and measures them. The goal is **90% of the regions** (each side of a decision) of the whole app, with no file left out. What no test goes through is mostly what only the real thing can answer for: opening the device, creating a process tap, pressing a media key, reading the Keychain. `./coverage.sh --missing` lists it. GitHub runs it on every push and fails below the goal. Only `s100test` is not measured, because it is a test itself.

The real sound, Discord, Spotify and device are still tested by hand. [docs/status.md](docs/status.md) lists what is done and what is left.

## Credits

[OpenStream100](https://github.com/AnaheimTulley/OpenStream100), another open project for this device, helped confirm one of the screen layout commands.

## License

[MIT](LICENSE). Hercules and Stream 100 are trademarks of their owner. Other names and icons in the screenshot belong to their owners.
