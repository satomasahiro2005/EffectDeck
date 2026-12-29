//  SurroundTests.swift
//  鎖が 3 本目より先を使うときの決まり（DSP/Surround.swift）と、Matrix の経路の読み書き
//  （DSP/MatrixRoutes.swift）、出口で広げる段の並び（DSP/SpatialPresets.swift）。

import XCTest

final class SurroundTests: XCTestCase {

    private func spec(_ type: String) throws -> ETEffect {
        try XCTUnwrap(ETCatalog.first { $0.type == type }, type)
    }

    private func node(_ type: String, channel: String? = nil, on: Bool = true,
                      design: [String: String] = [:]) throws -> ETChainNode {
        let spec = try spec(type)
        var n = ETChainNode(spec: spec, values: spec.defaults)
        n.channelSpec = ETChannel.spec(from: channel)
        n.enabled = on
        n.design = design
        return n
    }

    private func nodes(of preset: ETSystemPreset) throws -> [ETChainNode] {
        let json = try JSONSerialization.jsonObject(with: Data(preset.json.utf8))
        return PipelineStore.parse(json, catalog: ETCatalog).map { item in
            var n = ETChainNode(spec: item.spec, values: item.values)
            n.enabled = item.enabled
            n.channelSpec = item.channelSpec
            n.design = item.design
            return n
        }
    }

    private func system(_ id: String) throws -> ETSystemPreset {
        try XCTUnwrap(ETSystemPresets.first { $0.id == id }, id)
    }

    // MARK: - Matrix の経路

    func testRoutesReadLikeUpstream() {
        XCTAssertEqual(ETMatrixRoutes.parse("0011"), [0x00: false, 0x11: false])
        // p は後ろの 2 字に掛かる。
        XCTAssertEqual(ETMatrixRoutes.parse("0002p0311p1213"),
                       [0x00: false, 0x02: false, 0x03: true, 0x11: false, 0x12: true, 0x13: false])
        // 大文字と半端は読まない（matrix.js の parseRouting）。
        XCTAssertEqual(ETMatrixRoutes.parse("0B1f2"), [0x1f: false])
        XCTAssertEqual(ETMatrixRoutes.parse(""), [:])
        XCTAssertEqual(ETMatrixRoutes.parse("p"), [:])
    }

    func testRoutesRoundTrip() {
        for text in ["", "0011", "0002p0311p1213", "00021113", "0fp1ef0ff"] {
            XCTAssertEqual(ETMatrixRoutes.text(ETMatrixRoutes.parse(text)), text)
        }
        let all = (0...255).reduce(into: ETMatrixRoutes.Routes()) { $0[UInt8($1)] = $1 % 3 == 0 }
        XCTAssertEqual(ETMatrixRoutes.parse(ETMatrixRoutes.text(all)), all)
        XCTAssertEqual(ETMatrixRoutes.packed(all).count, 4 + 256 * 3)
    }

    func testRoutesPackForKernel() {
        XCTAssertEqual(ETMatrixRoutes.packed(ETMatrixRoutes.parse("p1200")), [1, 0, 2, 0, 0, 0, 0, 1, 2, 1])
        XCTAssertEqual(ETMatrixRoutes.packed([:]), [1, 0, 0, 0])
    }

    /// プリセットの経路が段に載り、書き戻しても同じ。前は読まずに捨てていた。
    func testBundledMatrixPresetsKeepTheirRoutes() throws {
        for (id, text) in [("4 Channel/Matrix", "0002p0311p1213"), ("4 Channel/Rear Reverb", "00021113")] {
            let first = try XCTUnwrap(try nodes(of: system(id)).first, id)
            XCTAssertEqual(first.spec.type, ETMatrixRoutes.type, id)
            XCTAssertEqual(first.design, ["mx": text], id)
            var out: [String: Any] = [:]
            ETDesignParam.write(first.design, type: first.spec.type, into: &out)
            XCTAssertEqual(out["mx"] as? String, text, id)
        }
    }

    // MARK: - 並び

