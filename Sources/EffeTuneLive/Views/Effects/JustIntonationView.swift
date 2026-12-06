//  JustIntonationView.swift
//  Just Intonation（鳴っている音を、選んだ調の純正律へ寄せる）。上流 2.21.0 で入った。
//
//  つまみは生成したものをそのまま並べる（Key / Mode。just_intonation.js の createUI と同じ）。
//  専用の画面にしたのは、効かない状態を出すためだけ（BassExtenderView と同じ）。
//
//  **上流は mono と stereo-pair しか受けない**（just_intonation.js:15-19）。All と L / R /
//  単独の Ch は bypass し、状態行に bypassed と出す（:52-60）。descriptor で段ごと外す
//  （EffeTuneDSP.isChannelBypassed）。
//
//  **48 kHz と 96 kHz でしか動かない**（kernel.cpp の prepare。それ以外では
//  preparedSuccessfully が偽で、et_instance_create が 0 を返す）。そのレートでは
//  足せず、足してあった段は作り直しで instance 0 のまま descriptor に載らない（鳴らない）。
//
//  テレメトリは検証用（資産で入力を差し替えたとき）だけ。図は無いので
//  ETEffectViews.withoutGraph に入れてある。

import SwiftUI

struct JustIntonationView: View {
    let index: Int
    let node: EffeTuneDSP.Node
    @ObservedObject var dsp: EffeTuneDSP

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if EffeTuneDSP.isChannelBypassed(node) {
                Text("Bypassed")
                    .etFont(size: 12, weight: .semibold)
                    .foregroundStyle(.secondary)
            }
            ForEach(node.spec.params) { param in
                ParameterRow(param: param, nodeIndex: index, values: node.values, dsp: dsp)
            }
        }
    }
}
