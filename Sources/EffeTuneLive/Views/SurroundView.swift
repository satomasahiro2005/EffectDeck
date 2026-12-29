//  SurroundView.swift
//  AirPods Spatial Audio に掛けるプリセットを選ぶ画面と、AirPods を初めてつないだときの案内。
//
//  **並ぶのはプリセット。**同梱の 4 つ（ETSpatialPresets）と、自分で保存したもののうち 3 本目より先を
//  使うもの。前は同梱の 4 つだけの決め打ちで、プリセットの一覧にも無く、自分で作ったものは
//  選べなかった（本人「変すぎる」、2026-12-29）。ステレオのものは選んでも広がらないので並べない。
//
//  選ぶのは 1 つだけで、出力先ごとには分けない。出力補正とも別の行にする。前は 1 つの行に両方を
//  入れて、押すたびに階層を潜る形になっていた（本人「操作がややこしい」）。

import QuartzCore
import SwiftUI

/// **選んでも閉じない。**鳴らしたまま順に押して聴き比べる。
struct SurroundView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var oc = OutputCorrection.shared
    @ObservedObject private var store = PresetStore.shared
    /// AudioIO は丸ごと観測しない（3.3Hz で publish する）。要る値だけ写す。
    @State private var plan = AudioIO.shared.plan
    @State private var state = AudioIO.shared.spatialState
    @State private var showsHelp = false
    /// 自分のもののうち、ここで使えるもの。中身を読んで調べるので、描くたびには作らない。
    @State private var mine: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section { status }
                Section { SurroundLevels(plan: plan) }
                Section {
                    // 鎖が自分で 3 本目より先を使っている間は、その音が出ている。**選ぶのは止めない。**
                    // 鎖で直して保存したものを、そのまま続けて選べるように（鎖をステレオに替えると効く）。
                    if plan.spatial, let own = plan.chainLayout {
                        LabeledContent("From Chain · \(own.name)") {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                                .accessibilityLabel("Playing")
                        }
                    }
                    ETPickRow(title: "Off", isSelected: !oc.surroundOn) { oc.setSurroundOn(false) }
                }
                Section("System Presets") {
                    ForEach(ETSpatialPresets.all) { row(.system($0.name), about: $0.about) }
                }
                ForEach(ETOutputCorrectionForm.presetFolders(mine), id: \.name) { folder in
                    Section(folder.name.isEmpty ? "User Presets" : folder.name) {
                        ForEach(folder.items, id: \.self) { row(.user($0)) }
                    }
                }
            }
            .etNavigationTitle(ETSpatialPresets.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(isPresented: $showsHelp) { SpatialTipsView() }
        }
        .onReceive(AudioIO.shared.$plan) { plan = $0 }
        .onReceive(AudioIO.shared.$spatialState) { state = $0 }
        .onChange(of: store.names, initial: true) { _, names in
            mine = names.filter { oc.canSurround(preset: $0) }
        }
    }

    /// いまの様子と、次にすること。ホームの ConnectBanner と同じ並び。
    /// **いつも出し、高さも変えない。**切り替えて聴き比べている間に下の一覧をずらさない。
    private var status: some View {
        let (title, instruction) = switch state {
        case .away: ("AirPods not connected", "Connect AirPods to hear it.")
        case _ where !plan.spatial: ("Spatial Audio is off", "Choose a preset below to turn it on.")
        case .off: ("Spatial Audio is off", "Turn it on in Control Center while EffectDeck is open.")
        case .on: ("Spatial Audio is on", "Choose Fixed or Head Tracked in Control Center while EffectDeck is open.")
        }
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "airpods.pro")
                .etFont(size: 20)
                .foregroundStyle(.tint)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .etFont(size: 15, weight: .semibold)
                Text(instruction)
                    .etFont(size: 12)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
            }
            Spacer(minLength: 4)
            Button("Help") { showsHelp = true }
                .etFont(size: 13, weight: .semibold)
                .buttonStyle(.bordered)
        }
    }

    private func row(_ pick: ETSurroundPick, about: String = "") -> some View {
        ETPickRow(title: pick.title, about: about, isSelected: oc.surroundOn && oc.surround == pick) {
            oc.setSurround(pick)
        }
    }
}

/// 出口のチャンネルごとの音量。**レベルメーター（LevelMeterView）と同じ部品を、同じ設定で使う。**
///
/// ステレオのときも 7.1.4 の 12 段のまま出す。段が増減すると、切り替えて聴き比べるたびに下の一覧がずれる。
struct SurroundLevels: View {
    let plan: ETOutputPlan

    @State private var meter = Meter()

    /// 前のコマの値。描くたびに書くので、画面を作り直させない入れ物に置く。
    private final class Meter {
        var peaks = [Float](repeating: 0, count: 16)
        var bars = [Double](repeating: -200, count: 16)
        var last = 0.0
    }

    var body: some View {
        let layout = (plan.spatial ? plan.layout : nil) ?? .height714
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            LevelMeterView.meter(channels(layout), rowHeight: LevelMeterView.denseRowHeight)
        }
        .onAppear { ETOutputLevels.shared.setActive(true) }
        .onDisappear { ETOutputLevels.shared.setActive(false) }
    }

    /// いま耳に届いている音の大きさ。棒の落ち方はレベルメーターと同じ。
    private func channels(_ layout: ETSurroundLayout) -> [ETMeterChannel] {
        let now = CACurrentMediaTime() - AudioIO.shared.displayDelay
        // 初めて描くときと、遅れの見積もりが変わって時刻が飛んだときは、1 コマぶんだけ見る。
        let elapsed = now - meter.last
        let span = elapsed > 0 && elapsed < 0.5 ? elapsed : 0.04
        meter.last = now
        ETOutputLevels.shared.read(after: now - span, upTo: now, into: &meter.peaks)
        let labels = LevelMeterView.placeLabels[layout] ?? []
        return labels.indices.map { ch in
            let db = ETdB.fromAmplitude(meter.peaks[ch], floor: LevelMeterView.floorDB)
            meter.bars[ch] = max(db, meter.bars[ch] - LevelMeterView.fallRate * span, LevelMeterView.floorDB)
            return ETMeterChannel(id: ch, label: labels[ch], levelDB: meter.bars[ch], peakDB: db,
                                  clipped: meter.peaks[ch] > 1)
        }
    }
}

/// AirPods を初めてつないだときの案内。1 回だけ出す（OutputCorrection.surroundOffered）。
struct SurroundBanner: View {
    let symbol: String
    let turnOn: () -> Void
    let close: () -> Void
    @ObservedObject private var oc = OutputCorrection.shared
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
                    Text(ETSpatialPresets.title)
                        .etFont(size: 15, weight: .semibold)
                    Text(oc.device?.name ?? "AirPods")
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
