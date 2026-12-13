# Denoise

A native macOS virtual microphone. It takes your real mic, runs it through a chain of
Audio Unit effects (e.g. Supertone Clear), and exposes the result as the **Denoise Mic**
input device for Zoom, Meet, Discord, OBS, and everything else.

```
real mic ─► Denoise.app (profile's effect chain) ─► hidden "Denoise Mic Feed" ─► "Denoise Mic" ─► your apps
```

## Features

- **Profiles**: each profile saves its effect chain, plugin settings, and on/off state.
  There's always a Default profile. Switch from the menu bar in one click: the new chain
  warms up on live audio alongside the current one, then crossfades in with no gap.
- **Signal-flow editor**: Microphone → effect cards → Denoise Mic. Drag to reorder, ＋ to
  insert anywhere, open each plugin's own UI.
- **Live waveform**: raw mic (grey) vs. what apps hear (mint), with a "compare with raw
  mic" switch.
- **Test**: record 10 s, then play back the processed and original versions.
- **Driver install** from inside the app (admin prompt), plus diagnostics (latency,
  clock drift, dropouts).
- **URL scheme** for hotkeys/Shortcuts/Raycast:
  `denoise://profile?name=Calls`, `denoise://toggle`, `denoise://bypass`.

## Build

Requires macOS 15+ and the Xcode Command Line Tools (full Xcode not needed).

```sh
git clone --recursive <repo-url> denoise   # or: git submodule update --init
cd denoise
scripts/build-app.sh                        # builds the driver + build/Denoise.app (driver bundled inside)
open build/Denoise.app                      # allow mic access, then click "Install driver"
```

Then pick **Denoise Mic** as the microphone in your apps.

The driver can be reinstalled or removed from the Driver pane, or with
`sudo scripts/install-driver.sh` / `sudo scripts/uninstall-driver.sh`.

## Releases

Run **Actions → Release → Run workflow** on GitHub (or `gh workflow run release.yml -f bump=minor`).
Pick a bump (patch/minor/major) from the latest `v*` tag or type an exact version. The workflow
builds on a macOS 26 runner, tags `vX.Y.Z`, and publishes a GitHub Release with `Denoise-X.Y.Z.dmg`.
Tick **dry_run** to only build the DMG as a workflow artifact.

Locally: `VERSION=1.2.3 scripts/build-app.sh && scripts/make-dmg.sh` → `build/Denoise-1.2.3.dmg`.

Installed apps update themselves with [Sparkle](https://sparkle-project.org): each release
publishes a signed `appcast.xml`, and the app checks the latest release daily (General →
Updates, or **Check for Updates…** in the menu bar). Pre-releases aren't offered as updates.

Until a Developer ID is set up, builds are ad-hoc signed: on first launch, right-click the
app → **Open**.

## Layout

| Path | What |
|---|---|
| `app/Sources/Denoise/Pipeline.swift` | Realtime audio: mic AUHAL → AVAudioEngine (manual rendering) → ring buffer → drift-compensating resampler → virtual device |
| `app/Sources/Denoise/AppModel.swift` | App state, profiles, plugin pool, persistence |
| `app/Sources/Denoise/Views.swift` | SwiftUI: settings window, signal flow, menu bar panel |
| `app/Sources/Denoise/DriverInstaller.swift` | Installs the bundled driver with an admin prompt |
| `design/render-icon.swift` | Draws the app icon (rendered at build time) |
| `scripts/` | Build/install scripts |
| `vendor/BlackHole` | Driver source (submodule), built with custom device names |

## Notes

- Profiles live in `~/Library/Application Support/Denoise/profiles.plist`.
- Effects must support mono (Clear does). Only Audio Units are hosted, not VST3.
- Clear's default settings pass audio through unchanged: turn Ambience and Voice Reverb
  down in its window.
- Clear adds ~110 ms of latency; the total is shown in the app.
- `build-app.sh` stamps the real SDK version on the binary. SwiftPM otherwise records the
  deployment target, which makes macOS run the app with the old visual style.

## License

MIT for the app and scripts; see [LICENSE](LICENSE) and [NOTICE](NOTICE). The bundled audio driver is built from
[BlackHole](https://github.com/ExistentialAudio/BlackHole) and is GPL-3.0.
