//  ChainMinimap.swift
//  2列のときの左の一覧。REAPERのFX chainの左の欄にあたる。
//
//  鎖の1行（エフェクトかSection）につき1行。**高さは全部同じ44pt**（Listの詰めた行の高さ）で、
//  名前だけを出す。右は鎖を全部開いて並べているので、ここは「どこに何があるか」と「動かす」の場所。
//
//    - 行を押すと、右がそのカードへその場で飛ぶ（動かさない。動かすと通り道の図が全部起きる）
//    - 右で見えているカードの行は地に色が付く
//    - 並べ替えはここだけ（ListのonMove。長押しで掴む）。右の長押しは2列では切ってある
//    - ピッカーからつまんだものは行の間へ落とせる（onInsert）
//    - 頭の電源はカードの電源と同じもの。別の入切を持たない
//    - Level Meterの行だけ、クリップしたときに行の右端へOVERLOADの札を出す（カードと同じ決め方）
//    - 一番下に出力補正の行（右の鎖の下の行と同じもの）。鎖の項目ではないので掴めない。
//      落としたものは鎖の末尾へ（右の出力補正の行と同じ）
//    - その下の空きは末尾の帯（ETMinimapTail）が埋め、落としたものは鎖の末尾へ（右の末尾の帯と同じ）
//
//  行の並びは右と同じrowsから作る（PipelineView.minimapItems）。
//  onMoveの数え方がそのままmove(_:to:)の数え方になる。

import SwiftUI
import UniformTypeIdentifiers

/// 左の一覧の1行ぶん。PipelineViewのrowsから作る。
struct ETMinimapItem: Identifiable, Equatable {
    let id: UUID
    /// 鎖の中の位置。入切を書くのに使う。
    let index: Int
    let name: String
    let isSection: Bool
    /// Sectionの配下。字下げする。
    let indented: Bool
    let enabled: Bool
    /// 音が通らない（自分が切ってある、またはSectionに止められている）。薄く出す。
    let muted: Bool
    /// Level Meterのときだけ、棒を読むtap。
    let levelTap: UInt32?
    /// 音量に追従している。名前の隣にスピーカーの印を出す（カードの頭と同じ）。
    var follows: Bool = false
}

/// 左の一覧の行に付ける身元。**右のカードの身元（UUID）と型を分ける。**
/// 右のscrollTo(UUID)が左の行に当たらないように。
struct ETMinimapID: Hashable {
    let id: UUID
}

struct ChainMinimap: View {
    let items: [ETMinimapItem]
    let dsp: EffeTuneDSP
    let viewport: ETChainViewport
    /// 右の出力補正の行の身元。nilなら出さない（PCの鎖を編集している間。右も出していない）。
    let correction: UUID?
    /// AirPods Spatial Audio（Surround）の行の名前。nil なら出さない（右と同じ）。
    let surroundTitle: String?
    /// 画面の行番号で動かす。ListのonMoveと同じ数え方。
    let move: (IndexSet, Int) -> Void
    /// ピッカーから運ばれた文字列と、落とした先（鎖の添字）。
    let insert: (String, ETChainEditing.AddTarget) -> Void
    /// 行を押して右のカードへ飛んだあと、VoiceOver の焦点もそのカードへ移す（PipelineView の focusedCard）。
    /// 飛ぶだけでは焦点が左の一覧に残り、カードを探し直すことになる。
    var focusCard: (UUID) -> Void = { _ in }

