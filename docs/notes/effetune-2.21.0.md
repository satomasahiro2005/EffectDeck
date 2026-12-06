# EffeTune 2.21.0 integration

Branch: `feature/effetune-2.21.0`, based on `feature/effetune-2.19.0` (`5d34a41`).
The 2.17 / 2.18 / 2.19 work is still part of this branch's ancestry; `main` has not absorbed it.
Upstream: `dsp-v0.21.0` = `cd107a41` (2026-12-04). `v2.21.0` (`0f86fb39`) is two commits earlier; the two
in between only repair upstream's release packaging. 2.20.0 / 2.20.1 are covered by this pin as well.
Previous pin: `0ffa5c70` (`v2.19.0` = `dsp-v0.19.0`).

Most of 2.20 and 2.21 is desktop work: the native audio driver and native DSP path, VST 3 and Audio Unit hosting,
the Android app, Music Library loudness analysis and ReplayGain, MIDI / MusicXML in archives. What reaches this app
is the new engine, one new effect (Just Intonation), SoundFont Player's two new parameters (hidden) and upstream's
SFZ / SF2 code.

Built and tested on Windows / WSL (Logic bundle on Linux, Native, Python, node). **Nothing was built in Xcode and
nothing ran on a device.**

## Import

- DSP 0.21.0; **118 effects / 746 parameters**, formerly 117 / 742. `chain/v0.21.0/`, `CHAIN.md`, README badge and
  the app / DSP version constants agree. The app's own release version is unchanged.
- `abi.h` did not change. `dsp/core/engine.cpp` was reworked (see below), so the three `effetune-external-*`
  patches were re-based. The two SFZ bundle patches apply as they are.
- System presets (28), effect presets (170 / 30 effects) and licences (8) are unchanged.
- Goldens: every case is unchanged. Only `designers-b-golden.json` (`upstreamVersion` 2.21.0) and the FIR golden's
  source hash of `plugins/fir-asset-eq.js` move. That file's change is upstream's own UI state handling (a stale
  failure of the previous asset no longer cancels the replacement's design); the designed filters are the same.
- The Audio Unit and VST 3 entries that upstream added to `plugins/plugins.txt` have no kernel and do not enter
  the catalog.

## External-node patches on the new engine

Upstream split pipeline parsing (`parsePipeline`) out of `configurePipeline`, moved the latency-range lookup out of
the storage reservation (`reserveLatencyStorage` now takes the ranges), and added a topology path that its
desktop host uses to swap routing without a gap (`capturePipelineTopology`, `preparePipelineTopology`,
`publishPipelineTopology`, `topologyNeedsGate`, `pipelineLatencyChange`, `tracePipelineOutputs`).

- The patches were stacked on the old pin and rebased. The only textual conflict was the range lookup: an external
  node's range is again `{latency, latency}`, now set where the ranges are collected (`reservePipelineLatency`).
- **The new topology path dereferenced `findInstance` for every node.** EffectDeck does not call it (only
  upstream's `native/audio-engine/host` does), but an external node has instance 0 and would crash it. The
  external-node patch now makes it safe: the range is the reported latency, an external node matches a previous
  one only in the same host slot, publish compares the external flag and slot, and the send tracer ignores
  external nodes. The latency patch makes publish and `pipelineLatencyChange` read the external latency callback.
- `processPipeline` merged cleanly; the routing patch's per-channel external branch is unchanged.

## SFZ / SoundFont

- SFZ bundle rebuilt from the new pin: 60 modules (was 58). Upstream's `js/sfz` now imports
  `js/diagnostics/diagnostic-log.js` and `diagnostic-redaction.js`. They only remember file names while a
  diagnostic recording is running; nothing here starts one, and loading them touches no browser global, so the
  prelude is unchanged.
- Upstream's faster SF3 metadata loading and SFZ sample metadata prepared eight at a time come with the bundle. The
  eight are interleaved promises; the host's `readRange` stays synchronous, so nothing on the Swift side changes.
- SoundFont Player gains `tu` (tuning) and `tk` (tuning key): 15 floats, hash `0x98b0761b`. It remains hidden.

## Just Intonation

New effect in Modulation, available in the picker. Two parameters, Key (C to B) and Mode (Major / Minor); upstream
nudges detected notes toward just intonation in that key. The card is the generated controls plus the bypass word,
like Bass Extender (`JustIntonationView.swift`); there is no graph.

- **Upstream runs it only on mono or a stereo pair** (`just_intonation.js` `supportedChannelModes`). The kernel
  passes more than two channels through but still reports its latency, so leaving it in the descriptor would delay
  every other path. `ETChainEditing.isChannelBypassed` takes it out exactly as Bass Extender: it runs on the default
  channel setting and on pairs; All and single channels bypass.
- **Only 48 kHz and 96 kHz.** At any other processing rate the kernel's `prepare` fails and `et_instance_create`
  returns 0, as upstream's host bypasses it there. Adding it then does nothing, and an existing card stays in the
  chain but is left out of the descriptor (the audio skips it) until the rate is supported again. No message is
  shown for this yet.
- It reports latency (`kOutputDelay` at 48 kHz; twice that plus the resampler bridge at 96 kHz), which the engine
  compensates like any native node.

## Not ported

- Headphone EQ's multiple-measurement selection and AutoEQ results that publish only EQ settings (an estimated
  measurement, `me`). A PC chain that uses them still loads here with the combined curves (`mr` / `mt`), which
  upstream also writes; `selectedMeasurements` and `me` are not kept when EffectDeck saves the chain.
- Desktop-only features listed above.

## Verification

Windows / WSL, 2026-12-06:

- Python tool tests: 273, 0 failures, 9 platform-dependent skips.
- Node tool / SFZ bundle tests: 221, 0 failures.
- `check_repo.py`, plus `--version-guard` and `--base feature/effetune-2.19.0`: ok.
- Linux Swift Logic suite: 1369 tests, 0 failures, 1 platform-dependent skip.
- Native host tests with the actual pinned, patched engine (ASan + UBSan, `Tests/Native/lsan.supp`): 179, 0 failures.
- Goldens regenerated from the clean pin; only the version string and the FIR source hash change.

**Not run on an iPhone / iPad, and not built in Xcode.** Device checks still needed: Just Intonation on real music at
48 kHz (and 96 kHz with oversampling), the bypass on All / single channels, adding it at 44.1 kHz; AU / JSFX external
nodes in parallel buses after the engine rework.
