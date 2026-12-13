<p align="center">
  <img src="docs/icon.png" width="112" alt="Trike icon">
</p>

<h1 align="center">Trike</h1>

<p align="center">
  An unofficial iOS client for the Rex terminal multiplexer, supporting iOS 18 and later.
</p>

<p align="center">
  <b>English</b> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p>
  <img src="docs/screenshots/en/iphone-5.png" width="19%" alt="Discovering Rex servers">
  <img src="docs/screenshots/en/iphone-1.png" width="19%" alt="Hosts, sessions and tabs">
  <img src="docs/screenshots/en/iphone-2.png" width="19%" alt="The terminal with the key bar">
  <img src="docs/screenshots/en/iphone-3.png" width="19%" alt="Voice input">
  <img src="docs/screenshots/en/iphone-4.png" width="19%" alt="A diff in the changes view">
</p>

## Overview

[Rex](https://www.superlogical.com/rex/docs/what-is-rex) keeps terminal sessions running on a Mac. Trike is a client for viewing and operating those sessions from an iPhone or iPad, in particular the coding agents running in them: following their progress, answering their questions and reviewing their changes.

A design principle of Trike is to stay out of the agents' context. It only reads the terminal screen and sends keystrokes; it installs nothing on the Mac or alongside the agents, and it provides them with no skills, tools or additional instructions. The agents are therefore not aware of Trike, and their behaviour does not change because of it.

## Requirements and compatibility

As of December 2026, the official Rex app for iOS requires iOS 26 or later. Trike supports **iOS 18 and later**, so iPhones and iPads that have not been, or cannot be, updated to iOS 26 can also be used with Rex.

Trike also requires:

- a Mac with Rex installed (tested with Rex 1.0, API revision 31; newer versions are expected to work, and reports of problems are welcome);
- a [Tailscale](https://tailscale.com) account.

## Main features

- **Built-in Tailscale**: does not occupy the system VPN, so it works alongside another VPN; after signing in, it discovers your Rex servers.
- **Changes view**: read the git changes an agent has made, on the phone (read-only).
- **Voice input**: recognized on the device; the text goes into the compose box and is sent after you confirm it.
- **Tap a path**: tap a file path in the terminal output to preview the file.
- **Whole split windows on iPad**: a window is shown in the layout it has on the Mac.

Trike also provides a session status overview, a terminal key bar, file browsing and attachments, port forwarding, the clipboard (OSC 52), Siri and Spotlight, and an interface in English, Simplified Chinese, Traditional Chinese, Japanese and Korean (translated with a language model; corrections are welcome).

## Privacy

- The project is open source under the MIT license; everything the app does can be verified in this repository.
- There is no telemetry, analytics or account system, and no data is sent to the developer.
- Trike communicates only with the user's own Rex servers and, to discover them, with the user's own devices on their tailnet. With built-in Tailscale enabled, it also communicates with Tailscale's coordination and relay servers, as any Tailscale device does.
- Log upload in the built-in Tailscale is removed at compile time (`ts_omit_logtail`, `ts_omit_netlog`); nothing is sent to `log.tailscale.com`.
- Speech is recognized on the device; audio does not leave the phone.
- Diagnostics (Settings → Diagnostics) are kept locally, with host names and addresses hidden, and leave the device only if the user shares them.

## Setting up the Mac

1. In the [Tailscale admin console](https://login.tailscale.com/admin/dns), under DNS, turn on **HTTPS Certificates**. This is a one-time setting for the tailnet; afterwards, device names appear in public Certificate Transparency logs.
2. In Rex.app, open **Settings → Server → Tailscale**, turn on **Serve over Tailscale**, keep **Limit access to your Tailscale account** checked, and sign in when asked. A device named like `<mac-name>-rex` then appears in the tailnet.

Optionally, set Rex to open at login (Rex.app → Settings → General) so that the server is available after the Mac restarts.

## Usage

1. Open Trike. The first-run guide describes the two settings above and then signs in to the built-in Tailscale. Use **the same Tailscale account as the Mac**, since Rex admits only its owner by default.
2. Trike looks for Rex on your devices and lists the results. Select your Mac and tap Add.
3. Tap a tab to open it. Type with the keyboard and the key bar, or tap ✎ to open the compose box (multi-line text, dictation and any input method). Hold the microphone button for voice input.
4. The ⋯ menu contains splitting, files, changes, and actions for tabs and sessions.

If the Tailscale app is already in use on the phone, a host can also be added manually (Settings → Add Host) with the address `wss://<mac-name>-rex.<tailnet-name>.ts.net` and the connection set to "System network".

## Building from source

Requirements: Xcode 26.3, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Go (the version in `Tailnet/go/go.mod`) with gomobile (see [`Tailnet/README.md`](Tailnet/README.md)).

```sh
git clone https://github.com/liuchengwucn/trike.git
cd trike
bash Tailnet/build.sh          # builds Tailnet/Tailnet.xcframework (built-in Tailscale; ~120 MB, not committed)
cd App && xcodegen generate    # rerun after adding or removing files
open Trike.xcodeproj
```

Simulator builds need no signing. To install on a device, create `App/Signing.local.xcconfig` (not committed) containing your team ID:

```
DEVELOPMENT_TEAM = ABCDE12345
```

If the bundle ID `com.liuchengwu.trike` is not available to your team, change `PRODUCT_BUNDLE_IDENTIFIER` in `App/project.yml`.

Tests:

- `cd TrikeKit && swift test`: protocol and session logic, also run by CI;
- `cd Tailnet/go && go test ./...`;
- `python3 tools/check-strings.py`: checks every string in every language.

`TrikeKit` also contains `trike-cli`, a command-line tool for testing the protocol against a local Rex on the Mac (through `tools/rex-relay.py`).

The design system is described in [`docs/design.md`](docs/design.md). Bug reports and suggestions are welcome in [Issues](../../issues).

## License

Trike is released under the [MIT](LICENSE) license. It includes open-source code from Ghostty, Tailscale and other projects; their licenses are listed in the app under Settings → Acknowledgements and in [`App/Trike/Licenses/LICENSES.md`](App/Trike/Licenses/LICENSES.md).

Trike is an independent project. It is not affiliated with, endorsed by or sponsored by Superlogical, the developer of Rex. "Rex" is mentioned only to identify the service Trike connects to.