    @State private var tracker = ETMinimapTracker()
    /// 末尾の帯の高さ。一覧が画面を埋めていないときは残りを埋める（ETMinimapTail）。
    @State private var tail: CGFloat = ETMinimapRow.height

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(items) { item in
                    ETMinimapRow(item: item, dsp: dsp, viewport: viewport, tracker: tracker,
                                 position: items.firstIndex(where: { $0.id == item.id }) ?? 0,
                                 count: items.count, move: move, focusCard: focusCard)
                        .id(ETMinimapID(id: item.id))
                }
                .onMove(perform: move)
                .onInsert(of: [.plainText]) { offset, providers in
                    // 落とした行の手前へ。一番下なら末尾。
                    // **Section の見出しの真下は、その Section のカードに落としたのと同じ。**
                    // 空の組でも、次の行が別の組や root の段になって外へ出ないように（2列では組は畳めない）。
                    let at: ETChainEditing.AddTarget
                    if offset > 0, items.indices.contains(offset - 1), items[offset - 1].isSection {
                        at = .head(section: items[offset - 1].index,
                                   next: items.indices.contains(offset) ? items[offset].index : nil)
                    } else if items.indices.contains(offset) {
                        at = .gap(items[offset].index)
                    } else {
                        at = .end
                    }
                    guard let provider = providers.first else { return }
                    _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                        guard let text = object as? NSString else { return }
                        let payload = text as String
                        Task { @MainActor in insert(payload, at) }
                    }
                }
                // **ForEachの外に置く。**onMove・onInsertの数え方に入れない（動かせず、ここへは落とせない）。
                if let correction {
                    // 右では 1 つのまとまりなので、どちらを押しても同じ所へ飛ぶ。
                    if let surroundTitle {
                        ETMinimapLayerRow(layer: .surround, title: surroundTitle, id: correction,
                                          viewport: viewport, insert: insert)
                    }
                    ETMinimapLayerRow(layer: .correction, title: "Output Correction", id: correction,
                                      viewport: viewport, insert: insert)
                        .id(ETMinimapID(id: correction))
                }
                ETMinimapTail(height: tail, insert: insert)
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, ETMinimapRow.height)
            // 帯の高さ = 見えている高さ − 帯より上の合計（中身 − いまの帯）。
            // **位置でなく高さで出す。**送っても変わらないので、帯が変わる→また送れる、の堂々巡りにならない
            // （PipelineView.tailHeightと同じ理由）。切り捨てて、短い一覧が送れるようにしない。
            .onScrollGeometryChange(for: ETMinimapSpace.self) {
                ETMinimapSpace(content: $0.contentSize.height,
                               visible: $0.containerSize.height - $0.contentInsets.top - $0.contentInsets.bottom)
            } action: { _, space in
                let want = max(ETMinimapRow.height, (space.visible - (space.content - tail)).rounded(.down))
                if abs(want - tail) >= 1 { tail = want }
            }
            .onScrollPhaseChange { _, phase in tracker.phase = phase }
            .background {
                ETMinimapFollow(viewport: viewport, tracker: tracker, proxy: proxy)
            }
        }
    }
}

/// 左の一覧が自分で持つ覚え。**観測しない。**書くたびに一覧が組み直されないように。
@MainActor
private final class ETMinimapTracker {
    /// 一覧そのものの送りの状態。人が送っている間は付いて送らない。
    var phase: ScrollPhase = .idle
    /// 9割以上見えている行。
    var shown: Set<UUID> = []
}

/// 右の一番上のカードが変わったら、その行が見えるところまで一覧を送る。
///
/// 送るのは、その行が9割も見えていなくて、一覧が止まっているときだけ。
/// 人が一覧を送っている最中に取り合わない。字だけなので動かしてよい。
private struct ETMinimapFollow: View {
    let viewport: ETChainViewport
    let tracker: ETMinimapTracker
    let proxy: ScrollViewProxy

    var body: some View {
        Color.clear
            .onChange(of: viewport.leading) { _, id in
                guard let id, tracker.phase == .idle, !tracker.shown.contains(id) else { return }
                // 視差効果を減らす設定のときは動かさない。
                etWithAnimation(.snappy(duration: 0.25)) {
                    proxy.scrollTo(ETMinimapID(id: id))
                }
            }
    }
}

private struct ETMinimapRow: View {
    /// 行の高さ。**全部の行で同じ。**Listの詰めた行の高さで、頭の電源の押し所と同じ。
    /// Level MeterのOVERLOADの札もこの中に収める。
    static let height = ETMetrics.hitTarget

    let item: ETMinimapItem
    let dsp: EffeTuneDSP
    let viewport: ETChainViewport
    let tracker: ETMinimapTracker
    /// 画面の何行目か、行数。VoiceOver の Move Up / Move Down が端で出ないように使う。
    let position: Int
    let count: Int
    /// 画面の行番号で動かす。ListのonMoveと同じ数え方（ドラッグと同じ道を通る）。
    let move: (IndexSet, Int) -> Void
    let focusCard: (UUID) -> Void

