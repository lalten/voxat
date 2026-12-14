<div align="center">

<img src="docs/images/icon.png" width="128" alt="Voxat icon">

# Voxat

**Your plugins, on your mic, in every app.**

A plugin rack for your Mac's microphone. Chain any Audio Unit (EQ, compressor, de-esser,
noise removal) and use the result as **Voxat Mic** in Zoom, Meet, Discord, OBS and everything else.

[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-111?logo=apple&logoColor=white)](#install)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-native-111)](#install)
[![License: FCL-1.0-MIT](https://img.shields.io/badge/license-FCL--1.0--MIT-3ddc97)](LICENSE)

<sub><i>Voxat</i>: "vox" with the Arabic plural ending <i>-āt</i>. Voices.</sub>

<br>

<img src="docs/images/general.png" width="860" alt="Voxat main window: live waveform of the raw mic in grey and what apps hear in mint">

</div>

## Why

Apps give you one mic and maybe a noise toggle. Voxat gives you a signal chain:
the plugins you already own, in the order you want, on every app, switchable per situation.

```
mic ─► Voxat (any Audio Units, in any order) ─► Voxat Mic ─► your apps
```

## Features

### Any plugin, in a signal flow

Chain any Audio Unit you have installed (Supertone Clear, Apple's EQs and dynamics, and more).
Drag to reorder, open each plugin's own UI, toggle effects live, and watch each one's output level on its card.

<p align="center"><img src="docs/images/profile.png" width="860" alt="Signal flow: Microphone → Clear → AUNBandEQ → Voxat Mic"></p>

### Profiles for every situation

"Calls", "Streaming", "Podcast": each its own chain, icon and color. Switch from the menu bar or a hotkey;
the new chain warms up in the background and crossfades in, with no gap or click.

### Built-in effects

No plugins yet? Voxat ships with its own:

- **Noise Removal**: [DeepFilterNet](https://github.com/Rikorose/DeepFilterNet), an on-device neural
  noise remover. Fans, keyboards and room noise out, your voice kept. ~40 ms, ~2.5% of one core, no cloud.
- **Gain**: louder or quieter, ±24 dB.
- **Limiter**: a look-ahead peak limiter (1.5 ms) that keeps loud moments from clipping.

### Hear what your chain does

Record 10 seconds and get an audio diff of raw vs processed: **mint** is what's kept,
**coral** is what's removed, with the measured change for background and voice. A/B the same moment with one click.

<p align="center"><img src="docs/images/test.png" width="860" alt="Test pane: audio diff of processed vs original, Background −13 dB, Voice −2 dB"></p>

### Always in the menu bar

<table>
<tr>
<td width="50%" valign="top">

The icon tells you everything at a glance: off, ready, **live** (moves with your voice),
bypassed, or an **orange badge** when an app records from a different mic.

The panel shows which apps are listening, the live signal, and your profiles.

The mic only opens while an app is using Voxat Mic, so macOS doesn't show you as recording all day.

</td>
<td width="50%" align="center">
<img src="docs/images/menu.png" width="320" alt="Menu bar panel: live in QuickTime Player, profiles list">
</td>
</tr>
</table>

<p align="center"><img src="docs/images/menubar-icons.png" width="860" alt="Menu bar icon states: off, starting, ready, live, bypass, warnings"></p>

### Set up in a minute

A guided first run: mic access, driver install, a live "say something" check, and
picking Voxat Mic in your apps. Each step ticks itself off as it happens.

<p align="center"><img src="docs/images/setup.png" width="560" alt="Setup window with four steps checking themselves off"></p>

### And

- **Hands-free**: launches quietly at login. If Voxat Mic is your default input and Voxat
  is off, your real mic takes over.
- **Automation**: `voxat://profile?name=Calls`, `voxat://toggle`, `voxat://bypass`,
  `voxat://menu`, `voxat://test` for Shortcuts, Raycast or hotkeys.
- **Updates** via Sparkle. **Crash reports** via Sentry: anonymous, never audio, opt-out in Settings.

## Install

Download the DMG from [Releases](../../releases), drag Voxat to Applications, and follow
the setup window. Then pick **Voxat Mic** as the microphone in your apps.

## Build from source

macOS 15+, Xcode Command Line Tools and Rust (`rustup`). Full Xcode isn't needed.

```sh
git clone --recursive https://github.com/logaretm/voxat.git && cd voxat
scripts/build-app.sh          # driver + DeepFilterNet + app → build/Voxat.app
open build/Voxat.app
```

<details>
<summary><b>Releases</b></summary>

**Actions → Release → Run workflow** (or `gh workflow run release.yml -f bump=minor`). Pick a bump or an
exact version; it builds on a macOS 26 runner, tags `vX.Y.Z` and publishes `Voxat-X.Y.Z.dmg` with a signed
Sparkle `appcast.xml`. **dry_run** only builds the artifact. Developer ID signing, notarization and Sentry
symbol upload kick in when their secrets are set.

Locally: `VERSION=1.2.3 scripts/build-app.sh && scripts/make-dmg.sh`.

</details>

<details>
<summary><b>Project layout</b></summary>

| Path | What |
|---|---|
| `app/Sources/Voxat/Pipeline.swift` | Realtime audio: mic → AVAudioEngine (manual rendering) → ring buffer → drift-compensating resampler → virtual device |
| `app/Sources/Voxat/NoiseRemoval.swift` | DeepFilterNet as an in-process Audio Unit |
| `app/Sources/Voxat/AppModel.swift` | State, profiles, plugin pool, persistence |
| `app/Sources/Voxat/Views.swift` | SwiftUI: window, signal flow, menu bar panel |
| `dfn/`, `vendor/DeepFilterNet` | Rust crate that builds DeepFilterNet into a static library |
| `vendor/BlackHole` | Driver source, built as "Voxat Mic" |
| `scripts/` | Build, DMG, appcast and install scripts |

</details>

<details>
<summary><b>Notes</b></summary>

- Effects must support mono. Audio Units only, not VST3.
- Clear's defaults pass audio through: lower Ambience and Voice Reverb in its window. It adds ~110 ms.
- Profiles live in `~/Library/Application Support/Voxat/profiles.plist`.

</details>

## Credits

- **[DeepFilterNet](https://github.com/Rikorose/DeepFilterNet)** by Hendrik Schröter, Tobias Rosenkranz,
  Alberto N. Escalante-B. and Andreas Maier: the built-in noise removal (MIT / Apache-2.0), running on
  Sonos' [tract](https://github.com/sonos/tract).
- **[BlackHole](https://github.com/ExistentialAudio/BlackHole)** by Existential Audio: the base of the Voxat Mic driver (GPL-3.0).
- **[Sparkle](https://sparkle-project.org)** (updates) and **[Sentry](https://sentry.io)** (crash reports), both MIT.

Everything else, including every Rust crate: [THIRD_PARTY.md](THIRD_PARTY.md).

## License

[Fair Core License 1.0, MIT Future License](https://fcl.dev) (FCL-1.0-MIT), see [LICENSE](LICENSE) and [NOTICE](NOTICE).
The source is public and free to use, modify and share for anything except a competing commercial product, and each
version becomes MIT two years after its release. Releases up to 0.1.1 are MIT.
The bundled driver is GPL-3.0 (BlackHole).
