//  OutputCorrectionView.swift
//  出力補正（Output Correction）の一覧と、出力先 1 台の選ぶ画面。
//
//  入口は 2 つで、どちらも開いた画面の NavigationStack の中へ押して進む（ここでは包まない）。
//    - 鎖の下の行 → 出力先の画面（OutputView）。空間オーディオが効かない出力先では、この一覧が
//      そのまま出力先の画面になる
//    - Presets のシートの Output Correction の行
//
//  前は Presets のシートの中の節で直に選ばせていた。そこではプリセットの行を押すと鎖ごと
//  読み込まれる（Presets の本来の動き）ので、補正を選ぶつもりで使う人の鎖を置き換えてしまう。
//  **ここには main の鎖へ何かを読み込む操作を置かない。**できるのは出力先ごとの紐付けだけ。
//
//  入切は、割り当てがあるときだけ一覧の頭に出す（前は鎖の下の行の電源が持っていた）。
//
//  行は「どの出力先にどの補正か」を読む場所なので、目立つ字はプリセットの名前にし、出力先は 2 行目。
//
//  **AudioIO は観測しない**（3.3Hz で publish する）。いまの出力先も紐付けも
//  OutputCorrection が publish しているものを読む。

import SwiftUI

/// 出力補正の中身。**NavigationStack を持たない。**Presets のシートからはその NavigationStack の中へ
/// 押して進む形で出すので、ここで包むと入れ子になる。題はここで付ける（どちらの出し方でも同じ）。
struct OutputCorrectionList: View {
    @ObservedObject private var oc = OutputCorrection.shared
    @ObservedObject private var store = PresetStore.shared
    /// 出力先の絵の枠。文字サイズに合わせて広げる（既定のサイズでは 30pt のまま）。
    @ScaledMetric(relativeTo: .title3) private var iconWidth: CGFloat = 30
    /// 大きい文字サイズでだけ、長い Bluetooth 機器名と要約の折り返しを許す。
    @Environment(\.dynamicTypeSize) private var typeSize

    /// PC の鎖を編集している間（PipelineView・PresetsView が渡す）。補正は外してあるので、
    /// いまの出力先を「使っている」とは出さず、紐付けてあれば他の出力先と同じ並びに置く。
    let isRemote: Bool
    /// AirPods の画面の Output Correction から来たとき。行からその画面へ戻さず、補正だけを選ばせる。
    let correctionOnly: Bool

    init(isRemote: Bool = false, correctionOnly: Bool = false) {
        self.isRemote = isRemote
        self.correctionOnly = correctionOnly
    }

    /// いま使っている出力先。まだ落ち着いた出力先が無い・リモート中は nil。
    private var current: ETOutputCorrectionDevice? { isRemote ? nil : oc.device }

    /// 内蔵スピーカー。**いつも並べる。**どの端末にもあり、イヤホンを挿した状態で初めて開いても
    /// 「スピーカーはつながないと設定できないのか」と読まれないように。名前は紐付けに残った名前があればそれ。
    private static let speakerKey = "speaker"

    /// 並べる出力先。いまの出力先を先頭に、次に内蔵スピーカー（いまの出力先でなければ）、続けて
    /// つないだことのある他の出力先。**外れても消さない**（本人、2026-12-29）。
    private var devices: [ETOutputCorrectionDevice] {
        let key = current?.key
        let known = oc.known.map(\.device)
        let speaker = known.first { $0.key == Self.speakerKey }
            ?? ETOutputCorrectionDevice(key: Self.speakerKey, name: "Speaker", kind: "speaker")
        let others = known.filter { $0.key != key && $0.key != Self.speakerKey }
        return (current.map { [$0] } ?? []) + (key == Self.speakerKey ? [] : [speaker]) + others
    }

