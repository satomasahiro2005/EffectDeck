# EffeTune 2.23.0 integration

Branch: `feature/effetune-2.23.0`, based on `feature/effetune-2.21.0` (`9b1fad3`). The 2.17–2.21 work is still part
of this branch's ancestry; `main` has not absorbed it.
Upstream: `dsp-v0.23.0` = `v2.23.0` = `491e9007` (2026-12-18). 2.22.0 (`dsp-v0.22.0` = `8e199907`) is covered too.
Previous pin: `cd107a41` (`dsp-v0.21.0`).

2.22 and 2.23 are mostly desktop work: Room Tuning (placement comparison and its measurements), WASAPI exclusive
mode, directional key navigation, XF karaoke lyrics, the Visualizer's Live Staff, and upstream's own iOS / Android
hosts (`js/ios`). What reaches this app is four new effects, two changed parameter layouts and a few smaller
changes.

Built and tested on Windows / WSL, then built in Xcode (Release) on the Mac and installed on the iPhone 16.

## Import

- DSP 0.23.0; **122 effects / 764 parameters**, formerly 118 / 746. `chain/v0.23.0/`, `CHAIN.md`, README badge and
  the app / DSP version constants agree.
- The three `effetune-external-*` patches and the two SFZ bundle patches apply as they are. `engine.cpp` only
  changed in `setInstanceAnalysisSource` (Swing may borrow a Rhythm Analyzer's analysis) and the two process paths
  that pass the borrowed view on.
- Effect presets 170 → 175 (Swing's five). System presets (28) unchanged. Licences 8 → 9 (SADIE II).
- Goldens: every result is unchanged. Only `designers-b-golden.json` (`upstreamVersion`) and the source hashes of
  `js/fir-crossover/design-core.js` (taps 512–4096 allowed) and `js/ir-library/ir-plugin-contract.js` (a helper
  added for upstream's own hosts) move.
- SFZ bundle rebuilt: still 60 modules. Upstream's larger default size limit applies only when it sees Electron,
  which JavaScriptCore is not.

## Changed effects

- **Just Intonation**: Mode gains Auto, appended (`["Major", "Minor", "Auto"]`), and it is the new default. Saved
  chains keep their index. Key is disabled while Mode is Auto (`ETParamGate`).
- **Multi Channel Panel**: per-channel polarity inversion `p` (16 bools at offset 79; hash `0xd3e936c3`). The Ø
  button flips only its own channel, not a linked group, as upstream.
- **FIR Crossover**: taps 512, 1024, 2048 and 4096 can be chosen.
- **Cassette Artifacts**: Wow/Flutter goes up to 3 % (catalog only).
- Kernel-side changes (Channel Divider transitions, Cassette Artifacts' delay ring, Rhythm Analyzer, Note
  Spectrogram) come with the pin. The JS changes to Bass Extender, Analog Meter and the multiband dynamics are
  upstream's non-WASM fallbacks and UI refactors; nothing here uses them.

## New effects

- **Mode Swap** (Modulation): Input Mode (Auto / Major / Minor), Key, Minor Scale. Shares `KeyModeView` with Just
  Intonation: Key is disabled in Auto, Minor Scale while Input Mode is Minor, and the status line shows the
  latency and the detected key from the kernel's `TAP_KEY_STATUS` frame (type 36, version 1, 12 bytes). Mono or a
  stereo pair only, like Just Intonation. Runs at 44.1–384 kHz.
- **Swing** (Modulation): three generated sliders and five presets. Runs its own beat tracker; upstream lets it
  borrow a preceding Rhythm Analyzer's analysis (`et_instance_set_analysis_source`), which only saves work and is
  not wired here.
- **Speaker Virtualizer** (Spatial): see below.
- **Room Tuning Reverb** (Reverb): **hidden from the picker.** It renders a room saved by the desktop Room Tuning,
  which this app does not have. It stays in the catalog so a PC chain still loads; without its asset the IR kernel
  passes the dry signal only.

## Speaker Virtualizer

`js/speaker-virtualizer/design-core.js` is ported to Swift (`SpeakerVirtualizerDesign.swift`) and checked against
upstream's own output for six settings (`Tools/golden/speaker_virtualizer_golden.mjs`, within 1e-5 of each path's
peak). The SADIE II responses (20 heads, 20–60°, 256 taps, 16 bit) are copied unchanged from
`hrir-data.generated.js` to `Resources/SpeakerVirtualizer/speaker-virtualizer-hrir.json`
(`Tools/gen_speaker_virtualizer_hrir.py`, run by `setup.sh`).

- The six design settings (`hd sa hs tc rm rd`) live in `Node.design` with upstream's spelling, so presets, share
  links and PC chains carry them. Strength, Output Gain and Latency are kernel parameters; `fd` is written by the
  app (`160 × rate / 48000`), as upstream hides it.
- `ETSpeakerVirtualizerAssets` designs after 150 ms, writes `fd`, sends the four paths as trueStereo with the
  Latency's head block, and republishes. Like Headphone EQ it owns the asset on the DSP side, so folded cards,
  instance rebuilds and loaded chains get their filter too. With no settings it designs the defaults (KU100, 30°).
- Stereo pair only (`ETChainEditing.isChannelBypassed`, same rule as Just Intonation).
- 44.1–192 kHz. At other rates the design is refused and the card says it is bypassed.
- `FIRDesign.resampleWindowedSinc(doubles:)` takes Float64 input as upstream does.

## Not ported

- Stereo Meter's new display settings (Decay, Dots / Lissajous, Peak) and Distortion Correction's single-tone H2
  view. Both are display-only.
- Swing sharing a Rhythm Analyzer's analysis.

## Verification

Windows / WSL, 2026-12-19:

- Linux Swift Logic suite: 1381 tests, 0 failures, 1 platform-dependent skip.
- Python tool tests: 273, 0 failures, 9 platform-dependent skips. Node tool / SFZ bundle tests: 221, 0 failures.
- `check_repo.py`: ok.
- Native host tests with the actual pinned, patched engine (ASan + UBSan, `Tests/Native/lsan.supp`): 179, 0 failures.
- Mac: Release build succeeded and installed on the iPhone 16 (`~/work/effectdeck-2230`, `~/gui_build_2230.sh`).
