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

import QuartzCore
import SwiftUI

struct OutputView: View {
    /// PC の鎖を編集している間（PipelineView が渡す）。
    let isRemote: Bool

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var oc = OutputCorrection.shared
    /// AudioIO は丸ごと観測しない（3.3Hz で publish する）。要る値だけ写す。
    @State private var plan = AudioIO.shared.plan
    @State private var canSurround = AudioIO.shared.canSurround

    var body: some View {
        NavigationStack {
            Group {
                if canSurround, !isRemote, let device = oc.device {
                    surround(device)
                } else {
                    OutputCorrectionList(isRemote: isRemote)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onReceive(AudioIO.shared.$plan) { plan = $0 }
        .onReceive(AudioIO.shared.$canSurround) { canSurround = $0 }
    }

    private func surround(_ device: ETOutputCorrectionDevice) -> some View {
        // 鎖が自分で 3 本目より先を使っている。選んだものは覚えたまま、鎖の音をそのまま出す。
        let own = plan.chainLayout
        return List {
            Section {
                SurroundMapView(layout: plan.spatial ? plan.layout : nil)
                    .frame(maxWidth: 360)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
            }
            Section("Surround") {
                if let own {
                    ETChoiceRow(title: "From Chain · \(own.name)", isSelected: true) {}
                }
                Group {
                    ETChoiceRow(title: "None", isSelected: own == nil && oc.surround == nil) {
                        oc.setSurround(nil)
                    }
                    ForEach(ETSurroundStyle.allCases) { style in
                        ETChoiceRow(title: style.name, isSelected: own == nil && oc.surround == style) {
                            oc.setSurround(style)
                        }
                    }
                }
                .disabled(own != nil)
            }
            Section {
                NavigationLink {
                    OutputCorrectionList(isRemote: isRemote)
                } label: {
                    LabeledContent("Output Correction", value: correction(device))
                }
            }
        }
        .etNavigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func correction(_ device: ETOutputCorrectionDevice) -> String {
        guard let preset = oc.preset(for: device.key) else { return "None" }
        return oc.isOn ? ETUserPresetName.leaf(preset) : "Off"
    }
}

/// どこから音が出ているかの図。**見るだけで、触っても何も起きない。**
/// ステレオなら耳元の 2 か所、多チャンネルなら頭のまわりが、その場所の音量で光る。
struct SurroundMapView: View {
    /// nil はステレオ。
    let layout: ETSurroundLayout?

    @State private var glow = Glow()

    /// 前のコマの明るさ。描くたびに書くので、画面を作り直させない入れ物に置く。
    private final class Glow {
        var raw = [Float](repeating: 0, count: 16)
        var shown = [Double](repeating: 0, count: 16)
    }

    private static let canvas = CGSize(width: 280, height: 198)
    private static let floor = CGRect(x: 32, y: 80, width: 216, height: 84)
    private static let ceiling = CGRect(x: 60, y: 19, width: 160, height: 34)

    /// 場所の名前 → 正面から時計回りの角度と、高い所か。
    private static let places: [String: (angle: Double, high: Bool)] = [
        "L": (-30, false), "R": (30, false), "C": (0, false),
        "Ls": (-95, false), "Rs": (95, false), "Lrs": (-146, false), "Rrs": (146, false),
        "Ltf": (-45, true), "Rtf": (45, true), "Ltr": (-135, true), "Rtr": (135, true),
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            let lit = levels()
            Canvas { context, size in
                var g = context
                g.scaleBy(x: size.width / Self.canvas.width, y: size.height / Self.canvas.height)
                draw(g, lit)
            }
        }
        .aspectRatio(Self.canvas, contentMode: .fit)
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel(layout.map { "\($0.name), \($0.channels) channels" } ?? "Stereo")
        .onAppear { ETOutputLevels.shared.setActive(true) }
        .onDisappear { ETOutputLevels.shared.setActive(false) }
    }

    /// いま耳に届いている音の明るさ（0〜1）。消えるときは少し尾を引かせる。
    private func levels() -> [Double] {
        ETOutputLevels.shared.read(at: CACurrentMediaTime() - AudioIO.shared.visualDelay, into: &glow.raw)
        for i in glow.raw.indices {
            let db = 20 * log10(Double(max(glow.raw[i], 1e-6)))
            glow.shown[i] = max(min(1, max(0, (db + 54) / 48)), glow.shown[i] * 0.86)
        }
        return glow.shown
    }

    private func draw(_ g: GraphicsContext, _ lit: [Double]) {
        let ring = GraphicsContext.Shading.color(.secondary.opacity(layout == nil ? 0.15 : 0.3))
        g.stroke(Path(ellipseIn: Self.floor), with: ring, lineWidth: 1)
        if layout != .quad {
            g.stroke(Path(ellipseIn: Self.ceiling), with: ring, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
        drawHead(g)

        guard let layout else {
            dot(g, CGPoint(x: 120, y: 127), lit[0])
            dot(g, CGPoint(x: 160, y: 127), lit[1])
            label(g, "1 L", CGPoint(x: 104, y: 127), .trailing)
            label(g, "2 R", CGPoint(x: 176, y: 127), .leading)
            return
        }
        for (i, name) in layout.places.enumerated() {
            let title = "\(i + 1) \(name)"
            guard let place = Self.places[name] else {
                // LFE は向きが無い。輪の外に置く。
                let box = CGRect(x: 117, y: 181, width: 9, height: 9)
                g.fill(Path(roundedRect: box, cornerRadius: 2), with: .color(.accentColor.opacity(lit[i])))
                g.stroke(Path(roundedRect: box, cornerRadius: 2), with: .color(.secondary.opacity(0.5)))
                label(g, title, CGPoint(x: 131, y: 185.5), .leading)
                continue
            }
            let oval = place.high ? Self.ceiling : Self.floor
            let a = place.angle * .pi / 180
            let at = CGPoint(x: oval.midX + oval.width / 2 * sin(a), y: oval.midY - oval.height / 2 * cos(a))
            dot(g, at, lit[i])
            if place.high || abs(place.angle) == 30 {
                let left = place.angle < 0
                label(g, title, CGPoint(x: at.x + (left ? -15 : 15), y: at.y), left ? .trailing : .leading)
            } else {
                label(g, title, CGPoint(x: at.x, y: at.y + 10), .top)
            }
        }
    }

    private func drawHead(_ g: GraphicsContext) {
        let skin = GraphicsContext.Shading.color(.secondary.opacity(0.45))
        g.fill(Path(ellipseIn: CGRect(x: 128, y: 114, width: 24, height: 24)), with: skin)
        var nose = Path()
        nose.move(to: CGPoint(x: 136, y: 115))
        nose.addLine(to: CGPoint(x: 140, y: 109))
        nose.addLine(to: CGPoint(x: 144, y: 115))
        g.fill(nose, with: skin)
        guard layout != nil else { return }
        for x in [124.0, 152.0] {
            let bud = Path(roundedRect: CGRect(x: x, y: 121, width: 4, height: 10), cornerRadius: 2)
            g.fill(bud, with: .color(.white))
            g.stroke(bud, with: .color(.secondary.opacity(0.6)), lineWidth: 0.8)
        }
    }

    private func dot(_ g: GraphicsContext, _ at: CGPoint, _ level: Double) {
        func circle(_ r: Double) -> Path {
            Path(ellipseIn: CGRect(x: at.x - r, y: at.y - r, width: r * 2, height: r * 2))
        }
        g.fill(circle(6 + 9 * level), with: .color(.accentColor.opacity(0.28 * level)))
        g.fill(circle(5), with: .color(.accentColor.opacity(0.25 + 0.75 * level)))
    }

    private func label(_ g: GraphicsContext, _ text: String, _ at: CGPoint, _ anchor: UnitPoint) {
        g.draw(Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary),
               at: at, anchor: anchor)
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
                Image(systemName: "headphones")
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
