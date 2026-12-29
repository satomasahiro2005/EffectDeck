# Multichannel audio-interface output

**Status: in main** since `e8ca793` (written on the `codex/multichannel-output` branch,
based on the EffeTune 2.10.0 integration). The Bass Management section was added with
EffeTune 2.11.0.

## Behavior

- The Media Device Extension link remains stereo. The app places that L/R signal in
  channels 1–2 and starts the remaining output channels at silence.
- After activating `AVAudioSession`, the app requests the current route's maximum output
  width and uses the actual `outputNumberOfChannels`, capped at EffeTune DSP's 16-channel
  limit.
- The DSP engine, planar render buffers, oversampling resampler and `AVAudioSourceNode`
  are prepared with the same output width. Formats wider than two channels are made with a
  channel layout: `AVAudioFormat(standardFormatWithSampleRate:channels:)` returns nil above
  two, and before 2026-12-28 that crashed the app when such an interface was connected.
- Above two channels the mixer is connected to the output with the same format. Left to the
  engine, the mixer output stays at two channels and the rest is lost. Checked on macOS by
  passing eight different signals through (2026-12-29); not yet on a real interface.
- A stable sample-rate or channel-count change rebuilds the audio path. This covers
  connecting and disconnecting a USB audio interface while the app is running.
- Settings diagnostics show the width currently used by the DSP/output path.

## Surround

The output decides how many channels are played. All of these rules are in one function,
`ETOutputPlan.decide` (`Audio/OutputPlan.swift`), which takes plain values and is tested without a
device. `AudioIO` only collects the facts and builds what it answers.

- **An output with three or more channels** plays that many. This is the real thing.
- **AirPods** stand in for one through Spatial Audio, when there is something to play on it.
- **Any other two-channel output** plays two channels. Nothing is mixed down: effects that use
  channels the output does not have are skipped, and so is a Spatial Mapper that sends sound past
  channel 2, because its front pair alone loses the center. EffeTune runs that one anyway. Their
  cards are dimmed and say why, and Settings says so.

There are two ways to send sound past channel 2.

- **The row under the chain**, named **Surround** on a multichannel output and **AirPods Spatial
  Audio** otherwise. It applies one preset after the chain and before output correction, and it
  stays on when another preset is loaded. The choices are the four bundled presets (Upmix, Upmix
  Wide, Club Stage, Arena Stage) and any saved preset that uses channel 3 or higher. The bundled
  ones are ordinary presets, listed under **AirPods Spatial Audio**: load one into the chain,
  change it and save it to make your own. The chain itself stays stereo, so effects routed to All
  see two channels. The row appears on a multichannel output, and once headphones with Spatial
  Audio have been connected. A 7.1.4 preset needs at least 6 output channels, and a 4-channel one
  plays only on 4 or 5. AirPods and multichannel outputs each keep their own choice, so a preset
  turned on for AirPods never starts playing from the spare outputs of an audio interface.
- **The chain itself.** Switching those effects off keeps the width, so comparing on and off does
  not cut the sound; removing them returns the chain to stereo.

The two are never stacked.

- **On AirPods the row wins.** While it is on, the chosen preset plays. A chain that is itself
  built for more than two channels rests as a whole, and its cards say why. Resting only the
  effects past channel 2 would leave half of a loaded preset running.
- **On a multichannel output the chain wins.** There the chain is the wiring of the device:
  crossovers, per-speaker correction.

**Effects** off bypasses everything: the chain, the row and output correction. The output keeps its
width, so switching does not cut the sound.

On AirPods:

- The width is 12, in 7.1.4 order (L R C LFE Ls Rs Lrs Rrs Ltf Rtf Ltr Rtr). 5.1 and 7.1
  chains use the first 6 or 8. A chain that uses only channels 3 and 4 runs on 4 channels
  as front and rear pairs, because the bundled **4 Channel** presets are built that way.
- The channels go to iOS unmixed through `AVSampleBufferAudioRenderer`
  (`Audio/SpatialOutput.swift`). This adds 160 ms on top of the usual delay.
- While Spatial Audio is off in Control Center the app plays stereo instead, except while the
  AirPods Spatial Audio screen is open: Control Center offers the switch only for an app that is
  sending more than two channels, so that screen is where it can be turned back on. iOS reports
  whether Spatial Audio is on, not whether it is supported. Headphones count as supported once it
  has been seen on, which is remembered, or when their name contains AirPods or Beats, which is a
  guess and is not.
- After 10 seconds of silence the 12-channel output stops and a plain silent one keeps the app
  running. Sound wakes it, and nothing is cut from its start.
- Output correction, and effects added while surround is running, are routed to All when the
  effect treats every channel alike. The list of effects that do not was measured by running
  every kernel at 2 and 12 channels.

The Surround row on a real multichannel output has not been checked on a device.

### Layers

`EffeTuneDSP` keeps three lists: the chain, the surround row and output correction. They are joined
only when they are handed to the engine, so replacing one leaves the effects of the others, and the
AU and JSFX instances inside them, untouched. How an effect runs on the current output (skipped,
which channels, how wide) is decided in one place, `ETStageRun.resolve` (`DSP/StageRun.swift`), and
the engine, the cards and the filter designers all read that answer.

## Delay reported to other apps

The app measures the time from receiving audio to hearing it and sends it back to the
extension over the same socket. The virtual device reports it as
`kAudioDevicePropertyLatency`, so video apps can delay the picture to match.

## Routing

Existing effects retain their saved Routing setting. `Stereo` processes channels 1–2;
`All` processes the full hardware width. Spatial Mapper shows a **Use all output
channels** action when it is still routed to Stereo, because outputs 3–16 cannot be
produced until that effect is routed to All.

FIR Crossover also follows the selected routing width. It becomes available with an even
All-channel width from 4 through 16, and its designed assets are reattached after an audio
route rebuild even when its card is collapsed.

## Bass Management

Bass Management (EffeTune 2.11.0) runs only when routed to All, as upstream requires. On
any other Routing the host publishes it disabled and the card offers **Use all output
channels**. A card added from the picker starts on All with every output channel Managed;
presets, share links and saved chains keep their own Routing.

Sub Outputs lists only channels inside the current width. Choosing one makes that channel
LFE and routes every channel in the width to it, so on a two-channel route the sub takes
one of the two main channels. A configuration that does not fit the width shows upstream's
configuration error and the kernel does not apply it. Linear phase is designed on the
device and resent after a route rebuild, a preset apply or a chain load, also for
collapsed cards. Sub output on an interface has not been checked on a device.

## Verification boundary

The native preview-tone test covers a four-channel buffer and verifies that the preview
tone is added only to the input L/R pair. EffeTune's upstream Spatial Mapper native test
also passes (including its multichannel cases). Device routing and `AVAudioEngine`
negotiation must still be verified on iOS with the target USB interface; this Windows
host has no Xcode/iOS runtime.
