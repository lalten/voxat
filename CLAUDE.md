# Voxat: agent notes

A macOS virtual mic: real mic → Audio Unit effect chain (Supertone Clear etc.) → "Voxat Mic"
input device. Menu bar app + settings window. Personal Krisp replacement; see README for features.

## Build & run

```sh
scripts/build-app.sh                          # driver + app + icon → build/Voxat.app (~1 min clean)
pkill -x Voxat; open build/Voxat.app      # relaunch after every build
```

- **Command Line Tools only, no Xcode.** No `xcodebuild`, no Xcode projects. Everything is SwiftPM + `swiftc` + scripts.
- **SwiftUI macros are unavailable** (`@State`, `@Observable`, `#Preview` fail: no macro plugin in CLT).
  Use `ObservableObject` + `@Published` + `@StateObject`/`@ObservedObject`. For tiny view state use `HoverState` (Views.swift).
- `build-app.sh` runs `vtool` to stamp the real SDK version. Without it macOS runs the app in
  compatibility mode with the old visual style (no floating sidebar). Don't remove it.
- Swift 5 language mode on purpose (`Package.swift`); strict concurrency would fight the realtime code.
- SourceKit shows "Cannot find type 'AppModel' in scope" in single files. That's indexer noise; trust `swift build`.
- The driver only needs reinstalling when `scripts/build-driver.sh` or `vendor/BlackHole` changes.
  The app shows "Update driver" when its bundled copy differs from the installed one. Installing needs the
  user's admin password, so ask them to click it (or run `sudo scripts/install-driver.sh`).

## Verify without clicking

- `swift tools/screenshot.swift /tmp/x.png`, then Read the PNG: screenshots the window even when it's in the background.
  To screenshot a specific pane: `defaults write dev.awad.voxat pane general|test|driver|profile:<UUID>`, then relaunch.
  The menu bar popover can't be captured (needs a real click).
- `swift tools/record-mic.swift 6`: records what apps hear from Voxat Mic and reports exact-zero gaps.
  Clear outputs true silence between words with smooth fades. Only abrupt cuts are pipeline dropouts.
- Drive the app via URL: `open 'voxat://profile?name=Default'`, `voxat://toggle`, `voxat://bypass`, `voxat://menu`, `voxat://test` (records a 10 s test take).
- Test-pane diff with real noise: `afplay -v 0.35 noise.wav &` (pink noise) plus `say …` while `voxat://test` records.
  `TestAnalysis` aligns the takes by cross-correlating 1 ms envelopes (the shown latency includes buffering, the
  recording doesn't), then reports background/voice dB change from the original's quietest 25% / loudest 15%.
- The menu bar panel: `open voxat://menu`, then `swift tools/screenshot.swift /tmp/m.png --menu`.
- Mic warnings: `osascript -e 'tell application "QuickTime Player" to new audio recording'` makes a Dock app record
  from the default input. Command-line recorders don't count (they're not apps). Quit QuickTime afterwards.
- First-run setup (`Onboarding.swift`): shown when the driver or mic access is missing; existing setups skip it.
  Force it: `open build/Voxat.app --args -showOnboarding YES`, or `voxat://setup` / Driver pane → Show Setup Guide.
  Steps poll real state (mic auth, driverState, output level, MicWatcher users / default input), so they tick live.
  Mic auth for ad-hoc dev builds is per-signature, so it may read "not granted" briefly after a rebuild.
- Light/dark check without touching the system: `open build/Voxat.app --args -forceAppearance light` (or `dark`).
- Login launches stay in the menu bar (no window, mic closed). Simulate: `open build/Voxat.app --args -simulateLoginLaunch YES`.
- A fresh build's first launch loads Clear slowly (macOS re-validates plugins); wait before toggling.
- State on disk: `~/Library/Application Support/Voxat/profiles.plist` (binary; read with `plistlib`),
  Test pane takes in `…/Voxat/Takes/<id>/` (`original.wav`, `processed.wav`, `take.plist`; last 5 kept, `TakeStore`),
  prefs in `defaults read dev.awad.voxat`.
- Logs: `log show --last 2m --predicate 'process == "Voxat"'`.

## Architecture

