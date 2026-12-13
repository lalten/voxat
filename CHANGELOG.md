# Changelog

User-facing changes per release. Generated from [conventional commits](https://www.conventionalcommits.org)
by the release workflow (`cliff.toml`, `scripts/release-notes.sh`).

## [0.1.1](https://github.com/logaretm/voxat/releases/tag/v0.1.1) · 2026-12-13

#### Fixed

- Copy-protected plugins like the newer Antinode Clear no longer crash Voxat when added
- A plugin that crashes while loading is skipped on the next launch and marked on its card, with Try Loading Again

## [0.1.0](https://github.com/logaretm/voxat/releases/tag/v0.1.0) · 2026-12-13

First release.

#### New

- Virtual mic driver (Voxat Mic) fed by an Audio Unit effect chain
- Profiles with gapless switching, icons and colors
- Built-in Noise Removal (DeepFilterNet), Gain and Limiter
- Signal flow view with a searchable effect picker, drag to reorder, and a level meter on every effect
- Per-plugin latency breakdown, one latency number everywhere
- Test pane: audio diff of processed vs. original, last 5 takes saved
- Menu bar icon shows when an app is listening; panel lists apps using Voxat Mic
- Warnings when an app records from another mic while Voxat is on (browser tabs included)
- The mic opens only while something needs it; stays in the menu bar when launched at login
- The real mic becomes the default input while Voxat is off
- First-run setup window
- Automatic updates and opt-out crash reports
- Light mode support