    var body: some View {
        List {
            // 切っても割り当ては覚えている。割り当てが無いうちは切るものも無いので出さない。
            if !oc.bindings.isEmpty {
                Section {
                    Toggle("Output Correction", isOn: Binding(get: { oc.isOn }, set: { oc.setOn($0) }))
                }
            }
            Section {
                ForEach(devices, id: \.key) { d in
                    let isCurrent = d.key == current?.key
                    // いまの出力先と内蔵スピーカーは一覧から外せない。
                    let stays = d.key == oc.device?.key || d.key == Self.speakerKey
                    // 選ぶ画面はさらに押して進む。どちらの出し方でも、外側の NavigationStack に積まれる。
                    NavigationLink {
                        // AirPods は、外れている間もつないでいるときと同じ画面。
                        if !correctionOnly, !isRemote, oc.canSurround(d.key) {
                            OutputSurroundView(device: d, fromList: true)
                        } else {
                            OutputCorrectionChooser(device: d, removable: !stays)
                        }
                    } label: {
                        deviceRow(d, isCurrent: isCurrent)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if !stays {
                            Button("Remove", role: .destructive) { oc.forget(d) }
                        }
                    }
                }
            }
        }
        .etNavigationTitle("Output Correction")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 出力先 1 台の行。1 行目が広げ方とプリセット（無ければ灰色の None）、2 行目が出力先、
    /// 紐付けがあれば 3 行目に中身のエフェクトの名前。いまの出力先には右に In use。
    private func deviceRow(_ d: ETOutputCorrectionDevice, isCurrent: Bool) -> some View {
        let preset = oc.preset(for: d.key)
        // 中身は PresetStore の形をその場で読む。oc.bindings は名前だけなので、上書きにも付いていく
        // （PresetStore は書くたびに publish するので、この画面も読み直される）。
        let summary = preset.map { ETOutputCorrectionForm.summary(store.load($0)) } ?? ""
        let chosen = [oc.surround(for: d.key)?.name, preset.map(ETUserPresetName.leaf)]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 12) {
            Image(systemName: ETOutputDevice.symbol(for: d, canSurround: oc.canSurround(d.key)))
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: iconWidth)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                if !chosen.isEmpty {
                    Text(chosen)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                } else {
                    Text("None")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                Text(d.name)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                if !summary.isEmpty {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                }
            }

            Spacer(minLength: 8)

            // 状態の札。説明ではなく、どの行がいま鳴っている出力先かを示す。
            if isCurrent {
                Text("In use")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// 出力先 1 台のプリセットを選ぶ画面。None を先頭に、ユーザープリセットを Presets のシートと同じ
/// フォルダの束ね方で並べる（前は `フォルダ/名前` の字を 1 本の平らな一覧に並べていて、探しにくかった）。
/// 選ぶと紐付けて戻る。選ぶのは紐付けだけで、main の鎖には触らない。切のときも選べる（鳴らすのは入のときだけ）。
/// 戻るのは dismiss で、押して進んだ画面なので 1 段だけ戻る（Presets から入ったときも Presets のシートは閉じない）。
struct OutputCorrectionChooser: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var oc = OutputCorrection.shared
    @ObservedObject private var store = PresetStore.shared
    let device: ETOutputCorrectionDevice
    /// 一覧から外せるか。None は割り当てを外すだけで、行は残る。
    let removable: Bool

    var body: some View {
        let selected = oc.preset(for: device.key)
        List {
            Section {
                choice("None", isSelected: selected == nil) { pick(nil) }
            }
            ForEach(ETOutputCorrectionForm.presetFolders(store.names), id: \.name) { folder in
                Section {
                    ForEach(folder.items, id: \.self) { full in
                        choice(ETUserPresetName.leaf(full), isSelected: selected == full) { pick(full) }
                    }
                } header: {
                    // フォルダに入っていないものは見出しを付けない（Presets でも見出しの上に並ぶ）。
                    if !folder.name.isEmpty { Text(folder.name) }
                }
            }
            if removable {
                Section {
                    Button("Remove", role: .destructive) {
                        oc.forget(device)
                        dismiss()
                    }
                    .font(.body)
                }
            }
        }
        .etNavigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func choice(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        ETPickRow(title: title, isSelected: isSelected, action: action)
    }

    /// 紐付けて（nil なら外して）戻る。
    private func pick(_ preset: String?) {
        oc.bind(device, preset: preset)
        // 選んだのに鳴らない、を作らない。既定は切で、入切は 1 つ手前の画面にある。
        if preset != nil, oc.device?.key == device.key { oc.setOn(true) }
        dismiss()
    }
}

/// 1 つだけ選ぶ一覧の 1 行。選んでいるものに印。
struct ETPickRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        // **List の中の Button は字を tint で塗る**（中の Text に .primary を付けても負ける）。
        // 全部が青いとリンクの並びに見えるので、tint を字の色にして、印だけアクセントで塗る。
        .tint(.primary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
