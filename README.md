# Glance

A free, native macOS app that reminds you to take screen breaks. Built with SwiftUI — no Electron, no subscriptions, no telemetry.

Glance lives in your menu bar and gently nudges you to look away from your screen every 20 minutes, following the [20-20-20 rule](https://www.aoa.org/AOA/Images/Patients/Eye%20Conditions/20-20-20-rule.pdf) recommended by eye care professionals.

## Install

### Homebrew

```bash
brew trust adikondepudi/tap
brew install --cask adikondepudi/tap/glance
```

Newer versions of Homebrew only install from taps you trust, hence the first line.

### Direct download

1. Download **Glance-X.Y.Z.dmg** (X.Y.Z is the version) from the latest release's Assets on [Releases](../../releases/latest)
2. Open the DMG and drag Glance to your Applications folder
3. Launch Glance from Applications

Glance is code-signed and notarized by Apple, so it opens without any security warnings.

Glance runs as a menu bar app — look for the icon in the top-right of your screen. There's no dock icon by design.

## Features

**Breaks** — Configurable short breaks (default: every 20 min) and optional long breaks after every N short breaks. Full-screen overlay covers all monitors with a calming background. Pre-break notification gives you a heads-up with options to postpone, skip, or start early.

**Smart Pause** — Automatically pauses when your camera is in use (meetings, video calls), during video playback, screen recording, fullscreen gaming, and any apps you specify. Optionally holds breaks during busy calendar events (starting one early rather than right before a meeting). Configurable cooldown after activities end.

**Schedule** — Set active days and hours so you're only reminded during work time. Idle detection resets the timer when you step away, close your laptop lid, or lock your screen.

**Stats** — Track breaks taken, screen time, and screen score. Activity timeline shows your day at a glance — working, breaks, and idle periods.

**Movement Breaks** — Turn long breaks into a chance to get up and move, with prompts to walk, stretch, or refill your water. Verifies you actually stepped away using input idle time — no camera, no tracking, entirely on-device.

**Wellness** — Optional blink and posture reminders via macOS notifications, plus up to five custom reminders (drink water, stretch, breathe, stand up, or your own). They wait while you're paused or on a break.

**Customization** — Choose break backgrounds (gradients, solid colors, custom images), sounds, custom messages, and skip difficulty (casual, balanced, or hardcore). Option to lock screen on break, delay breaks while typing, or keep the break screen up until you choose Back to work.

**Automations** — Run AppleScripts or shell commands when breaks start or end. Pause music, change Slack status, enable Do Not Disturb — whatever you want.

**Focus Sync** — Optionally sync breaks to an iOS/macOS Focus mode via Shortcuts, so every Apple device you own reflects break state. See [Sync breaks to your other devices](#sync-breaks-to-your-other-devices-focus) below.

**Mac Sync** — Optionally sync with your other Macs running glance on the same local network: see their countdowns, and take breaks together. A break that starts on one Mac shows on the others, and skipping it on any Mac ends it everywhere. Pair each Mac once by comparing a 6-digit code. Your breaks and timers go only to paired Macs, encrypted. While sync is on, devices on the same network can see this Mac's name, its Glance version and a random ID, so your Macs can find each other. Works over Wi-Fi, Ethernet or Thunderbolt Bridge, and reconnects on its own after sleep or a network change. Off by default; sync stays on your local network.

**Keyboard Shortcuts** — `Cmd+Shift+B` to start a break, `Cmd+Shift+P` to pause/resume.

**Updates** — Installs updates on its own when you step away or the next time Glance starts, never during a break, or in one click from the menu. Only installs updates signed by the Glance developer.

**Lightweight** — About 20 MB of memory and under 0.1% of one CPU core while idle (measured on an M1 Pro, macOS 27).

**Languages** — English, Spanish, French, German, Portuguese (Brazil), Japanese and Simplified Chinese. Glance follows your Mac's language (or pick one per app in System Settings → General → Language & Region).

## Sync breaks to your other devices (Focus)

There's no public API for an app to turn Focus on or off directly, so Glance bridges through the Shortcuts app instead. Glance sends the signal ("a break just started/ended"); each device decides what to do with it.

1. Open the **Shortcuts** app and create two shortcuts:
   - **Glance Break Started** — add the **Set Focus** action, set it to turn a Focus **on** (a custom "Break" Focus works well) **until turned off**.
   - **Glance Break Ended** — add **Set Focus**, set it to turn that same Focus **off**.
2. In Glance, open **Settings → General → Focus Sync**, turn on **Sync breaks to a Focus**, and confirm the shortcut names match (defaults are "Glance Break Started" / "Glance Break Ended"). Glance shows a green check next to each name once it finds it in Shortcuts.
3. Use the **Test** button to run the start shortcut, then the end shortcut a few seconds later, so you can confirm the Focus actually toggles before relying on it.

Since Focus state syncs across your Apple devices via iCloud, every signed-in device now knows when you're on a break. From there it's up to you — add per-device **Personal Automations** in Shortcuts that react to the Focus turning on or off, for example:

- **iPhone**: show a calm lock screen, or silence notifications
- **iPad**: open a stretch or breathing app
- **Mac**: pause music, or set a break-themed desktop

Glance never sets Focus directly and never blocks anything on this working — if the shortcut is missing or `shortcuts run` fails, Glance logs it and moves on with the break as normal.

## Updating

Glance asks GitHub for the latest release when it starts and every six hours. Checking for and downloading updates is the only time Glance connects to the internet. When a new version is out, the Glance menu shows it with an **Update** button: one click downloads the update, installs it and reopens Glance. Your settings and stats are kept.

Glance also downloads new versions in the background and installs them when you step away from your Mac, never during a break. If you quit Glance before then, it installs the update the next time it starts. If a new version doesn't start properly, Glance puts the previous one back. To install updates only when you click **Update**, turn off **Install updates automatically** in Settings → General.

Glance only installs an update signed by the Glance developer. A copy that can't update itself, such as one you built yourself or one in a folder you can't write to, opens the release page instead so you can download the new version.

If you installed with Homebrew, you can also update with `brew upgrade --cask adikondepudi/tap/glance`.

## Requirements

macOS 14.0 or later.

## Building from Source

```bash
# Install XcodeGen (first time only)
brew install xcodegen

# Generate Xcode project and build
xcodegen generate
./build.sh
```

To create a DMG for local testing:

```bash
# Optional: brew install create-dmg (for a nicer DMG layout)
./release.sh --no-upload
```

Requires Xcode 15+ with command line tools.

## Permissions

Glance may ask for:

- **Accessibility** — Idle detection and global keyboard shortcuts
- **Notifications** — Wellness reminders (blink, posture, custom)
- **Automation** — Running AppleScripts (only if you use automations)
- **Calendars** — Calendar-aware breaks (only if you turn them on; Glance reads just event times and availability, on your Mac)
- **Local Network** — Mac Sync (only if you turn it on), to find and talk to your other Macs

The app checks whether your camera is in use to detect meetings, but does not access the camera feed itself.

## Translations

The translations haven't been reviewed by native speakers yet. If something reads awkwardly or is wrong in your language, please open a pull request — edit `glance/Localizable.xcstrings` (or `glance/InfoPlist.xcstrings` for permission prompts) in Xcode's String Catalog editor or as JSON. New languages are welcome too.

## License

MIT
