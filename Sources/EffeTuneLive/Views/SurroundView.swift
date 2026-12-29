//  SurroundView.swift
//  AirPods Spatial Audio に掛けるプリセットを選ぶ画面と、AirPods を初めてつないだときの案内。
//
//  **並ぶのはプリセット。**同梱の 4 つ（ETSpatialPresets）と、自分で保存したもののうち 3 本目より先を
//  使うもの。前は同梱の 4 つだけの決め打ちで、プリセットの一覧にも無く、自分で作ったものは
//  選べなかった。ステレオのものは選んでも広がらないので並べない。
//
//  選ぶのは 1 つだけで、AirPods と、本物の多チャンネル出力とで別に持つ（OutputSurround）。出力補正とも
//  別の行にする。前は 1 つの行に両方を入れて、押すたびに階層を潜る形になっていた。

import QuartzCore
import SwiftUI

/// **選んでも閉じない。**鳴らしたまま順に押して聴き比べる。
struct SurroundView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var surround = OutputSurround.shared
    @ObservedObject private var store = PresetStore.shared
    /// AudioIO は丸ごと観測しない（3.3Hz で publish する）。要る値だけ写す。
    @State private var plan = AudioIO.shared.plan
    @State private var state = AudioIO.shared.spatialState
    @State private var fromChain = AudioIO.shared.fromChain
    /// 自分のもののうち、ここで使えるものと、その並び。中身を読んで調べるので、描くたびには作らない。
    @State private var mine: [String: ETSurroundLayout] = [:]

    var body: some View {
        NavigationStack {
            List {
                // 選んだものが聞こえない間だけ、どうすればよいかを 1 行で出す。
                if let hint {
                    Section { Label(hint, systemImage: "airpods.pro").font(.footnote) }
                }
                Section {
                    // 切ってあって、鎖が自分で広げている間は、その音が出ている。選べばこちらが鳴り、鎖は休む。
                    if let fromChain {
                        LabeledContent(fromChain) {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                                .accessibilityLabel("Playing")
                        }
                    }
                    ETPickRow(title: "Off", isSelected: !surround.isOn) { surround.setOn(false) }
                }
                Section("System Presets") {
                    ForEach(ETSpatialPresets.all) { row(.system($0.name), layout: .height714, about: $0.about) }
                }
                // **まだ無くても見出しは出す。**自分で作ったものも並ぶと分かるように。
                if mine.isEmpty {
                    Section("User Presets") {
                        Text("No user presets with 3 or more channels")
                            .etFont(size: 13)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(ETOutputCorrectionForm.presetFolders(mine.keys.sorted()), id: \.name) { folder in
                    Section(folder.name.isEmpty ? "User Presets" : "User Presets · " + folder.name) {
                        ForEach(folder.items, id: \.self) { row(.user($0), layout: mine[$0]) }
                    }
                }
                Section { SurroundLevels(plan: plan) }
            }
            .etNavigationTitle(state == .speakers ? ETSpatialPresets.speakersTitle : ETSpatialPresets.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        // 開いている間は、コントロールセンターで空間オーディオを入れられる形で出す（ETOutputSituation.unlocks）。
        .onAppear { AudioIO.shared.setSpatialScreen(open: true) }
        .onDisappear { AudioIO.shared.setSpatialScreen(open: false) }
        .onReceive(AudioIO.shared.$plan) { plan = $0 }
        .onReceive(AudioIO.shared.$spatialState) { state = $0 }
        .onReceive(AudioIO.shared.$fromChain) { fromChain = $0 }
        .onChange(of: store.revision, initial: true) {
            mine = store.names.reduce(into: [:]) { $0[$1] = surround.layout(of: .user($1)) }
        }
    }

    private var hint: String? {
        switch state {
        case .off: return "Turn on Spatial Audio in Control Center while this screen is open"
        case .away: return "Connect AirPods or a multichannel output to hear it"
        case .on, .speakers: return nil
        }
    }

    /// いまのスピーカーの本数に合わないものは、説明の代わりに要る本数を出す。選ぶのは止めない
    /// （本数の合う機器につなげば掛かる）。
    private func row(_ pick: ETSurroundPick, layout: ETSurroundLayout?, about: String = "") -> some View {
        let lacking = state == .speakers && layout?.fits(plan.channels) == false ? layout?.requirement : nil
        return ETPickRow(title: pick.title, about: lacking ?? about,
                         isSelected: surround.isOn && surround.pick == pick) {
            surround.select(pick)
        }
    }
}

/// 出口のチャンネルごとの音量。**レベルメーター（LevelMeterView）と同じ部品を、同じ設定で使う。**
/// 一覧の下に置く。段の数が替わっても、選んでいる途中の行がずれない。
///
/// **2ch で出している間も 7.1.4 の 12 段で出す。**ここは多チャンネルを選ぶ画面なので、L と R だけだと
/// 何のメーターか分からない。鳴っていない場所は空のまま並べる。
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
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            LevelMeterView.meter(channels())
        }
        .onAppear { ETOutputLevels.shared.setActive(true) }
        .onDisappear { ETOutputLevels.shared.setActive(false) }
    }

    /// いま耳に届いている音の大きさ。棒の落ち方はレベルメーターと同じ。
    private func channels() -> [ETMeterChannel] {
        let now = CACurrentMediaTime() - AudioIO.shared.displayDelay
        // 初めて描くときと、遅れの見積もりが変わって時刻が飛んだときは、1 コマぶんだけ見る。
        let elapsed = now - meter.last
        let span = elapsed > 0 && elapsed < 0.5 ? elapsed : 0.04
        meter.last = now
        ETOutputLevels.shared.read(after: now - span, upTo: now, into: &meter.peaks)
        let layout = plan.layout ?? (plan.channels > 2 ? nil : .height714)
        let count = min(layout?.channels ?? plan.channels, meter.peaks.count)
        return (0..<count).map { ch in
            let db = ETdB.fromAmplitude(meter.peaks[ch], floor: LevelMeterView.floorDB)
            meter.bars[ch] = max(db, meter.bars[ch] - LevelMeterView.fallRate * span, LevelMeterView.floorDB)
            return ETMeterChannel(id: ch, label: LevelMeterView.label(ch, of: count, layout: layout),
                                  levelDB: meter.bars[ch], peakDB: db,
                                  clipped: meter.peaks[ch] > 1)
        }
    }
}

/// AirPods を初めてつないだときの案内。1 回だけ出す（OutputSurround.isOffered）。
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
