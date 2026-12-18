//  SpeakerVirtualizerView.swift
//  Speaker Virtualizer（2.23.0）。ヘッドホンで聞くときに、前に置いたステレオのスピーカーから
//  鳴っているようにする。
//
//  並びは上流の createUI（speaker_virtualizer.js）と同じ:
//    Head・Speaker Angle・Head Size・Tone Correction・Room・Room Decay   設計の材料（Node.design）
//    Strength・Output Gain・Latency                                       カーネルのパラメータ
//  Room が 0 の間は Room Decay を止める（_syncRoomDecayControl）。Filter Delay Samples（fd）は
//  上流も画面に出さない（レートから決まる。ETSpeakerVirtualizerAssets が書く）。
//
//  材料を変えると setDesign → ETAssetReattach.paramsChanged → ETSpeakerVirtualizerAssets.sync で
//  設計し直して送る。Latency はカーネルの値なので、変わったらここから同じ sync を呼ぶ。
//
//  **上流は stereo-pair しか受けない**（speaker_virtualizer.js の executionCapabilities）。
//  All と単独の Ch は段ごと外す（ETChainEditing.isChannelBypassed）。図は無い。

import SwiftUI

struct SpeakerVirtualizerView: View {
    let index: Int
    let node: EffeTuneDSP.Node
    @ObservedObject var dsp: EffeTuneDSP
    @ObservedObject private var assets = ETSpeakerVirtualizerAssets.shared

    private var config: SpeakerVirtualizerDesign.Config {
        ETSpeakerVirtualizerAssets.config(node.design, sampleRate: Int(dsp.sampleRate.rounded()))
    }

    private var latencyValue: Float {
        node.spec.params.first(where: { $0.key == "lt" }).map { node.values[$0.offset] } ?? 1
    }

    var body: some View {
        let config = self.config
        let data = SpeakerVirtualizerDesign.HRIRData.bundled
        VStack(alignment: .leading, spacing: 12) {
            if EffeTuneDSP.isChannelBypassed(node) {
                Text("Bypassed")
                    .etFont(size: 12, weight: .semibold)
                    .foregroundStyle(.secondary)
            }
            if let data {
                HStack(spacing: 8) {
                    Text("Head").etFont(size: 14)
                    Spacer(minLength: 8)
                    Picker("Head", selection: Binding(get: { config.head }, set: { change(["hd": $0]) })) {
                        ForEach(data.heads, id: \.id) { head in
                            Text(head.label).tag(head.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .etFont(size: 14)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Speaker Angle").etFont(size: 14)
                    Picker("Speaker Angle", selection: Binding(
                        get: { config.angle },
                        set: { change(["sa": ETDesignParam.format(Double($0))]) })) {
                        ForEach(data.angles, id: \.self) { angle in
                            Text("\(angle)°").tag(angle)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            slider("Head Size", key: "hs", value: config.headSize,
                   range: SpeakerVirtualizerDesign.headSizeRange, step: SpeakerVirtualizerDesign.headSizeStep, unit: "%")
            slider("Tone Correction", key: "tc", value: config.toneCorrection, range: 0...100, step: 1, unit: "%")
            slider("Room", key: "rm", value: config.room, range: 0...100, step: 1, unit: "%")
            slider("Room Decay", key: "rd", value: config.roomDecay,
                   range: SpeakerVirtualizerDesign.roomDecayRange, step: SpeakerVirtualizerDesign.roomDecayStep, unit: "ms")
                .disabled(config.room == 0)
            ForEach(node.spec.params.filter { ["st", "og", "lt"].contains($0.key) }) { param in
                ParameterRow(param: param, nodeIndex: index, values: node.values, dsp: dsp)
            }
            status.etLocalAudioOnly()
        }
        .onAppear { sync() }
        .onChange(of: node.instance) { _, _ in sync() }
        .onChange(of: latencyValue) { _, _ in sync() }
    }

    private var failed: Bool {
        if case .failed = assets.phase[node.id] { return true }
        return false
    }

    @ViewBuilder private var status: some View {
        let phase = assets.phase[node.id]
        HStack(spacing: 8) {
            Text(phase?.message ?? ETSpeakerVirtualizerAssets.Phase.preparing.message)
                .etFont(size: 12)
                .foregroundStyle(failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if case .ready(let samples, let milliseconds) = phase {
                Text("\(samples) samples / \(String(format: "%.1f", milliseconds)) ms")
                    .etFont(size: 12)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 材料のつまみ。見た目は ParameterRow（MultiChannelPanelView の control）と揃える。
    private func slider(_ title: String, key: String, value: Double,
                        range: ClosedRange<Double>, step: Double, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(title) (\(unit))")
                    .etFont(size: 14)
                    .etRowTitle()
                Spacer(minLength: 4)
                ETValueField(text: ETNumberText.plain(value), label: title,
                             editText: { ETNumberText.draft(value) }) { typed in
                    change([key: ETDesignParam.format(min(max(typed, range.lowerBound), range.upperBound))])
                }
            }
            Slider(value: Binding(get: { value },
                                  set: { change([key: ETDesignParam.format($0)]) }),
                   in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityValue("\(ETNumberText.plain(value)) \(unit)")
        }
    }

    private func change(_ values: [String: String]) {
        guard let slot = dsp.slot(of: node.id), let current = dsp.node(at: slot) else { return }
        dsp.setDesign(current.design.merging(values) { _, new in new }, nodeID: node.id)
    }

    private func sync() {
        guard let slot = dsp.slot(of: node.id), let current = dsp.node(at: slot) else { return }
        ETSpeakerVirtualizerAssets.shared.sync(current)
    }
}