    func testStereoChainsStayStereo() throws {
        XCTAssertNil(ETSurround.layout(of: [], current: nil))
        let chain = try [node("VolumePlugin"), node("FiveBandPEQPlugin", channel: "A"),
                         node("CompressorPlugin", channel: "L"),
                         // 既定は対角なので、All に置いただけでは増えない。
                         node("SpatialMapperPlugin", channel: "A"), node("MatrixPlugin", channel: "A")]
        XCTAssertNil(ETSurround.layout(of: chain, current: nil))
        XCTAssertNil(ETSurround.layout(of: chain, current: .height714))
    }

    func testChannelsBeyondTwo() throws {
        XCTAssertEqual(ETSurround.layout(of: [try node("VolumePlugin", channel: "3")], current: nil), .height714)
        XCTAssertEqual(ETSurround.layout(of: [try node("VolumePlugin", channel: "34")], current: nil), .quad)
        XCTAssertEqual(ETSurround.layout(of: [try node("VolumePlugin", channel: "34"),
                                              try node("VolumePlugin", channel: "56")], current: nil), .height714)
        XCTAssertEqual(ETSurround.layout(of: [try node("VolumePlugin", channel: "1112")], current: nil), .height714)
        // 13 本目から先は 7.1.4 に無いので、それだけでは切り替えない。
        XCTAssertNil(ETSurround.layout(of: [try node("VolumePlugin", channel: "1314")], current: nil))
        // Matrix は All に置いたときだけ先へ配れる。
        let rear = ["mx": "00021113"]
        XCTAssertEqual(ETSurround.layout(of: [try node("MatrixPlugin", channel: "A", design: rear)], current: nil), .quad)
        XCTAssertNil(ETSurround.layout(of: [try node("MatrixPlugin", design: rear)], current: nil))
    }

    /// JSFX は、All に置いてあって out_pin を 3 つ以上持つときだけ増やす。AU は増やさない。
    func testExternalOutputs() {
        func external(_ id: String, _ channel: String?) -> ETChainNode {
            var n = ETChainNode(spec: ETEffect.external(type: "External:\(id)", name: id, category: ""), values: [])
            n.externalID = id
            n.channelSpec = ETChannel.spec(from: channel)
            return n
        }
        let script = external("jsfx:a", "A")
        XCTAssertNil(ETSurround.layout(of: [script], current: nil) { _ in 2 })
        XCTAssertNil(ETSurround.layout(of: [script], current: nil) { _ in 0 })
        XCTAssertEqual(ETSurround.layout(of: [script], current: nil) { _ in 4 }, .quad)
        XCTAssertEqual(ETSurround.layout(of: [script], current: nil) { _ in 8 }, .height714)
        XCTAssertEqual(ETSurround.layout(of: [script], current: nil) { _ in 64 }, .height714)
        XCTAssertNil(ETSurround.layout(of: [external("jsfx:a", nil)], current: nil) { _ in 8 })
        XCTAssertNil(ETSurround.layout(of: [external("au:x", "A")], current: nil) { _ in 8 })
    }

    /// ヘッドホン補正は、12ch に掛けても既定の長さが資産の枠に収まる。
    func testHeadphoneCorrectionFitsTwelveChannels() {
        for latency in [UInt32(0), 128, 256, 512, 1024] {
            let most = RoomEQDesigner.largestUsableTaps(channelCount: 1, processingChannels: 12, latencyMode: latency)
            print("12ch latency=\(latency) taps=\(most ?? 0) / 2ch=\(RoomEQDesigner.largestUsableTaps(channelCount: 1, processingChannels: 2, latencyMode: latency) ?? 0)")
            XCTAssertGreaterThanOrEqual(most ?? 0, 32768, "latency=\(latency)")
        }
    }

    /// 切っただけでは戻さない。消せば戻る。切ってあるだけのものでは始めない。
    func testTurningOffKeepsTheLayout() throws {
        let off = [try node("VolumePlugin", channel: "56", on: false)]
        XCTAssertNil(ETSurround.layout(of: off, current: nil))
        XCTAssertEqual(ETSurround.layout(of: off, current: .height714), .height714)
        XCTAssertNil(ETSurround.layout(of: [try node("VolumePlugin")], current: .height714))
        var gated = try node("VolumePlugin", channel: "56")
        gated.sectionGate = 0
        XCTAssertNil(ETSurround.layout(of: [gated], current: nil))
        // 切ってある 7.1.4 の段が残っていても、4ch の段だけが入っていれば 4.0 で鳴らす。
        let mixed = [try node("VolumePlugin", channel: "34"), try node("VolumePlugin", channel: "56", on: false)]
        XCTAssertEqual(ETSurround.layout(of: mixed, current: .height714), .quad)
    }