    /// 大きい文字サイズでだけ、名前の折り返しを許す。
    @Environment(\.dynamicTypeSize) private var typeSize
    /// コントラストを上げる設定のとき、ミュートの薄さを弱める。
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 2) {
            // **押し所は別に持つ。**行を押す（飛ぶ）とも、長押しで掴む（動かす）とも
            // 取り合わないように、電源は自分の44ptだけを受ける（.plainのボタン）。
            Toggle("Enabled", isOn: Binding(
                get: { item.enabled },
                set: { dsp.setEnabled($0, at: item.index) }))
                .toggleStyle(.power)
                .labelsHidden()
                .accessibilityLabel(item.name)
                // 隣の「行へ飛ぶ」ボタンと名前が同じになる。声で呼ぶ名前は電源だけ別にする。
                .accessibilityInputLabels(["\(item.name) power"])

            Button {
                viewport.request(item.id)
                focusCard(item.id)
            } label: {
                // **名前を先に並べる。**札を右端へ寄せるのはSpacerでなく名前の枠で持つ。
                // Spacerを挟むとHStackの間隔がその両側に付いて名前が16pt削られ、
                // OVERLOADの間「Level M…」に縮んでいた（列260pt）。
                // 札はfixedSizeなので、入らないときに切れるのは名前のほう。
                HStack(spacing: 4) {
                    Group {
                        if item.isSection {
                            Text(item.name)
                                .etFont(size: 15, weight: .semibold)
                                .foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 4) {
                                Text(item.name)
                                    .etFont(size: 15)
                                    .foregroundStyle(.primary)
                                if item.follows {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .etFont(size: 11)
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel("Follow Volume")
                                }
                            }
                        }
                    }
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                    // Level Meterの行はクリップしたときだけOVERLOADを出す。棒は出さない（オーナーの判断）。
                    if let tap = item.levelTap {
                        ETMinimapOverload(tap: tap)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .leading)
                .contentShape(.rect)
            }
            // 一覧の行は並べ替えが長押しのドラッグしか無く、VoiceOver からは動かせない。
            // 右のカードの ⋯ と同じ動きを行にも渡す（端の行では出さない）。
            .accessibilityActions {
                if position > 0 {
                    Button("Move Up") { move(IndexSet(integer: position), position - 1) }
                }
                if position < count - 1 {
                    Button("Move Down") { move(IndexSet(integer: position), position + 2) }
                }
            }
        }
        .padding(.leading, (item.indented ? 14 : 0) + 6)
        .padding(.trailing, 14)
        // 名前が 2 行に折り返すと、隣の行と詰まって 1 つの塊に読める。アクセシビリティサイズだけ上下に余白を足す。
        .padding(.vertical, typeSize.isAccessibilitySize ? 6 : 0)
        // 文字が大きくなったとき、44pt に閉じ込めて上下を切らない。既定のサイズでは 44pt のまま。
        .frame(minHeight: Self.height)
        .opacity(item.muted ? (contrast == .increased ? 0.8 : 0.55) : 1)
        .onScrollVisibilityChange(threshold: 0.9) { visible in
            if visible { tracker.shown.insert(item.id) } else { tracker.shown.remove(item.id) }
        }
        // **行の指定（listRow〜）は一番外に付ける。**onScrollVisibilityChangeより内側に
        // 付けると、Listまで届かずに黙って捨てられる（iPadOS 27のシミュレータで、付ける順を
        // 変えて確かめた。.sidebarでも.plainでも、.idの有無でも同じ）。
        // 地の色が見えているカードの行にも付かず、上下に11ptずつの既定の余白が残って
        // 行が66ptになっていたのはこれ。
        //
        // 余白は上下左右とも0にし、中身の側（上のpadding）で持つ。行は中身の44ptになり、
        // 地の色は行いっぱいに敷かれて、続く行と繋がって1本の帯になる。
        .listRowInsets(EdgeInsets())
        .listRowBackground(viewport.onScreen.contains(item.id)
                           ? Color.accentColor.opacity(0.14) : nil)
    }
}

/// 左の一覧の中身と見えている高さ。末尾の帯の高さを出すのに使う。
private struct ETMinimapSpace: Equatable {
    let content: CGFloat
    let visible: CGFloat
}

/// 最後の行より下の空き。落としたものは鎖の末尾へ（右の末尾の帯と同じ）。
///
/// **一覧の中の行として敷く。**Listの背面は中身の上で放したものを受けず、onInsertは行の間でしか
/// 起きないので、敷かないと最後の行より下は何も受けない（掴んだものが戻っていく）。
/// ForEachの外なので、onMove・onInsertの数え方には入らない。行の間の口はそのまま。
/// **contentShapeを必ず付ける。**Color.clearは枠を持っていても当たりを取らない。
private struct ETMinimapTail: View {
    let height: CGFloat
    let insert: (String, ETChainEditing.AddTarget) -> Void

