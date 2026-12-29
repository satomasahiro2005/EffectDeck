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
    /// 自分のもののうち、ここで使えるもの。中身を読んで調べるので、描くたびには作らない。
    @State private var mine: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    SurroundLevels(plan: plan)
                }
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
        }
        .onReceive(AudioIO.shared.$plan) { plan = $0 }
        .onChange(of: store.names, initial: true) { _, names in
            mine = names.filter { oc.canSurround(preset: $0) }
        }
    }

    private func row(_ pick: ETSurroundPick, about: String = "") -> some View {
        ETPickRow(title: pick.title, about: about, isSelected: oc.surroundOn && oc.surround == pick) {
            oc.setSurround(pick)
        }
    }
}

/// 出口のチャンネルごとの音量。棒の色はレベルメーター（MeterView）と同じ。
///
/// **棒はいつも 7.1.4 の 12 本ぶん並べる。**本数に合わせて増減させると、切り替えて聴き比べるたびに
/// 下の一覧がずれる。使っていない所は名前を薄くし、番号を付けない。
struct SurroundLevels: View {
    let plan: ETOutputPlan

    @State private var meter = Meter()

    /// 前のコマの値。描くたびに書くので、画面を作り直させない入れ物に置く。
    private final class Meter {
        var raw = [Float](repeating: 0, count: 16)
        var shown = [Double](repeating: -60, count: 16)   // floorDB
        var last = 0.0
    }

    private static let columns = ETSurroundLayout.height714.places
    private static let floorDB = -60.0
    private static let barHeight: CGFloat = 72

    var body: some View {
        // チャンネルの番号（0 始まり）→ どの棒か。4.0 は 3・4 本目が Ls・Rs に当たる。
        let used: [Int] = plan.spatial
            ? (plan.layout?.places ?? []).compactMap { Self.columns.firstIndex(of: $0) }
            : Array(0..<min(plan.outputs, Self.columns.count))
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            let levels = advance()
            Canvas { context, size in
                let step = size.width / CGFloat(Self.columns.count), width = min(14, step - 6)
                for (column, name) in Self.columns.enumerated() {
                    let channel = used.firstIndex(of: column)
                    let mid = step * (CGFloat(column) + 0.5)
                    let track = CGRect(x: mid - width / 2, y: 0, width: width, height: Self.barHeight)
                    context.fill(Path(roundedRect: track, cornerRadius: 2), with: ETGraphShading.grid)
                    if let channel {
                        let height = Self.barHeight * (1 - levels[channel] / Self.floorDB)
                        if height > 0.5 {
                            let bar = CGRect(x: track.minX, y: track.maxY - height, width: width, height: height)
                            context.fill(Path(roundedRect: bar, cornerRadius: 2), with: ETGraphShading.curve)
                        }
                        context.draw(label("\(channel + 1)"), at: CGPoint(x: mid, y: Self.barHeight + 9))
                    }
                    context.draw(label(name).foregroundStyle(channel == nil ? .quaternary : .secondary),
                                 at: CGPoint(x: mid, y: Self.barHeight + 21))
                }
            }
        }
        .frame(height: Self.barHeight + 28)
        .onAppear { ETOutputLevels.shared.setActive(true) }
        .onDisappear { ETOutputLevels.shared.setActive(false) }
        .accessibilityElement()
        .accessibilityLabel("Channel levels")
        .accessibilityValue("\(used.count) channels")
    }

    private func label(_ text: String) -> Text {
        Text(text).font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary)
    }

    /// いま耳に届いている音の大きさ（dB）。落ちる速さはレベルメーターと同じ。
    private func advance() -> [Double] {
        let now = CACurrentMediaTime() - AudioIO.shared.displayDelay
        // 初めて描くときと、遅れの見積もりが変わって時刻が飛んだときは、1 コマぶんだけ見る。
        let elapsed = now - meter.last
        let span = elapsed > 0 && elapsed < 0.5 ? elapsed : 0.04
        meter.last = now
        ETOutputLevels.shared.read(after: now - span, upTo: now, into: &meter.raw)
        for i in meter.raw.indices {
            let db = ETdB.fromAmplitude(meter.raw[i], floor: Self.floorDB)
            let fallen = meter.shown[i] - LevelMeterView.fallRate * span
            meter.shown[i] = min(0, max(db, fallen, Self.floorDB))
        }
        return meter.shown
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
