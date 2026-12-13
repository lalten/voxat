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
- Voxat Mic: a virtual microphone that runs your real mic through a chain of Audio Units, in every app
- Built-in Noise Removal (DeepFilterNet), Gain and Limiter
- Profiles with gapless switching, icons and colors, from the window or the menu bar
- Searchable effect picker, level meters on every effect, and a latency breakdown
- Test pane: record a take and compare processed vs. original as an audio diff, with your last 5 takes saved
- Guided setup for mic access and the driver; the real mic takes over when Voxat is off
- Signed and notarized, with automatic updates and opt-out crash reports
