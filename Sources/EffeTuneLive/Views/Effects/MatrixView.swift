//  MatrixView.swift
//  Matrix。入力×出力の格子で経路を入切し（ON）、位相を反転する（Ø）。
//
//  上流は plugins/basics/matrix.js:
//      createUI                  :264-281  表だけを置く
//      _buildMatrixTable         :283-385  ヘッダは Output と Input、升は ON と Ø の 2 つ
//      generateRouting           :161-176  格子を mx へ。入力が外、出力が内の順
//      toggleCellActive          :206-218  切ると位相反転も一緒に落ちる
//      toggleCellPhaseInvert     :222-231  入っている升だけ反転できる
//      _displayChannelCount      :237-243  8 本。8 を超えるものがあれば 16 本
//      updateChannelAvailability :477-520  実際の本数を超えた行と升は薄くする
//  既定の経路は対角 2 本（matrix.js:105-111 の "0011"、params.json の default も同じ）。
//
//  テレメトリ: ETFrameType.channelCount = 9、formatVersion 1、payload は u32 が 1 本。
//  （matrix/kernel.cpp:14-15, 102-108 が書き、matrix.js:445-458 が同じ形を読む）
//  音が通るまで枠は出ない（kernel.cpp:103 が telemetry_channels_ == 0 で戻る）。
//  なので本数が分からないうちは薄くしない。
//
//  経路は Node.design の mx に持つ（DSP/MatrixRoutes.swift）。鎖・プリセット・共有リンク・
//  取り消しはそこから出入りし、カーネルへは EffeTuneDSP.pushParams が渡す。

import SwiftUI

struct MatrixView: View {

    let index: Int
    let node: EffeTuneDSP.Node
    @ObservedObject var dsp: EffeTuneDSP

    /// テレメトリで分かった本数。0 は枠がまだ来ていない。
    @State private var channels = 0