| File | Role |
|---|---|
| `Pipeline.swift` | Realtime core. Mic AUHAL input callback → `AVAudioEngine` in **realtime manual rendering** (source node → effects → mixer) → SPSC `RingBuffer` → output AUHAL to hidden feed device, with a 4-point Hermite resampler + PI controller for clock drift. Also the test recorder. |
| `AppModel.swift` | `@MainActor` singleton: run state, device handling, profiles, plugin pool, persistence, driver install, test playback. |
| `Profiles.swift` | Codable `Profile`/`EffectConfig` (plugin state = binary-plist `fullState` blob). |
| `Views.swift` | All SwiftUI: sidebar, panes, `SignalFlow` strip, `LiveWaveform`, `MenuPanel`. |
| `VoxatApp.swift` | AppDelegate: `NSStatusItem` + popover, `NSSplitViewController` window, URL scheme. |
| `StatusGlyph.swift` | The menu bar mark (AppKit only): flat = off, faded wave = starting, wave = ready, mint flowing wave = live (an app listens to Voxat Mic; height follows output level), jagged = bypass, orange corner badge = problem. Preview all states: `swiftc -parse-as-library app/Sources/Voxat/StatusGlyph.swift tools/render-status-icons.swift -o /tmp/ri && /tmp/ri /tmp/icons.png`. |
| `MicWatcher.swift` | Publishes every app recording (merged per app) and its mic; drives the icon, the panel's "In use" list, and the status card. Warns (menu bar icon blinks → orange triangle, banner in the panel) when a Dock app records from a non-Voxat mic while Voxat is on, or from Voxat Mic while it's off. Core Audio process objects (macOS 14+), polled 1 Hz. Helpers map to their outer .app by executable path (proc_pidpath; NSRunningApplication is nil for them): Dia's "Browser Helper (Aperitif)" → Dia. |
| `NoiseRemoval.swift` | Built-in "Voxat: Noise Removal" = DeepFilterNet3, registered in-process with `AUAudioUnit.registerSubclass` (shows in the picker, uses the normal chain/pool/editor). Model needs 48 kHz: `SincResampler` converts when the mic isn't. Hop 480 → FIFOs; latency = prefill + 30 ms model. Strength param → `df_set_atten_lim` (100% = unlimited). Outputs exact zeros in noise-only frames (like Clear). |
| `BuiltInEffects.swift` | Built-in "Voxat: Gain" (±24 dB, 20 ms glide) and "Voxat: Limiter" (1.5 ms look-ahead + hard clamp at the ceiling, gain-reduction meter in its editor). `SimpleUnit` base = mono AU boilerplate + params saved in `fullState` by identifier; subclasses supply `make()` → kernel + params. Icons: `BuiltIn.symbol`. Also the internal "Meter" (`BuiltIn.meterDesc`, hidden from the picker): `buildEngine` puts one after every effect; `MeterModel` polls `takeEffectPeaks()` for the cards' level bars. |
| `DriverInstaller.swift` | Copies bundled driver via `osascript … with administrator privileges`. |
| `AudioDevices.swift`, `RingBuffer.swift` | CoreAudio helpers; lock-free ring + `AtomicFloat`. |

Key facts:
- **Driver** = BlackHole (GPL, submodule) compiled with defines in `build-driver.sh`: 1 channel; visible input-only
  "Voxat Mic" (`VoxatMic_UID`) + hidden output-only "Voxat Mic Feed" (`VoxatMic_2_UID`) sharing one ring buffer.
  The app writes to the hidden feed (found via UID translate). If the app isn't writing, Voxat Mic outputs silence.
- **Realtime rules** (mic/output callbacks in Pipeline): no allocation, locks, ObjC messaging or Swift arrays.
  Shared state goes through `Atomic`/`AtomicFloat`. Engine teardown uses the `processingEnabled`/`inRender` handshake.
  Any chain change = full `pipeline.stop()/start()` (rebuild engine; ~100 ms gap). Don't hot-swap nodes.
- **Effects must accept mono**: units are validated with `setFormat(mono)` before use. Connecting an unsupported
  format throws an ObjC exception (crash). Engine format is mono at the mic's sample rate. Output is 48 kHz.
- **Profile switch = gapless crossfade** (`Pipeline.crossfade`). Two engine slots: the new chain is built in the
  idle slot, rendered muted on live mic audio for (its latency + 200 ms) to warm up, then equal-power crossfaded
  over 60 ms; `xfState` 0→1→2→3 runs on the mic thread, and the main thread finalizes on 3 (waits out `inRender`,
  flips `current`, destroys the old slot). If the pipeline stops mid-fade, completion(false) → hard restart.
- **Plugin pool**: the new chain needs its *own* instances (both chains run at once), taken from a pool of spares
  by component key with the saved `fullState` applied. Only missing plugins load, in the background.
  Spares idle >10 min are released. Loading Clear takes seconds, so never load on the audio path.
