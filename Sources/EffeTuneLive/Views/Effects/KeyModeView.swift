//  KeyModeView.swift
//  調で音程を動かす 2 種のカード。上流の key-mode-plugin.js（KeyModePlugin）を土台にする 2 つ。
//    Just Intonation（2.21.0）  鳴っている音を、調の純正律へ寄せる
//    Mode Swap（2.23.0）        長調と短調を、主音を変えずに入れ替える
//
//  つまみは生成したものをそのまま並べる（Mode / Key、Mode Swap は Input Mode / Key / Minor Scale）。
//  Mode Swap で Input Mode が Minor の間は Minor Scale を触れなくする（ETParamGate。上流の createUI の refresh）。
//
//  **Auto の間は Key の行に、いま見つけている調を出す**（"A Minor"。まだ無ければ "—"）。
//  上流は Key の選択肢を灰色にして、見つけた調を下の状態行に出す（key-mode-plugin.js の
//  _renderStatusMessage）。Auto で選べない Key を灰色で残すより、その場所に今の調を見せる。
//  調はカーネルが吐く枠（TelemetryFrame の keyStatus）から読む。下の 1 行は遅延だけ。
//
//  **上流は mono と stereo-pair しか受けない**（just_intonation.js:15-19、mode_swap.js:4-8）。
//  All と L / R / 単独の Ch は bypass し、状態行に bypassed と出す。descriptor で段ごと外す
//  （EffeTuneDSP.isChannelBypassed）。
//
//  **Just Intonation は 48 kHz と 96 kHz でしか動かない**（kernel.cpp の prepare。それ以外では
//  preparedSuccessfully が偽で、et_instance_create が 0 を返す）。そのレートでは
//  足せず、足してあった段は作り直しで instance 0 のまま descriptor に載らない（鳴らない）。
//  Mode Swap は 44.1〜384 kHz のどれでも動く。
//
//  図は無いので ETEffectViews.withoutGraph に入れてある。

import SwiftUI

struct KeyModeView: View {
    let index: Int
    let node: EffeTuneDSP.Node
    @ObservedObject var dsp: EffeTuneDSP

    /// 調を自分で見つけているか。Just Intonation は Mode（md）の 2、Mode Swap は Input Mode（im）の 0。
    private var automatic: Bool {
        let (key, auto): (String, Int) = node.spec.type == ETChainEditing.modeSwapType ? ("im", 0) : ("md", 2)
        guard let param = node.spec.params.first(where: { $0.key == key }),
              node.values.indices.contains(param.offset) else { return true }
        return Int(node.values[param.offset].rounded()) == auto
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if EffeTuneDSP.isChannelBypassed(node) {
                Text("Bypassed")
                    .etFont(size: 12, weight: .semibold)
                    .foregroundStyle(.secondary)
            }
            ForEach(node.spec.params) { param in
                if param.key == "ky" && automatic {
                    KeyModeDetectedRow(title: param.label, tapId: node.tapId,
                                       live: node.enabled && !EffeTuneDSP.isChannelBypassed(node))
                } else {
                    ParameterRow(param: param, nodeIndex: index, values: node.values, dsp: dsp)
                }
            }
            if !EffeTuneDSP.isChannelBypassed(node) {
                KeyModeStatusLine(tapId: node.tapId)
            }
        }
    }
}

/// Auto の間の Key の行。名前は ParameterRow の選択肢の行と同じ並びで、値の所に見つけた調。
private struct KeyModeDetectedRow: View {
    let title: String
    let tapId: UInt32
    /// 鳴らしている段か。切ってある・外れている段の枠は古いので調を出さない。
    let live: Bool

    @ObservedObject private var telemetry = Telemetry.shared
    @Environment(\.etGraphOnly) private var graphOnly

    var body: some View {
        if !graphOnly {
            let name = live ? ETKeyStatus(telemetry.frame(tap: tapId, type: .keyStatus))?.keyName : nil
            HStack(spacing: 8) {
                Text(title).etFont(size: 14)
                Spacer(minLength: 8)
                Text(name ?? "—")
                    .etFont(size: 14)
                    .foregroundStyle(name == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(title)
            .accessibilityValue(name ?? "Not detected yet")
        }
    }
}

/// 遅延の 1 行。
private struct KeyModeStatusLine: View {
    let tapId: UInt32

    @ObservedObject private var telemetry = Telemetry.shared
    @Environment(\.etGraphOnly) private var graphOnly

    var body: some View {
        if !graphOnly {
            Text(ETKeyStatus.statusText(ETKeyStatus(telemetry.frame(tap: tapId, type: .keyStatus)),
                                        automatic: false))
                .etFont(size: 12)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}