    private static let labelWidth: CGFloat = 52
    private static let headerHeight: CGFloat = 22
    /// 升は ON と Ø の 2 つぶん。押せる面を 44 まで広げるので倍になる。
    private static let cellWidth: CGFloat = ETMetrics.hitTarget * 2

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Stereo のままだと 3 本目より先の升は効かない。
            if node.channelSpec != -2 {
                ETTextActionButton(title: "Use all output channels") {
                    dsp.setRouting(at: index, channelSpec: -2)
                }
                .padding(.bottom, 8)
            }
            grid
            ChannelCountProbe(tap: node.tapId, channels: $channels)
        }
    }

    // MARK: 格子

    private var grid: some View {
        // 経路は文字列から読むので、升ごとに読み直さず 1 回だけ読んで配る。
        let routes = cells
        let size = gridSize(routes)
        let places = dsp.plan.chainLayout?.places ?? []
        return HStack(spacing: 0) {
            // 左の 1 列は固定。横に流れるのは出力側だけ（matrix.js は sticky 指定、
            // matrix.css:66-71 の .matrix-sticky-row）。
            VStack(spacing: 0) {
                Color.clear
                    .frame(width: Self.labelWidth, height: Self.headerHeight)
                caption("Input")
                    .frame(width: Self.labelWidth, height: Self.headerHeight)
                    .overlay(alignment: .bottom) { rule }
                ForEach(Array(0..<size), id: \.self) { input in
                    channelLabel(input, places)
                        .frame(width: Self.labelWidth, height: ETMetrics.hitTarget)
                        .opacity(dim(input) ? 0.5 : 1)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(spacing: 0) {
                    caption("Output")
                        .frame(width: CGFloat(size) * Self.cellWidth, height: Self.headerHeight)
                    // **見えている列だけを作る。**12 本以上だとボタンが 288〜512 個になり、全部を
                    // 並べると開いている間ずっと操作が重い（2026-12-29 実機）。画面に入るのは 4 列ほど。
                    LazyHStack(spacing: 0) {
                        ForEach(Array(0..<size), id: \.self) { output in
                            VStack(spacing: 0) {
                                // 列の見出しは薄くしない。上流が disabled を付けるのは
                                // 行（tr）と升（td）だけで、thead には付けていない（matrix.js:487-519）。
                                channelLabel(output, places)
                                    .frame(width: Self.cellWidth, height: Self.headerHeight)
                                    .overlay(alignment: .bottom) { rule }
                                ForEach(Array(0..<size), id: \.self) { input in
                                    cell(input: input, output: output, routes: routes)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func cell(input: Int, output: Int, routes: ETMatrixRoutes.Routes) -> some View {
        let key = Self.key(input, output)
        let phase = routes[key]
        return HStack(spacing: 0) {
            pad("ON", name: "Input \(input + 1) to output \(output + 1)", on: phase != nil) { toggleActive(key) }
            pad("Ø", name: "Invert phase, input \(input + 1) to output \(output + 1)",
                on: phase == true, heavy: true) { togglePhase(key) }
        }
        .frame(width: Self.cellWidth, height: ETMetrics.hitTarget)
        // 升は押せるままにしておく。上流も薄くするだけで外さない（matrix.js:500-519）。
        .opacity(dim(input) || dim(output) ? 0.5 : 1)
    }

    private func pad(_ label: String, name: String, on: Bool, heavy: Bool = false,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                // 升の幅は固定で広げられないので、文字サイズ設定には追従させず、
                // 大きな文字は長押しの拡大表示で読ませる。
                .font(.system(size: 11, weight: heavy ? .heavy : .bold))
                .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .frame(width: 36, height: 30)
                .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary),
                            in: .rect(cornerRadius: ETMetrics.innerRadius, style: .continuous))
                .frame(width: ETMetrics.hitTarget, height: ETMetrics.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityShowsLargeContentViewer()
        // 「ON」「Ø」だけでは、どの入力から出力への升か分からない。
        .accessibilityLabel(name)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }

    /// サラウンドで回している間は場所の名前を付ける（番号だけだと、どこが鳴るのか分からない）。
    private func channelLabel(_ channel: Int, _ places: [String]) -> some View {
        Text(places.indices.contains(channel) ? "\(channel + 1) \(places[channel])" : "Ch \(channel + 1)")
            .etFont(size: 11)
            .foregroundStyle(.secondary)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .etFont(size: 10, weight: .semibold)
            .tracking(0.6)
            .foregroundStyle(.secondary)
    }

    private var rule: some View {
        Rectangle().fill(.quaternary).frame(height: 1)
    }

    /// 実際の本数を超えた行と升（matrix.js:487-519）。
    private func dim(_ channel: Int) -> Bool { channels > 0 && channel >= channels }

    /// matrix.js:237-243。8 本。入っている経路か実際の本数が 8 を超えたら 16 本。
    /// 7.1.4 で回していて 12 本に収まるなら 12 本（13 本目から先は鳴らない）。
    private func gridSize(_ routes: ETMatrixRoutes.Routes) -> Int {
        var required = channels
        for key in routes.keys {
            required = max(required, Int(key >> 4) + 1, Int(key & 0x0f) + 1)
        }
        if required <= 8 { return 8 }
        return required <= 12 && dsp.plan.chainLayout == .height714 ? 12 : 16
    }

    // MARK: 経路をいじる

    private static func key(_ input: Int, _ output: Int) -> UInt8 {
        UInt8(input << 4 | output)
    }

    /// 入っている経路。鍵は 入力<<4 | 出力、値は位相反転。
    private var cells: ETMatrixRoutes.Routes { ETMatrixRoutes.routes(node.design) }

    /// matrix.js:206-218。切った升は位相反転も落とす。
    private func toggleActive(_ key: UInt8) {
        var next = cells
        if next.removeValue(forKey: key) == nil { next[key] = false }
        update(next)
    }

    /// matrix.js:222-231。入っている升だけ反転できる。
    private func togglePhase(_ key: UInt8) {
        guard let phase = cells[key] else { return }
        var next = cells
        next[key] = !phase
        update(next)
    }

    private func update(_ next: ETMatrixRoutes.Routes) {
        var design = node.design
        design[ETMatrixRoutes.key] = ETMatrixRoutes.text(next)
        dsp.setDesign(design, nodeID: node.id)
    }

    // MARK: 枠を読む

    /// Telemetry を見るのはここだけ。格子ごと 30Hz で作り直さないよう、
    /// 本数が変わったときだけ外へ渡す。
    private struct ChannelCountProbe: View {

        let tap: UInt32
        @Binding var channels: Int

        @ETTelemetryFeed private var telemetry

        var body: some View {
            Color.clear
                .frame(width: 0, height: 0)
                .onAppear { channels = count }
                .onChange(of: count) { _, now in channels = now }
        }

        /// matrix.js:445-458 と同じ門。u32 が 1 本だけ、1..16。
        private var count: Int {
            guard let frame = telemetry.frame(tap: tap, type: .channelCount),
                  frame.matches(version: 1),
                  frame.hasPayload(bytes: 4),
                  let n = frame.payloadView.u32(at: 0),
                  n >= 1, n <= 16 else { return 0 }
            return Int(n)
        }
    }
}