- Testing switches: Clear gates silence to exact zeros, so use speech: `say "…" &`, record with
  `tools/record-mic.swift`, switch mid-sentence via `voxat://profile?name=…`, and check the RMS envelope.
  If the user has headphones on, `say` won't reach the mic.
- `AUAudioUnit.latency` is 0 until the engine starts; `latencyCache` is refreshed in `updateLatency()`.
- **On-demand mic**: `enabled` (the user's switch, persisted) ≠ `running` (mic open). `AppModel.reconcile()` opens
  the mic only while enabled *and* `demand`: Voxat Mic in use (driver's `DeviceIsRunningSomewhere`, event-driven;
  our own feed writes don't count), main window visible (occlusion), menu panel shown, a plugin editor open, or a
  test recording. Closes 3 s after demand ends. Wake-up from idle to first audio ≈ 0.11 s. So macOS only shows
  Voxat as recording while an app actually uses Voxat Mic. To test idle: hide the app (`NSRunningApplication.hide()`).
- **Default input hand-off**: if Voxat Mic is the Mac's default input, turning Voxat off or quitting
  (`applicationWillTerminate`, so not `pkill`) makes the real mic the default (`defaultInputHandedBackTo`); turning
  on / relaunching takes it back if the user didn't pick another default meanwhile. Apps on the default never hear
  silence. "Make It the Default" pins `micUID` to the real mic first.
- Restarts trigger on mic sample-rate change (AirPods switching profile), device loss, and default-input change.

## DeepFilterNet

Submodule `vendor/DeepFilterNet` pinned at v0.5.6 (don't edit it). `dfn/` is our wrapper crate (staticlib, `capi`
feature) with its own `Cargo.lock`: upstream's lock with `time` bumped (the old one doesn't build on new Rust).
`build-app.sh` runs cargo first (Rust toolchain required; GitHub macOS runners have it), bundles
`DeepFilterNet3_onnx.tar.gz` + licenses into Resources. Header: `app/Sources/CDeepFilter/include/df.h`.
**Credits are required and must stay**: README Credits, NOTICE, THIRD_PARTY.md (regenerate with
`scripts/third-party.py` after changing `dfn/Cargo.lock`), and the editor window's "Powered by DeepFilterNet" line.
Measured: ~2.5% of a core, 0.25 ms per 10 ms hop, 79 ms to load.

## Supertone Clear

AU `aufx`/`cler`/`Sptn`. Mono OK. ~7% of a core. **Reports 110.6 ms latency, fixed** (EcoMode doesn't change it).
**Defaults are passthrough** (Voice/Ambience/Reverb gains all 0.5 = unity); the user lowers Ambience/Reverb in its UI.
Parameter addresses: Ambience Gain 155422557, Ambience Mute 155620855, Voice Gain 1978913336,
Voice Reverb Gain 1284817523, EcoMode 235275476. Agreed fallback if latency/quality isn't enough: DeepFilterNet.

## UI conventions

The user's bar is native macOS polish (System Settings style). Rex's Settings window was the reference.
- `Form` + `.formStyle(.grouped)`, rows as `RowLabel(title, subtitle)` with the control on the right.
- Colored `SettingsIcon` tiles. App accent for live/processed audio is `mint`. Follow system appearance; don't force dark.
- Verify every UI change with a screenshot before reporting it done.
- New menu bar status items land behind the notch on a crowded bar; the app seeds
  `NSStatusItem Preferred Position VoxatStatus` so it starts near the clock.

## Releases

`.github/workflows/release.yml`, manual (`workflow_dispatch`): bump/explicit version → `scripts/build-app.sh`
(`VERSION`, `BUILD_NUMBER` env; defaults: latest `v*` tag, commit count) → `scripts/make-dmg.sh` → tag + GitHub
Release. `dry_run` = artifact only; use it to test workflow changes.
**Release notes**: `scripts/release-notes.sh` runs git-cliff (`cliff.toml`) on commits since the last tag. With
`.github/highlights/<version>.md` (commit it before releasing) the notes are "### Highlights" + that file, then the
changelog folded in `<details>`; without it, just "### Changelog". The same notes go to the Sparkle appcast (expanded),
and after publishing the workflow commits the section to `CHANGELOG.md` (`docs:` commit by github-actions).
Preview locally: `GIT_CLIFF=<git-cliff binary> scripts/release-notes.sh 0.2.0 /dev/stdout`.

**Every time you're asked to release**, before triggering the workflow:
1. Read the commits since the last tag (`git log $(git describe --tags --abbrev=0)..HEAD --oneline`) and preview the notes.
2. Decide if the release has something worth highlighting: a new feature users would notice, a fix for a crash or
   a problem someone hit, a visible change in behavior or UI. If so, write `.github/highlights/<version>.md`: 1–4
   bullets, `- **Short name.** One sentence on what it means for the user.` Plain words, no commit-speak.
   If it's only small fixes or maintenance, skip it (the notes are just the changelog).
3. Show the user the highlights (or say there are none and why), then commit them as `docs: highlights for <version>`,
   push, and trigger the release. Check misleading or untyped commit summaries before they ship. Must run on a macOS 26+ runner (SDK stamp).
Signing is optional: with secrets `MACOS_CERT_P12`, `MACOS_CERT_PASSWORD`, `NOTARY_API_KEY`, `NOTARY_KEY_ID`,
`NOTARY_ISSUER_ID` the workflow Developer ID-signs and notarizes; without them it's ad-hoc. Builds always use the
hardened runtime + `app/Voxat.entitlements` (audio-input, disable-library-validation for third-party AUs).
Also `disable-executable-page-protection`: the newer, renamed "Antinode Clear" (copy-protected) crashed v0.1.0 at load
with KERN_CODESIGN_ERROR in its own code (Sentry VOXAT-2); Clear 1.1.1 loads fine either way.
**Plugin crash guard** (`PluginLoadGuard`): keys being loaded are persisted (`pluginsLoading`); whatever is still
listed at launch crashed us and moves to `pluginsCrashed`. Those aren't loaded; the card shows "Crashed while
loading" with Try Loading Again in ⋯. Simulate: `defaults write dev.awad.voxat pluginsLoading -array <key>`.

**Auto-updates: Sparkle 2** (SwiftPM dep; `Updates.swift`). Feed = `releases/latest/download/appcast.xml`
(newest non-prerelease). The release workflow signs the DMG with secret `SPARKLE_PRIVATE_KEY` and uploads a one-item
`appcast.xml` (`scripts/make-appcast.py`). Public key lives in `app/sparkle-public-key`; if that file is empty,
build-app.sh leaves the Sparkle keys out of Info.plist and all update UI hides. Updates compare `CFBundleVersion`
(= commit count), so it must keep increasing. Private key backup: login keychain, account `denoise`
(`generate_keys --account denoise -x file` to export). Background app → "gentle reminders": a found update shows as a
menu-panel row, not a popup. build-app.sh copies Sparkle.framework into Contents/Frameworks and signs its helpers.

## Crash reports (Sentry)

`CrashReporting.swift`, sentry-cocoa via SwiftPM (statically linked). Project `abdelrahman-awad/voxat` (user's
personal org, **not** the Sentry company orgs). DSN in `app/sentry-dsn` → Info.plist `SentryDSN` (empty file =
off). Crashes + hangs + sessions only: no PII, screenshots, view hierarchy, tracing, hostname; the project has IP
scrubbing on. Tags: `effects` (active chain), context `audio` (rates). User toggle `crashReportsEnabled`
(General → Privacy, and the setup window). Local builds report as `environment: development`.
build-app.sh writes `build/Voxat.app.dSYM` (Rust has line tables). The release workflow uploads it when the
`SENTRY_AUTH_TOKEN` secret exists (org:ci token) with repo variables `SENTRY_ORG`/`SENTRY_PROJECT`.
Test: `open build/Voxat.app --args -crashTest YES` (dev builds only) crashes after 3 s; relaunch sends it.
Upload local symbols first: `SENTRY_ORG=abdelrahman-awad SENTRY_PROJECT=voxat sentry debug-files upload --include-sources build/Voxat.app.dSYM`.
CLI: the new `sentry` CLI (npm `sentry`; brew refuses while the old Xcode 16 is installed).

## Rename history

Formerly **Denoise** (bundle `local.denoise.app`, driver `DenoiseMic.driver`, device "Denoise Mic", `denoise://`).
`LegacyMigration.swift` copies old prefs + Application Support once; installing the driver also deletes
`/Library/Audio/Plug-Ins/HAL/DenoiseMic.driver`. The Sparkle key's keychain account is still named `denoise`.
The local checkout may still live at `~/code/denoise`.

## Repo

Private: github.com/logaretm/voxat, branch `main`. Clone with `--recursive` (BlackHole submodule).
Commits: **no `Co-Authored-By: Claude` trailer** or other AI attribution in commit messages.
**Conventional commits**: `type(scope)?: summary`. They become the release notes, so write the summary for users.
`feat` → New, `fix` → Fixed, `perf` → Faster; `ci`, `docs`, `chore`, `refactor`, `test`, `build`, `style` are left
out of the notes (untyped commits are dropped too).
