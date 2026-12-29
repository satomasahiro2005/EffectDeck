//  OutputView.swift
//  鎖の下（線の下）の行と、そこから開く出力先の画面。
//
//  **線の上は鎖、線の下は出力先。**プリセットで替わるのは線の上だけで、広げ方（ETSurroundStyle）と
//  出力補正は出力先ごとに覚える。前は広げ方を「足すもの」として並べていたが、選ぶのは 1 つだけで、
//  足すと前のものと二重に掛かり、鎖ごと替えると消えた。トグルを別に置く形は、鎖とどちらが
//  勝つのかが読めなかった（本人）。
//
//  よく触るのは広げ方なので上に大きく、一度決めたら触らない出力補正は下に 1 行だけ置く。
//  空間オーディオが効かない出力先（スピーカーなど）では、出力補正の一覧をそのまま出す。
//
//  チャンネルの位置の図は置かない。付けてみたが、位置が見えても選ぶ助けにならなかった（本人、2026-12-29）。

import SwiftUI

struct OutputView: View {
    /// PC の鎖を編集している間（PipelineView が渡す）。
    let isRemote: Bool

    @Environment(\.dismiss) private var dismiss
    /// 広げ方を選べる出力先なら、一覧でなくその画面から始める。開いている間は、外れても替えない。
    @State private var device: ETOutputCorrectionDevice?

    init(isRemote: Bool) {
        self.isRemote = isRemote
        let oc = OutputCorrection.shared
        _device = State(initialValue: oc.device.flatMap { oc.canSurround($0.key) ? $0 : nil })
    }

    var body: some View {
        NavigationStack {
            Group {
                if let device, !isRemote {
                    OutputSurroundView(device: device, fromList: false)
                } else {
                    OutputCorrectionList(isRemote: isRemote)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// 広げ方を選べる出力先（AirPods）の画面。**外れている間も同じ画面**で、選んだものは次につないだときに効く。
struct OutputSurroundView: View {
    let device: ETOutputCorrectionDevice
    /// 出力先の一覧から来たか。
    let fromList: Bool

    @ObservedObject private var oc = OutputCorrection.shared
    /// AudioIO は丸ごと観測しない（3.3Hz で publish する）。要る値だけ写す。
    @State private var plan = AudioIO.shared.plan
    @State private var canSurround = AudioIO.shared.canSurround

    var body: some View {
        // 鎖が自分で 3 本目より先を使っている。選んだものは覚えたまま、鎖の音をそのまま出す。
        let own = plan.chainLayout
        let style = oc.surround(for: device.key)
        // つないでいるのに、iOS の空間オーディオが切ってある。選んでも効かない。
        let flat = oc.device?.key == device.key && !canSurround
        List {
            Section("Surround") {
                if let own {
                    ETPickRow(title: "From Chain · \(own.name)", isSelected: true) {}
                }
                Group {
                    ETPickRow(title: "None", isSelected: own == nil && style == nil) {
                        oc.setSurround(nil, for: device)
                    }
                    ForEach(ETSurroundStyle.allCases) { s in
                        ETPickRow(title: s.name, isSelected: own == nil && style == s) {
                            oc.setSurround(s, for: device)
                        }
                    }
                }
                .disabled(own != nil || flat)
            }
            Section {
                NavigationLink {
                    // 一覧から来たときは、一覧へ戻さずにこの 1 台のプリセットを選ばせる。
                    if fromList {
                        OutputCorrectionChooser(device: device, removable: false)
                    } else {
                        OutputCorrectionList(correctionOnly: true)
                    }
                } label: {
                    LabeledContent("Output Correction", value: correction)
                }
            }
        }
        .etNavigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(AudioIO.shared.$plan) { plan = $0 }
        .onReceive(AudioIO.shared.$canSurround) { canSurround = $0 }
    }

    private var correction: String {
        guard let preset = oc.preset(for: device.key) else { return "None" }
        return oc.isOn ? ETUserPresetName.leaf(preset) : "Off"
    }
}

/// 鎖の下の行。大きい字は音の行き先、小さい字はそこへの出し方と出力補正。押すと OutputView。
struct OutputRow: View {
    let output: ETOutputRowText
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: open) {
            Card {
                // 値は EffectCardView.header の写し。片方だけ変えると、並んだ札で名前の位置がずれる。
                HStack(spacing: 6) {
                    Image(systemName: output.symbol)
                        .etFont(size: 17, weight: .medium)
                        .foregroundStyle(.tint)
                        .frame(width: ETMetrics.hitTarget, height: ETMetrics.hitTarget)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(output.name)
                            .etFont(size: 16, weight: .semibold)
                            .foregroundStyle(.primary)
                            .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        Text(output.detail)
                            .etFont(size: 11)
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    }
                    Spacer(minLength: 4)
                    // 灰色にしない。カードの畳んだ山形と同じ色だと「開くと中身が出る」に見える。
                    Image(systemName: "chevron.right")
                        .etFont(size: 15, weight: .semibold)
                        .foregroundStyle(.tint)
                        .frame(width: 34, height: 34)
                }
                .padding(.leading, 2)
                .padding(.trailing, 4)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(output.name)
        .accessibilityValue(output.detail)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .accessibilityIdentifier("output-row")
    }
}

/// AirPods を初めてつないだときの案内。1 回だけ出す（OutputCorrection.surroundOffered）。
struct SurroundBanner: View {
    let device: String
    let symbol: String
    let turnOn: () -> Void
    let close: () -> Void
    /// 大きい文字サイズでは縦に積む（BypassBanner と同じ）。
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(spacing: 12))
        Card {
            layout {
                Image(systemName: symbol)
                    .etFont(size: 20)
                    .foregroundStyle(.tint)
                    .frame(width: stacked ? nil : 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Surround")
                        .etFont(size: 15, weight: .semibold)
                    Text(device)
                        .etFont(size: 12)
                        .foregroundStyle(.secondary)
                        .lineLimit(stacked ? 3 : 1)
                }
                if !stacked { Spacer(minLength: 4) }
                Button(action: turnOn) {
                    Text("Turn On")
                        .etFont(size: 13, weight: .semibold)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                Button(action: close) {
                    Image(systemName: "xmark")
                        .etFont(size: 13, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: ETMetrics.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
