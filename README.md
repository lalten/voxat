# Voxat

**Your plugins, on your mic, in every app.**

Voxat is a plugin rack for your microphone on macOS. It runs your real mic through a chain
of the Audio Unit effects you already own (Supertone Clear, an EQ, a compressor, anything)
and exposes the result as the **Voxat Mic** input device for Zoom, Meet, Discord, OBS, and
everything else. Use it for noise removal, a broadcast voice, or both, with profiles to
switch between them.

*Voxat* is "vox" with the Arabic plural ending *-āt*: voices.

```
real mic ─► Voxat.app (profile's effect chain) ─► hidden "Voxat Mic Feed" ─► "Voxat Mic" ─► your apps
```

## Features

- **Built-in noise removal**, no plugins needed: the *Noise Removal* effect is
  [DeepFilterNet](https://github.com/Rikorose/DeepFilterNet), an open-source speech
  enhancement model by Hendrik Schröter et al. It removes fans, keyboards, traffic and room
  noise at full 48 kHz quality, adds ~40 ms of latency and uses ~2.5% of a core. A Strength
  slider keeps some room sound if you want it. It's the default when Supertone Clear isn't installed.
- **Guided setup**: first launch walks through mic access, the driver, a live "say something"
  check, and picking Voxat Mic in your apps. Each step ticks itself off as it happens.
- **Mic only when needed**: Voxat opens your microphone only while an app is using Voxat
  Mic (or Voxat's own window is showing), so macOS doesn't show it as recording all day.
  Waking up takes about 0.1 s.
- **Profiles**: each profile saves its effect chain, plugin settings, and on/off state.
  There's always a Default profile. Switch from the menu bar in one click: the new chain
  warms up on live audio alongside the current one, then crossfades in with no gap.
- **Signal-flow editor**: Microphone → effect cards → Voxat Mic. Drag to reorder, ＋ to
  insert anywhere, open each plugin's own UI.
- **Live waveform**: raw mic (grey) vs. what apps hear (mint), with a "compare with raw
  mic" switch.
- **Menu bar status at a glance**: a flat line when off, a still wave when ready, a mint
  wave that moves with your voice when an app is listening, and an orange badge if an app
  records from another mic (or listens while Voxat is off). The panel lists which apps are
  using Voxat Mic right now.
- **Test with an audio diff**: record 10 s and see both takes on one timeline (mint =
  kept, coral = removed), with how much the background dropped and whether your voice
  changed. Play with an instant, in-sync A/B switch between processed and original.
- **Driver install** from inside the app (admin prompt), plus diagnostics (latency,
  clock drift, dropouts).
- **URL scheme** for hotkeys/Shortcuts/Raycast:
  `voxat://profile?name=Calls`, `voxat://toggle`, `voxat://menu`, `voxat://bypass`.

## Build

Requires macOS 15+ and the Xcode Command Line Tools (full Xcode not needed).

```sh
git clone --recursive <repo-url> voxat   # or: git submodule update --init
cd voxat
scripts/build-app.sh                        # builds the driver + build/Voxat.app (driver bundled inside)
open build/Voxat.app                      # allow mic access, then click "Install driver"
```

Then pick **Voxat Mic** as the microphone in your apps.

The driver can be reinstalled or removed from the Driver pane, or with
`sudo scripts/install-driver.sh` / `sudo scripts/uninstall-driver.sh`.

## Releases

Run **Actions → Release → Run workflow** on GitHub (or `gh workflow run release.yml -f bump=minor`).
Pick a bump (patch/minor/major) from the latest `v*` tag or type an exact version. The workflow
builds on a macOS 26 runner, tags `vX.Y.Z`, and publishes a GitHub Release with `Voxat-X.Y.Z.dmg`.
Tick **dry_run** to only build the DMG as a workflow artifact.

Locally: `VERSION=1.2.3 scripts/build-app.sh && scripts/make-dmg.sh` → `build/Voxat-1.2.3.dmg`.

Installed apps update themselves with [Sparkle](https://sparkle-project.org): each release
publishes a signed `appcast.xml`, and the app checks the latest release daily (General →
Updates, or **Check for Updates…** in the menu bar). Pre-releases aren't offered as updates.

Until a Developer ID is set up, builds are ad-hoc signed: on first launch, right-click the
app → **Open**.

## Layout

| Path | What |
|---|---|
| `app/Sources/Voxat/Pipeline.swift` | Realtime audio: mic AUHAL → AVAudioEngine (manual rendering) → ring buffer → drift-compensating resampler → virtual device |
| `app/Sources/Voxat/AppModel.swift` | App state, profiles, plugin pool, persistence |
| `app/Sources/Voxat/Views.swift` | SwiftUI: settings window, signal flow, menu bar panel |
| `app/Sources/Voxat/DriverInstaller.swift` | Installs the bundled driver with an admin prompt |
| `design/render-icon.swift` | Draws the app icon (rendered at build time) |
| `scripts/` | Build/install scripts |
| `vendor/BlackHole` | Driver source (submodule), built with custom device names |
| `app/Sources/Voxat/NoiseRemoval.swift` | Built-in Noise Removal: DeepFilterNet as an in-process Audio Unit (+ resampler for non-48 kHz mics) |
| `dfn/`, `vendor/DeepFilterNet` | Rust wrapper crate that builds DeepFilterNet (submodule) into a static library |

## Notes

- Profiles live in `~/Library/Application Support/Voxat/profiles.plist`.
- Effects must support mono (Clear does). Only Audio Units are hosted, not VST3.
- Clear's default settings pass audio through unchanged: turn Ambience and Voice Reverb
  down in its window.
- Clear adds ~110 ms of latency; the total is shown in the app.
- `build-app.sh` stamps the real SDK version on the binary. SwiftPM otherwise records the
  deployment target, which makes macOS run the app with the old visual style.

## Credits

- **[DeepFilterNet](https://github.com/Rikorose/DeepFilterNet)** by Hendrik Schröter, Tobias Rosenkranz,
  Alberto N. Escalante-B. and Andreas Maier powers the built-in noise removal (MIT / Apache-2.0).
  It runs on Sonos' [tract](https://github.com/sonos/tract) inference engine.
- **[BlackHole](https://github.com/ExistentialAudio/BlackHole)** by Existential Audio is the base of the
  Voxat Mic driver (GPL-3.0).
- **[Sparkle](https://sparkle-project.org)** handles updates (MIT).
- **[Sentry](https://sentry.io)** reports crashes (MIT). Anonymous, never audio, and can be turned off in Settings.

Full list, including every Rust crate: [THIRD_PARTY.md](THIRD_PARTY.md).

## License

MIT for the app and scripts; see [LICENSE](LICENSE) and [NOTICE](NOTICE). The bundled audio driver is built from
[BlackHole](https://github.com/ExistentialAudio/BlackHole) and is GPL-3.0. DeepFilterNet is MIT / Apache-2.0.
