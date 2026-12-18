# Ledge

Your notch, but useful. A free, lightweight Mac app that turns the MacBook notch into a live island: music, your calendar, a focus timer, device batteries, notes, a file tray and more.

**[Download the latest release](https://github.com/atharvam2007/ledge/releases/latest)** · [Website](https://atharvam2007.github.io/ledge/) · [Privacy](https://atharvam2007.github.io/ledge/privacy.html)

## Install

1. Download `Ledge-<version>.dmg` from Releases, open it, and drag Ledge into Applications.
2. Open Ledge. If macOS says it can't check the app, click **Done**.
3. Open **System Settings → Privacy & Security**, scroll down, click **Open Anyway** next to Ledge, and confirm. Only needed once.
4. Turn on **Accessibility** for Ledge when asked (on macOS 27: *Privacy & Security → Device Control and Data Access*). This lets Ledge see how wide the menu bar is, so the island never covers menus or icons.

Optional: Bluetooth (device batteries), Camera (mirror tab), Google Calendar (Settings → Add account, read-only).

Requires macOS 14 or later on Apple silicon.

## Features

- **Now playing**: album art and live bars beside the notch; hover for controls.
- **Calendar**: next event, day view, one-click Zoom joins. Google Calendar or the Mac's Calendar app.
- **Focus timer**, **notes**, **file tray**, **clipboard history**, **camera mirror**.
- **System**: AirPods and device battery, charging, volume and brightness bars, mic and camera in use.
- **Claude Code alerts** (optional): know when a session finishes or needs you.
- Adapts to every app's menu bar and to external displays. Near-zero CPU when idle.

## Build from source

Needs the Xcode command line tools (`xcode-select --install`).

```bash
bash scripts/build.sh           # build/Ledge.app
bash scripts/build.sh --install  # also replace /Applications/Ledge.app and relaunch
bash scripts/make-dmg.sh        # build/Ledge-<version>.dmg
```

Google Calendar needs an OAuth client. Release builds include the project's own; for your own build, create a **Desktop app** OAuth client in Google Cloud and save it as `Config/GoogleClient.plist` with keys `ClientID` and `ClientSecret` (this file is git-ignored).

## Privacy

Ledge runs entirely on your Mac: no servers, no analytics. Calendar data goes only between your Mac and Google. See the [privacy policy](docs/privacy.html).