    func testBundledPresetsPickTheirLayout() throws {
        for preset in ETSpatialPresets.all {
            XCTAssertEqual(ETSurround.layout(of: try nodes(of: preset), current: nil), .height714, preset.id)
            XCTAssertEqual(ETSurround.layout(of: ETShareLink.parse(preset.json, catalog: ETCatalog)), .height714, preset.id)
        }
        XCTAssertEqual(ETBundledPresets.count, ETSystemPresets.count + ETSpatialPresets.all.count)
        XCTAssertEqual(Set(ETBundledPresets.map(\.name)).count, ETBundledPresets.count, "名前で引くので重ならない")
        for preset in ETSystemPresets {
            let layout = ETSurround.layout(of: try nodes(of: preset), current: nil)
            XCTAssertEqual(layout, preset.category == "4 Channel" ? .quad : nil, preset.id)
        }
    }

    /// 自分のプリセットは、3 本目より先を使うものだけが AirPods Spatial Audio に並ぶ。
    func testSavedPresetQualifiesOnlyBeyondStereo() throws {
        func layout(_ json: String) throws -> ETSurroundLayout? {
            let form = try JSONSerialization.jsonObject(with: Data(json.utf8))
            return ETSurround.layout(of: PipelineStore.parse(form, catalog: ETCatalog))
        }
        XCTAssertNil(try layout("[]"))
        XCTAssertNil(try layout(#"[{"nm":"Volume","en":true,"vl":0}]"#))
        XCTAssertNil(try layout(#"[{"nm":"Volume","en":true,"vl":0,"ch":"A"}]"#), "All だけでは増えない")
        XCTAssertEqual(try layout(#"[{"nm":"Volume","en":true,"vl":0,"ch":"56"}]"#), .height714)
        XCTAssertEqual(try layout(#"[{"nm":"Volume","en":true,"vl":0,"ch":"34"}]"#), .quad)
        XCTAssertNil(try layout(#"[{"nm":"Volume","en":false,"vl":0,"ch":"56"}]"#), "切ってある段は数えない")
        XCTAssertNil(try layout(#"[{"nm":"Section","en":false,"cm":"S"},{"nm":"Volume","en":true,"vl":0,"ch":"56"}]"#),
                     "切ってある組の中も数えない")
        // 保存して読み直しても同じ。
        let saved = PipelineStore.shortForm(ETShareLink.parse(ETSpatialPresets.all[3].json, catalog: ETCatalog))
        XCTAssertEqual(ETSurround.layout(of: PipelineStore.parse(saved, catalog: ETCatalog)), .height714)
    }

    // MARK: - 形

    func testPlan() {
        func plan(_ l: ETSurroundLayout?, _ hw: Int, _ ok: Bool) -> [Int] {
            let p = ETOutputPlan.make(layout: l, hardware: hw, canSpatialize: ok)
            return [p.channels, p.outputs, p.spatial ? 1 : 0, p.folds ? 1 : 0]
        }
        XCTAssertEqual(plan(nil, 2, true), [2, 2, 0, 0])
        XCTAssertEqual(plan(nil, 1, false), [2, 2, 0, 0])
        XCTAssertEqual(plan(.height714, 2, true), [12, 12, 1, 0])
        XCTAssertEqual(plan(.height714, 2, false), [12, 2, 0, 1])
        XCTAssertEqual(plan(.height714, 1, false), [12, 2, 0, 1])
        XCTAssertEqual(plan(.quad, 2, true), [4, 4, 1, 0])
        XCTAssertEqual(plan(.quad, 2, false), [4, 2, 0, 1])
        // 出力そのものが多チャンネルなら、これまでどおり本数を合わせて素通しする。
        XCTAssertEqual(plan(.height714, 8, false), [8, 8, 0, 0])
        XCTAssertEqual(plan(.quad, 4, true), [4, 4, 0, 0])
    }

    /// AirPods Spatial Audio が入っていると、鎖が 2 本のままでも 7.1.4 で出る。鎖が自分で広げているときは重ねない。
    func testPlanSpreadsAStereoChain() {
        func plan(_ l: ETSurroundLayout?, _ hw: Int, _ ok: Bool) -> ETOutputPlan {
            ETOutputPlan.make(layout: l, hardware: hw, canSpatialize: ok, spread: .height714)
        }
        let spread = plan(nil, 2, true)
        XCTAssertEqual([spread.channels, spread.outputs], [12, 12])
        XCTAssertTrue(spread.spatial && spread.spreads)
        XCTAssertNil(spread.chainLayout, "鎖はステレオのつもりで動く")
        // 鎖が 3 本目より先を使っていれば、それをそのまま出す。
        for layout in ETSurroundLayout.allCases {
            let own = plan(layout, 2, true)
            XCTAssertEqual(own, ETOutputPlan.make(layout: layout, hardware: 2, canSpatialize: true))
            XCTAssertEqual(own.chainLayout, layout)
        }
        // AirPods が無い・出力そのものが多チャンネルなら、選んであっても何も変わらない。
        XCTAssertEqual(plan(nil, 2, false), ETOutputPlan.make(layout: nil, hardware: 2, canSpatialize: false))
        XCTAssertEqual(plan(nil, 8, true), ETOutputPlan.make(layout: nil, hardware: 8, canSpatialize: true))
        // 4ch のプリセットなら 4.0 で出す。
        let quad = ETOutputPlan.make(layout: nil, hardware: 2, canSpatialize: true, spread: .quad)
        XCTAssertEqual([quad.channels, quad.outputs], [4, 4])
        XCTAssertTrue(quad.spatial && quad.spreads)
        // 広げるのをやめれば別の形になる（AudioIO が組み直す）。
        XCTAssertNotEqual(spread, ETOutputPlan.make(layout: .height714, hardware: 2, canSpatialize: true))
    }

    // MARK: - 畳む

    func testFoldGains() {
        for layout in ETSurroundLayout.allCases {
            XCTAssertEqual(layout.places.count, layout.channels)
            XCTAssertEqual(layout.fold.count, layout.channels * 2)
            // 左右は対称。
            let l = layout.fold.enumerated().filter { $0.offset % 2 == 0 }.map(\.element).reduce(0, +)
            let r = layout.fold.enumerated().filter { $0.offset % 2 == 1 }.map(\.element).reduce(0, +)
            XCTAssertEqual(l, r, accuracy: 1e-6)
        }
    }

    func testFold() {
        let frames = 3
        let layout = ETSurroundLayout.height714
        for ch in 0..<layout.channels {
            var planar = [Float](repeating: 0, count: frames * layout.channels)
            for i in 0..<frames { planar[ch * frames + i] = Float(i + 1) }
            planar.withUnsafeMutableBufferPointer {
                ETAudioBufferOps.fold($0.baseAddress!, frames: frames, channels: layout.channels, gains: layout.fold)
            }
            for i in 0..<frames {
                XCTAssertEqual(planar[i], Float(i + 1) * layout.fold[ch * 2], accuracy: 1e-6, "\(ch) L")
                XCTAssertEqual(planar[frames + i], Float(i + 1) * layout.fold[ch * 2 + 1], accuracy: 1e-6, "\(ch) R")
            }
        }
        // 2 本なら触らない。
        var two: [Float] = [1, 2]
        two.withUnsafeMutableBufferPointer {
            ETAudioBufferOps.fold($0.baseAddress!, frames: 1, channels: 2, gains: [0, 0, 0, 0])
        }
        XCTAssertEqual(two, [1, 2])
    }

    /// 広げる鎖の前 3 本を畳むと、真ん中の歌は元と同じ大きさになる。
    func testCenterSurvivesTheFold() {
        let gains = ETSurroundLayout.height714.fold
        let front: Float = 0.85 - 0.15, center: Float = 1       // L = R = 1 を広げた L・C
        XCTAssertEqual(front * gains[0] + center * gains[4], 0.995, accuracy: 0.01)
    }

    // MARK: - 全部のチャンネルに掛ける

    func testWidened() {
        XCTAssertEqual(ETSurround.widened(type: "FiveBandPEQPlugin", channelSpec: -1), -2)
        XCTAssertEqual(ETSurround.widened(type: "HeadphoneEQPlugin", channelSpec: -1), -2)
        XCTAssertEqual(ETSurround.widened(type: "VolumePlugin", channelSpec: 0), 0, "人が選んだ Ch は触らない")
        XCTAssertEqual(ETSurround.widened(type: "VolumePlugin", channelSpec: 17), 17)
        XCTAssertEqual(ETSurround.widened(type: "CrossfeedFilterPlugin", channelSpec: -1), -1)
        XCTAssertEqual(ETSurround.widened(type: "SpeakerVirtualizerPlugin", channelSpec: -1), -1, "All を受けない型")
    }

    /// 表の型が全部カタログに居る（上流で名前が変わったら気付く）。
    func testPairOnlyTypesExist() {
        XCTAssertEqual(ETSurround.pairOnly.subtracting(ETCatalog.map(\.type)), [])
    }

    /// 出力補正は、2ch と多チャンネルの間を移ったら読み直す。
    func testCorrectionReloadsWhenWidthChanges() {
        let narrow = ETOutputCorrectionTarget(device: "A", preset: "P", stamp: Data([1]))
        var wide = narrow
        wide.wide = true
        let steps = ETOutputCorrectionPolicy.steps(ETOutputCorrectionState(
            isOn: true, isRemote: false, ready: true, wanted: wide, loaded: narrow))
        XCTAssertEqual(steps, [.load(wide)])
    }

    // MARK: - 同梱のサラウンド

    /// 書いた鍵が全部カタログに在り、範囲に収まっている（外れた値は黙って丸められる）。
    func testSurroundPresetsUseRealKeys() throws {
        // 名前は保存に使うので、変えない。
        XCTAssertEqual(ETSpatialPresets.all.map(\.name), ["Upmix", "Upmix Wide", "Club Stage", "Arena Stage"])
        for preset in ETSpatialPresets.all {
            let json = try XCTUnwrap(ETChainText.json(from: preset.json), preset.id)
            let result = ETChainText.prepare(json, catalog: ETCatalog)
            XCTAssertEqual(result.report.notFound, [], preset.id)
            XCTAssertEqual(result.report.ignored, [], preset.id)
            XCTAssertEqual(result.report.limited, [], preset.id)
            XCTAssertEqual(try nodes(of: preset).count, preset.effectCount, preset.id)
        }
    }

    // MARK: - 画面の数字

    private func snapshot(_ layout: ETSurroundLayout?, _ hw: Int, _ ok: Bool, surroundMs: Double = 0,
                          spread: ETSurroundLayout? = nil) -> ETAudioSnapshot {
        var s = ETAudioSnapshot()
        s.running = true
        s.blockFrames = 240
        s.linkTargetFrames = 3072
        s.plan = ETOutputPlan.make(layout: layout, hardware: hw, canSpatialize: ok, spread: spread)
        s.surroundMs = surroundMs
        return s
    }

    func testChannelReading() {
        XCTAssertNil(ETChannelReading(ETAudioSnapshot()))
        let stereo = ETChannelReading(snapshot(nil, 2, true))
        XCTAssertEqual(stereo?.value, "2")
        XCTAssertEqual(stereo?.outText, "2")
        let eight = ETChannelReading(snapshot(nil, 8, false))
        XCTAssertEqual(eight?.value, "8")
        let spatial = ETChannelReading(snapshot(.height714, 2, true))
        XCTAssertEqual(spatial?.value, "12 (7.1.4)")
        XCTAssertEqual(spatial?.outText, "7.1.4")
        let folded = ETChannelReading(snapshot(.height714, 2, false))
        XCTAssertEqual(folded?.value, "12 (7.1.4) → 2")
        XCTAssertEqual(folded?.outText, "2")
        XCTAssertEqual(ETChannelReading(snapshot(.quad, 2, true))?.value, "4 (4.0)")
        // 出口で広げているときは、鎖は 2 本。
        let spread = ETChannelReading(snapshot(nil, 2, true, spread: .height714))
        XCTAssertEqual(spread?.value, "2 → 12 (7.1.4)")
        XCTAssertEqual(spread?.outText, "7.1.4")
        XCTAssertEqual(spread?.voice, "Effects run on 2 channels, playing 7.1.4 in Spatial Audio")
        // コントロールセンターで切ってある間は、12 本で出していても耳に届くのは 2 本。
        var off = snapshot(nil, 2, true, spread: .height714)
        off.spatialState = .off
        XCTAssertEqual(ETChannelReading(off)?.value, "2 → 12 (7.1.4) → 2")
        XCTAssertEqual(ETChannelReading(off)?.outText, "2")
        XCTAssertEqual(ETChannelReading(off)?.voice, "Effects run on 2 channels")
        off = snapshot(.height714, 2, true)
        off.spatialState = .off
        XCTAssertEqual(ETChannelReading(off)?.value, "12 (7.1.4) → 2")
        XCTAssertEqual(ETChannelReading(off)?.voice, "Effects run on 12 channels, mixed down to 2")
        // ステレオで出しているときは関係ない。
        off = snapshot(nil, 2, true)
        off.spatialState = .off
        XCTAssertEqual(ETChannelReading(off), stereo)
    }

    /// AirPods Spatial Audio の行。選んだ名前を出し、掛かっている間だけ明るくする。
    func testSurroundRowText() {
        func row(_ pick: ETSurroundPick?, _ layout: ETSurroundLayout? = nil, _ ok: Bool = true,
                 spread: ETSurroundLayout? = nil, state: ETSpatialState = .on) -> ETSurroundRowText {
            ETSurroundRowText(pick: pick, plan: ETOutputPlan.make(layout: layout, hardware: 2, canSpatialize: ok,
                                                                 spread: spread), state: state, symbol: "airpods")
        }
        let arena = ETSurroundPick.system("Arena Stage")
        XCTAssertEqual(row(nil).detail, "None")
        XCTAssertFalse(row(nil).isLive)
        XCTAssertEqual(row(arena, spread: .height714).detail, "Arena Stage")
        XCTAssertTrue(row(arena, spread: .height714).isLive)
        XCTAssertEqual(row(.user("Live/My Stage"), spread: .quad).detail, "My Stage")
        // 切ってある・AirPods が外れている。名前は残して沈める。
        XCTAssertEqual(row(arena).detail, "Arena Stage")
        XCTAssertFalse(row(arena).isLive)
        XCTAssertFalse(row(arena, nil, false, spread: .height714).isLive)
        // 鎖が自分で広げているときは、そちらが鳴っている。
        XCTAssertEqual(row(arena, .height714, spread: .height714).detail, "From Chain · 7.1.4")
        XCTAssertFalse(row(arena, .height714, spread: .height714).isLive)
        XCTAssertEqual(row(arena, .height714, false).detail, "Arena Stage")
        // コントロールセンターで切ってある。どこで戻すかを書く。
        XCTAssertEqual(row(arena, spread: .height714, state: .off).detail, "Arena Stage · Off in Control Center")
        XCTAssertFalse(row(arena, spread: .height714, state: .off).isLive)
        XCTAssertEqual(row(arena, .height714, state: .off).detail, "From Chain · 7.1.4 · Off in Control Center")
        XCTAssertEqual(row(arena, state: .off).detail, "Arena Stage", "ステレオで出している間は言わない")
        XCTAssertEqual(row(arena, nil, false, spread: .height714, state: .away).detail, "Arena Stage")
    }

    func testDelayCountsTheSurroundFeed() {
        let s = snapshot(.height714, 2, true, surroundMs: 160)
        let d = ETDelayReading(s)
        XCTAssertEqual(d?.totalMs, 224)
        XCTAssertEqual(d?.summary, "Total delay 224 ms · input 64.0 · surround 160.0")
        XCTAssertEqual(ETStripReading(s).ioMs, 224)
        // 畳むときは、ふつうの出口と同じ。
        XCTAssertEqual(ETDelayReading(snapshot(.height714, 2, false))?.summary,
                       "Total delay 69 ms · input 64.0 · buffer 5.0")
    }

    func testFoldIsReported() {
        XCTAssertEqual(ETIssue.current(snapshot(.height714, 2, false)).map(\.id), ["surround"])
        XCTAssertEqual(ETIssue.current(snapshot(.height714, 2, true)).map(\.id), [])
        XCTAssertEqual(ETIssue.current(snapshot(nil, 2, false)).map(\.id), [])
    }
}