    var body: some View {
        Color.clear
            .frame(height: height)
            .contentShape(.rect)
            .dropDestination(for: String.self) { items, _ in
                guard let type = items.first else { return false }
                insert(type, .end)
                return true
            }
            .accessibilityHidden(true)
            .moveDisabled(true)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

/// AirPods Spatial Audio と出力補正の行。エフェクトの行と同じ形（電源と名前）。電源は右の行の電源と同じもの。
/// 押すと右の出力補正の行へ飛ぶ（エフェクトの行と同じ。シートは右の行から開く）。
/// 落としたものは鎖の末尾へ（右の出力補正の行と同じ。補正の中身には入れない）。
private struct ETMinimapLayerRow: View {
    let layer: ETChainLayer
    let title: String
    let id: UUID
    let viewport: ETChainViewport
    let insert: (String, ETChainEditing.AddTarget) -> Void

    @ObservedObject private var surround = OutputSurround.shared
    @ObservedObject private var correction = OutputCorrection.shared
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    private var isOn: Bool { layer == .surround ? surround.isOn : correction.isOn }

    private func setOn(_ on: Bool) {
        if layer == .surround { surround.setOn(on) } else { correction.setOn(on) }
    }

    var body: some View {
        HStack(spacing: 2) {
            Toggle(title, isOn: Binding(get: { isOn }, set: { setOn($0) }))
                .toggleStyle(.power)
                .labelsHidden()
                .accessibilityLabel(title)
                // 隣の行へ飛ぶボタンと名前が同じになる。声で呼ぶ名前は電源だけ別にする。
                .accessibilityInputLabels([title + " power"])

            Button {
                viewport.request(id)
            } label: {
                Text(title)
                    .etFont(size: 15)
                    .foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .frame(maxWidth: .infinity, minHeight: ETMinimapRow.height, alignment: .leading)
                    .contentShape(.rect)
            }
        }
        // 値はETMinimapRowの写し（字下げなしの行）。
        .padding(.leading, 6)
        .padding(.trailing, 14)
        // ETMinimapRow と同じ。アクセシビリティサイズだけ折り返した行どうしに余白を足す。
        .padding(.vertical, typeSize.isAccessibilitySize ? 6 : 0)
        .frame(minHeight: ETMinimapRow.height)
        // 右の行と同じ。AirPods Spatial Audio は切っても沈めない。
        .opacity(isOn || layer == .surround ? 1 : (contrast == .increased ? 0.8 : 0.55))
        .contentShape(.rect)
        .dropDestination(for: String.self) { items, _ in
            guard let type = items.first else { return false }
            insert(type, .end)
            return true
        }
        .moveDisabled(true)
        .listRowInsets(EdgeInsets())
        .listRowBackground(viewport.onScreen.contains(id)
                           ? Color.accentColor.opacity(0.14) : nil)
    }
}

/// Level Meterの行の札。クリップしてからLevelMeterView.overloadTimeの間だけ、
/// カードと同じOVERLOADの札（GraphCanvasのbadge）を行の右端に出す。それ以外は何も出さない。
///
/// **字はカードより一回り小さい（9pt、字間を足さない、左右4pt）。**カードと同じ10ptだと
/// 札が74ptあり、Section配下の字下げした行では列260ptでも「Level Meter」（約80pt）が入らない。
/// この大きさで札は約61pt、字下げした行でも名前との間に数ptの余りが出る。色と形はカードと同じ。
///
/// **テレメトリを観測するのはこのViewだけ。**一覧ぜんぶが枠ごとに組み直されないように。
/// 決め方はカードと同じ（LevelMeterView.overloads）。
private struct ETMinimapOverload: View {
    let tap: UInt32

    @ObservedObject private var telemetry = Telemetry.shared
    @State private var until: Date?

    var body: some View {
        let reading = LevelMeterView.read(telemetry.frame(tap: tap, type: .level))
        ZStack {
            if let until, Date() < until {
                // 色と形はGraphCanvasのbadgeと同じ。字と左右の余白だけ詰める（上の説明）。
                // 字は一覧の行に収めるため固定。大きくして読めるよう、長押しで拡大表示を出せるようにする。
                Text("OVERLOAD")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .etBadgeBackground(in: .capsule)
                    .fixedSize()
                    .accessibilityShowsLargeContentViewer()
            }
        }
        .onChange(of: reading?.sequence ?? 0) { _, _ in advance(reading) }
    }

    /// 新しい枠が来たときだけ見る（LevelMeterView.advanceと同じ）。
    private func advance(_ reading: LevelMeterView.Reading?) {
        guard let reading else { return }
        let now = Date()
        if let until, now >= until { self.until = nil }
        if LevelMeterView.overloads(reading) {
            until = now.addingTimeInterval(LevelMeterView.overloadTime)
        }
    }
}
