//  SurroundTests.swift
//  鎖やプリセットが 3 本目より先をどう使うか（DSP/Surround.swift）と、Matrix の経路の読み書き
//  （DSP/MatrixRoutes.swift）、同梱の広げるプリセット（DSP/SpatialPresets.swift）、画面の字と数字
//  （Views/StatusReadings.swift）。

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

    private func layout(_ nodes: [ETChainNode], keeping current: ETSurroundLayout? = nil,
                        scriptOutputs: (ETChainNode) -> Int = { _ in 2 }) -> ETSurroundLayout? {
        ETChainReach(nodes, scriptOutputs: scriptOutputs).layout(keeping: current)
    }

    func testStereoChainsStayStereo() throws {
        XCTAssertNil(layout([]))
        let chain = try [node("VolumePlugin"), node("FiveBandPEQPlugin", channel: "A"),
                         node("CompressorPlugin", channel: "L"),
                         // 既定は対角なので、All に置いただけでは増えない。
                         node("SpatialMapperPlugin", channel: "A"), node("MatrixPlugin", channel: "A")]
        XCTAssertNil(layout(chain))
        XCTAssertNil(layout(chain, keeping: .height714))
    }

    func testChannelsBeyondTwo() throws {
        XCTAssertEqual(layout([try node("VolumePlugin", channel: "3")]), .height714)
        XCTAssertEqual(layout([try node("VolumePlugin", channel: "34")]), .quad)
        XCTAssertEqual(layout([try node("VolumePlugin", channel: "34"),
                                              try node("VolumePlugin", channel: "56")]), .height714)
        XCTAssertEqual(layout([try node("VolumePlugin", channel: "1112")]), .height714)
        // 13 本目から先は 7.1.4 に無いので、それだけでは切り替えない。
        XCTAssertNil(layout([try node("VolumePlugin", channel: "1314")]))
        // Matrix は All に置いたときだけ先へ配れる。
        let rear = ["mx": "00021113"]
        XCTAssertEqual(layout([try node("MatrixPlugin", channel: "A", design: rear)]), .quad)
        XCTAssertNil(layout([try node("MatrixPlugin", design: rear)]))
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
        XCTAssertNil(layout([script]) { _ in 2 })
        XCTAssertNil(layout([script]) { _ in 0 })
        XCTAssertEqual(layout([script]) { _ in 4 }, .quad)
        XCTAssertEqual(layout([script]) { _ in 8 }, .height714)
        XCTAssertEqual(layout([script]) { _ in 64 }, .height714)
        XCTAssertNil(layout([external("jsfx:a", nil)]) { _ in 8 })
        XCTAssertNil(layout([external("au:x", "A")]) { _ in 8 })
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
        XCTAssertNil(layout(off))
        XCTAssertEqual(layout(off, keeping: .height714), .height714)
        XCTAssertNil(layout([try node("VolumePlugin")], keeping: .height714))
        var gated = try node("VolumePlugin", channel: "56")
        gated.sectionGate = 0
        XCTAssertNil(layout([gated]))
        // 切ってある 7.1.4 の段が残っていても、4ch の段だけが入っていれば 4.0 で鳴らす。
        let mixed = [try node("VolumePlugin", channel: "34"), try node("VolumePlugin", channel: "56", on: false)]
        XCTAssertEqual(layout(mixed, keeping: .height714), .quad)
    }

    func testBundledPresetsPickTheirLayout() throws {
        for preset in ETSpatialPresets.all {
            XCTAssertEqual(layout(try nodes(of: preset)), .height714, preset.id)
            XCTAssertEqual(ETChainReach(items: ETShareLink.parse(preset.json, catalog: ETCatalog)).layout(), .height714, preset.id)
        }
        XCTAssertEqual(ETBundledPresets.count, ETSystemPresets.count + ETSpatialPresets.all.count)
        XCTAssertEqual(Set(ETBundledPresets.map(\.name)).count, ETBundledPresets.count, "名前で引くので重ならない")
        for preset in ETSystemPresets {
            let layout = layout(try nodes(of: preset))
            XCTAssertEqual(layout, preset.category == "4 Channel" ? .quad : nil, preset.id)
        }
    }

    /// 自分のプリセットは、3 本目より先を使うものだけが AirPods Spatial Audio に並ぶ。
    func testSavedPresetQualifiesOnlyBeyondStereo() throws {
        func layout(_ json: String) throws -> ETSurroundLayout? {
            let form = try JSONSerialization.jsonObject(with: Data(json.utf8))
            return ETChainReach(items: PipelineStore.parse(form, catalog: ETCatalog)).layout()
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
        XCTAssertEqual(ETChainReach(items: PipelineStore.parse(saved, catalog: ETCatalog)).layout(), .height714)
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

    private static let pods = ETOutputPort(channels: 2, support: .confirmed, spatialOn: true)
    private static let podsOff = ETOutputPort(channels: 2, support: .confirmed, spatialOn: false)

    /// - Parameters:
    ///   - own: 鎖が自分で使う並び
    ///   - pick: 行で選んで、入れてあるものの並び
    private func snapshot(_ port: ETOutputPort, own: ETSurroundLayout? = nil, pick: ETSurroundLayout? = nil,
                          choosing: Bool = false, surroundMs: Double = 0) throws -> ETAudioSnapshot {
        let chain = try own.map { [try node("VolumePlugin", channel: $0 == .quad ? "34" : "56")] } ?? []
        var s = ETAudioSnapshot()
        s.running = true
        s.blockFrames = 240
        s.linkTargetFrames = 3072
        s.plan = ETOutputPlan.decide(ETOutputSituation(port: port, chain: ETChainReach(chain), airPods: pick,
                                                       speakers: pick, choosing: choosing))
        s.spatialState = port.state
        s.chainSurround = own != nil
        s.surroundMs = surroundMs
        return s
    }

    func testChannelReading() throws {
        func reading(_ s: ETAudioSnapshot) -> [String]? {
            ETChannelReading(s).map { [$0.value, $0.outText, $0.voice] }
        }
        XCTAssertNil(ETChannelReading(ETAudioSnapshot()))
        let stereo = ["2", "2", "Effects run on 2 channels"]
        XCTAssertEqual(reading(try snapshot(Self.pods)), stereo)
        XCTAssertEqual(reading(try snapshot(ETOutputPort(channels: 2), own: .height714)), stereo, "2ch の出力なら 2ch")
        XCTAssertEqual(reading(try snapshot(ETOutputPort(channels: 8))), ["8", "8", "Effects run on 8 channels"])
        XCTAssertEqual(reading(try snapshot(Self.pods, own: .height714)),
                       ["12 (7.1.4)", "7.1.4", "Effects run on 12 channels, playing 7.1.4 in Spatial Audio"])
        XCTAssertEqual(reading(try snapshot(Self.pods, own: .quad))?.first, "4 (4.0)")
        // 出口で広げているときは、鎖は 2 本。
        XCTAssertEqual(reading(try snapshot(Self.pods, pick: .height714)),
                       ["2 → 12 (7.1.4)", "7.1.4", "Effects run on 2 channels, playing 7.1.4 in Spatial Audio"])
        XCTAssertEqual(reading(try snapshot(ETOutputPort(channels: 8), pick: .height714)),
                       ["2 → 8", "8", "Effects run on 2 channels, playing 8 channels"])
        // コントロールセンターで切ってある間に選ぶ画面を開くと、12 本で出していても耳に届くのは 2 本。
        XCTAssertEqual(reading(try snapshot(Self.podsOff, pick: .height714, choosing: true)),
                       ["2 → 12 (7.1.4) → 2", "2", "Effects run on 2 channels"])
        XCTAssertEqual(reading(try snapshot(Self.podsOff, own: .height714, choosing: true)),
                       ["12 (7.1.4) → 2", "2", "Effects run on 12 channels, mixed down to 2"])
        XCTAssertEqual(reading(try snapshot(Self.podsOff, pick: .height714)), stereo)
    }

    /// AirPods Spatial Audio の行。選んだ名前と、入れてあるのに聞こえないわけを出す。
    func testSurroundRowText() {
        func row(_ pick: ETSurroundPick?, on: Bool = true, layout: ETSurroundLayout? = .height714,
                 fromChain: String? = nil, state: ETSpatialState = .on, outputs: Int = 2) -> ETSurroundRowText {
            ETSurroundRowText(choice: ETSurroundChoice(pick: pick, isOn: on, layout: layout), fromChain: fromChain,
                              state: state, outputs: outputs, symbol: "airpods")
        }
        let arena = ETSurroundPick.system("Arena Stage")
        XCTAssertEqual(row(nil, on: false).detail, "None")
        XCTAssertEqual(row(arena).detail, "Arena Stage")
        XCTAssertEqual(row(.user("Live/My Stage")).detail, "My Stage")
        // 切ってあっても、選んだ名前は残す。入れていないなら、わけは言わない。
        for state in [.on, .off, .away, .speakers] as [ETSpatialState] {
            XCTAssertEqual(row(arena, on: false, state: state, outputs: 4).detail, "Arena Stage")
        }
        // どこで戻すか・何が足りないか。
        XCTAssertEqual(row(arena, state: .off).detail, "Arena Stage · Off in Control Center")
        XCTAssertEqual(row(arena, state: .away).detail, "Arena Stage · AirPods not connected")
        // 切ってあって、鎖が自分で広げているとき。
        XCTAssertEqual(row(arena, on: false, fromChain: "From Chain · 7.1.4").detail, "From Chain · 7.1.4")
        XCTAssertEqual(row(arena, on: false, fromChain: "From Chain · 7.1.4", state: .off).detail,
                       "From Chain · 7.1.4 · Off in Control Center")
        XCTAssertEqual(row(arena).title, "AirPods Spatial Audio")
        XCTAssertEqual(row(arena).symbol, "airpods")

        // 本物の多チャンネル出力では、名前も絵もスピーカーのもの。本数が合わなければ、要る本数を出す。
        let speakers = row(arena, state: .speakers, outputs: 8)
        XCTAssertEqual([speakers.title, speakers.detail, speakers.symbol], ["Surround", "Arena Stage", "hifispeaker.2"])
        XCTAssertEqual(row(arena, state: .speakers, outputs: 4).detail, "Arena Stage · Needs 6 or more channels")
        XCTAssertEqual(row(.user("A"), layout: .quad, state: .speakers, outputs: 8).detail, "A · Needs 4 or 5 channels")
        XCTAssertEqual(row(arena, fromChain: "From Chain", state: .speakers, outputs: 4).detail, "From Chain")
    }

    /// 行が入っていれば、鎖が多チャンネルでも選んだものの名前を出す。
    func testFromChainTitle() throws {
        let chain = ETChainReach([try node("VolumePlugin", channel: "56")])
        for state in [.on, .off] as [ETSpatialState] {
            XCTAssertEqual(chain.title(on: state, keeping: nil, pick: nil), "From Chain · 7.1.4")
            XCTAssertNil(chain.title(on: state, keeping: nil, pick: .height714))
        }
        XCTAssertNil(chain.title(on: .away, keeping: nil, pick: nil), "2ch の出力では鳴らない")
        XCTAssertEqual(chain.title(on: .speakers, keeping: nil, pick: .height714), "From Chain", "本物の出力では鎖が勝つ")
        XCTAssertNil(ETChainReach().title(on: .on, keeping: nil, pick: nil))
        let far = ETChainReach([try node("VolumePlugin", channel: "1314")])
        XCTAssertEqual(far.title(on: .speakers, keeping: nil, pick: nil), "From Chain")
        XCTAssertNil(far.title(on: .on, keeping: nil, pick: nil), "7.1.4 に無いチャンネルは似せられない")
    }

    /// 2ch の出力で 3 本目より先を使う鎖を鳴らしているときだけ、Settings に出す。
    func testSkippedSurroundIsReported() throws {
        func issues(_ port: ETOutputPort, _ own: ETSurroundLayout?) throws -> [String] {
            ETIssue.current(try snapshot(port, own: own)).map(\.id)
        }
        XCTAssertEqual(try issues(ETOutputPort(channels: 2), .height714), ["surround"])
        XCTAssertEqual(try issues(Self.pods, .height714), [])
        XCTAssertEqual(try issues(ETOutputPort(channels: 8), .height714), [])
        XCTAssertEqual(try issues(ETOutputPort(channels: 2), nil), [])
    }

    func testDelayCountsTheSurroundFeed() throws {
        let s = try snapshot(Self.pods, own: .height714, surroundMs: 160)
        let d = ETDelayReading(s)
        XCTAssertEqual(d?.totalMs, 224)
        XCTAssertEqual(d?.summary, "Total delay 224 ms · input 64.0 · surround 160.0")
        XCTAssertEqual(ETStripReading(s).ioMs, 224)
        // 2ch で出しているときは、ふつうの出口と同じ。
        XCTAssertEqual(ETDelayReading(try snapshot(ETOutputPort(channels: 2), own: .height714))?.summary,
                       "Total delay 69 ms · input 64.0 · buffer 5.0")
    }
}
