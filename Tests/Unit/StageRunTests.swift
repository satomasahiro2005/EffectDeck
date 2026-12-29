//  StageRunTests.swift
//  段がいまの出力でどう回るか（DSP/StageRun.swift）。
//
//  壊れると: カードは外れていると言うのに回っている、2ch で設計した資産を 12ch の段へ送る、
//  無音になる段を回す、無いチャンネルを使う段が黙って飛ぶ。

import XCTest

final class StageRunTests: XCTestCase {

    private func node(_ type: String, channel: String? = nil, layer: ETChainLayer = .main,
                      design: [String: String] = [:]) throws -> ETChainNode {
        let spec = try XCTUnwrap(ETCatalog.first { $0.type == type }, type)
        var n = ETChainNode(spec: spec, values: spec.defaults)
        n.layer = layer
        n.channelSpec = ETChannel.spec(from: channel)
        n.design = design
        return n
    }

    private func state(_ type: String, _ channel: String?, _ width: Int,
                       design: [String: String] = [:]) throws -> ETStageRun.State {
        ETStageRun.resolve(try node(type, channel: channel, design: design), on: ETLayerBus(channels: width)).state
    }

    private func mapper(_ preset: ETSystemPreset) throws -> ETChainNode {
        let item = try XCTUnwrap(ETShareLink.parse(preset.json, catalog: ETCatalog)
            .first { $0.spec.type == ETStageRun.spatialMapper })
        var n = ETChainNode(spec: item.spec, values: item.values)
        n.channelSpec = item.channelSpec
        return n
    }

    // MARK: - 無いチャンネル

    func testChannelsTheOutputLacks() throws {
        for channel in [nil, "A", "L", "R"] as [String?] {
            XCTAssertEqual(try state("VolumePlugin", channel, 2), .runs, channel ?? "Stereo")
        }
        XCTAssertEqual(try state("VolumePlugin", "3", 2), .missing)
        XCTAssertEqual(try state("VolumePlugin", "3", 4), .runs)
        XCTAssertEqual(try state("VolumePlugin", "34", 2), .missing)
        XCTAssertEqual(try state("VolumePlugin", "34", 3), .missing, "片方だけあっても掛からない")
        XCTAssertEqual(try state("VolumePlugin", "34", 4), .runs)
        XCTAssertEqual(try state("VolumePlugin", "910", 8), .missing)
        XCTAssertEqual(try state("VolumePlugin", "910", 12), .runs)
        // 13 本目から先は、本物の出力なら掛かる。
        XCTAssertEqual(try state("VolumePlugin", "1314", 12), .missing)
        XCTAssertEqual(try state("VolumePlugin", "1314", 16), .runs)
    }

    /// エンジンが回さない幅（0）と、カードが沈む条件は同じ。
    func testMissingMatchesTheEngine() throws {
        for spec in Int8(-2)...23 {
            for width in [2, 3, 4, 6, 8, 12, 16] {
                var n = try node("VolumePlugin")
                n.channelSpec = spec
                let run = ETStageRun.resolve(n, on: ETLayerBus(channels: width))
                XCTAssertEqual(run.width, ETChannel.processedWidth(spec: spec, engineChannels: width))
                XCTAssertEqual(run.state == .missing, run.width == 0, "spec \(spec) width \(width)")
                XCTAssertEqual(run.channelSpec, spec)
            }
        }
    }

    // MARK: - 行き先を自分で決める段

    /// 行き先が 1 つも無い Matrix は、回すと無音になる。1 つでもあれば上流と同じく回す。
    func testMatrixWithNowhereToGoIsSkipped() throws {
        let type = ETMatrixRoutes.type
        func at(_ width: Int, _ routes: String, _ channel: String? = "A") throws -> ETStageRun.State {
            try state(type, channel, width, design: [ETMatrixRoutes.key: routes])
        }
        XCTAssertEqual(try at(2, "0213"), .missing, "後ろの 2 本だけ")
        XCTAssertEqual(try at(4, "0213"), .runs)
        XCTAssertEqual(try at(4, "0415"), .missing)
        XCTAssertEqual(try at(6, "0415"), .runs)
        XCTAssertEqual(try at(2, "0002p0311p1213"), .runs, "前にも行く")
        XCTAssertEqual(try at(2, "0011"), .runs)
        XCTAssertEqual(try at(2, ""), .runs, "全部外した Matrix の無音は、人が決めたもの")
        XCTAssertEqual(try at(2, "0213", nil), .runs, "Stereo に置いたものは出力の本数に関わらない")
    }

    func testSpatialMapperNeedsMoreThanTwoChannels() throws {
        XCTAssertEqual(try state(ETStageRun.spatialMapper, "A", 2), .runs, "既定は前の 2 本だけ")
        for preset in ETSpatialPresets.all {
            let mapper = try mapper(preset)
            XCTAssertEqual(ETStageRun.resolve(mapper, on: ETLayerBus(channels: 2)).state, .missing, preset.id)
            XCTAssertEqual(ETStageRun.resolve(mapper, on: ETLayerBus(channels: 6)).state, .runs, preset.id)
        }
        // 値を直して 2 本に収めれば掛かる（編集したあとに引き直す。EffeTuneDSP.settleRun）。
        var edited = try mapper(ETSpatialPresets.all[0])
        for key in ["dm", "fm", "rm"] {
            let matrix = try XCTUnwrap(edited.spec.params.first { $0.key == key })
            for i in 32..<256 { edited.values[matrix.offset + i] = 0 }
        }
        XCTAssertEqual(ETStageRun.resolve(edited, on: ETLayerBus(channels: 2)).state, .runs)
    }

    // MARK: - 鎖は 2 本、エンジンは出口の本数

    /// 出口だけで広げている間、鎖の段には 2 本に見せる。All は前の 2 本だけに掛かり、幅も 2。
    func testChainSeesTwoChannelsWhileSpreading() throws {
        let bus = ETLayerBus(channels: 2, engine: 12)
        for type in ["VolumePlugin", "FiveBandFIRPEQPlugin", ETStageRun.bassManagement] {
            let run = ETStageRun.resolve(try node(type, channel: "A"), on: bus)
            XCTAssertEqual(run, ETStageRun(state: .runs, channelSpec: -1, width: 2), type)
        }
        XCTAssertEqual(ETStageRun.resolve(try node("VolumePlugin", channel: "3"), on: bus).state, .missing)
        XCTAssertEqual(ETStageRun.resolve(try node("VolumePlugin", channel: "R"), on: bus),
                       ETStageRun(state: .runs, channelSpec: 1, width: 1))
        // 本物の多チャンネル出力なら、All はそのまま。
        XCTAssertEqual(ETStageRun.resolve(try node("VolumePlugin", channel: "A"), on: ETLayerBus(channels: 8)),
                       ETStageRun(state: .runs, channelSpec: -2, width: 8))
    }

    /// All を受けない型は、広げている間も外れたまま。前は Stereo に読み替えたあとで見ていて、
    /// カードには Bypassed と出るのに回っていた。
    func testUnsupportedStaysUnsupportedWhileSpreading() throws {
        let types = [ETStageRun.bassExtender, ETStageRun.justIntonation, ETStageRun.modeSwap,
                     ETStageRun.speakerVirtualizer, ETStageRun.adaptivePrediction]
        for type in types {
            for bus in [ETLayerBus(channels: 2), ETLayerBus(channels: 2, engine: 12), ETLayerBus(channels: 12)] {
                XCTAssertEqual(ETStageRun.resolve(try node(type, channel: "A"), on: bus).state, .unsupported, type)
                XCTAssertEqual(ETStageRun.resolve(try node(type), on: bus).state, .runs, type)
            }
        }
        XCTAssertEqual(try state(ETStageRun.bassManagement, nil, 2), .unsupported, "All だけを受ける")
    }

    // MARK: - 行で選んだものに譲る

    /// 鎖ごと休む。測るだけの段は音を変えないので、休ませない。
    func testYieldingChainRestsAsAWhole() throws {
        let bus = ETLayerBus(channels: 2, engine: 12, yields: true)
        for (type, channel) in [("VolumePlugin", nil), ("VolumePlugin", "56"), ("FiveBandPEQPlugin", "A"),
                                (ETStageRun.spatialMapper, "A"), (ETStageRun.bassExtender, "A")] as [(String, String?)] {
            XCTAssertEqual(ETStageRun.resolve(try node(type, channel: channel), on: bus).state, .yielded, type)
        }
        for type in ["LevelMeterPlugin", "SpectrumAnalyzerPlugin"] {
            XCTAssertEqual(ETStageRun.resolve(try node(type), on: bus).state, .runs, type)
        }
        XCTAssertEqual(ETStageRun.resolve(ETChainNode(spec: ETSection.spec, values: []), on: bus).state, .runs)
    }

    // MARK: - 全部のチャンネルに掛ける

    /// 多チャンネルで鳴らしている間の出力補正。資産の幅も出口の本数になる。
    func testCorrectionCoversEveryChannel() throws {
        let bus = ETLayerBus(channels: 12, widens: true)
        for type in ["HeadphoneEQPlugin", "FiveBandFIRPEQPlugin", "FiveBandPEQPlugin"] {
            XCTAssertEqual(ETStageRun.resolve(try node(type), on: bus),
                           ETStageRun(state: .runs, channelSpec: -2, width: 12), type)
        }
        XCTAssertEqual(ETStageRun.resolve(try node("VolumePlugin", channel: "L"), on: bus).channelSpec, 0,
                       "人が選んだ Ch は触らない")
        XCTAssertEqual(ETStageRun.resolve(try node("CrossfeedFilterPlugin"), on: bus).channelSpec, -1)
    }

    func testWidened() {
        XCTAssertEqual(ETStageRun.widened(type: "FiveBandPEQPlugin", channelSpec: -1), -2)
        XCTAssertEqual(ETStageRun.widened(type: "HeadphoneEQPlugin", channelSpec: -1), -2)
        XCTAssertEqual(ETStageRun.widened(type: "VolumePlugin", channelSpec: 0), 0)
        XCTAssertEqual(ETStageRun.widened(type: "VolumePlugin", channelSpec: 17), 17)
        XCTAssertEqual(ETStageRun.widened(type: "CrossfeedFilterPlugin", channelSpec: -1), -1)
        XCTAssertEqual(ETStageRun.widened(type: "SpeakerVirtualizerPlugin", channelSpec: -1), -1, "All を受けない型")
    }

    /// 表の型が全部カタログに居る（上流で名前が変わったら気付く）。
    func testNamedTypesExist() {
        let named: Set<String> = [
            ETStageRun.bassExtender, ETStageRun.bassManagement, ETStageRun.adaptivePrediction,
            ETStageRun.justIntonation, ETStageRun.modeSwap, ETStageRun.speakerVirtualizer, ETStageRun.spatialMapper,
        ]
        XCTAssertEqual(ETStageRun.pairOnly.union(named).subtracting(ETCatalog.map(\.type)), [])
    }

    // MARK: - 数える段

    func testRunningStages() throws {
        var n = try node("VolumePlugin")
        n.instance = 1
        XCTAssertTrue(ETChainEditing.isRunning(n))
        var off = n
        off.enabled = false
        var gated = n
        gated.sectionGate = 0
        var missing = n
        missing.run.state = .missing
        var dead = n
        dead.instance = 0
        XCTAssertFalse([off, gated, missing, dead].contains(where: ETChainEditing.isRunning))
        XCTAssertFalse(ETChainEditing.isRunning(ETChainNode(spec: ETSection.spec, values: [])), "Section は数えない")
    }

    /// 同梱の広げるプリセットには、切ってある段も終端も無い。広げる層の数え方が段の数とずれていないかの物差し。
    func testBundledSpreadsRunEveryStageOn714() throws {
        for preset in ETSpatialPresets.all {
            for item in ETShareLink.parse(preset.json, catalog: ETCatalog) {
                var n = ETChainNode(spec: item.spec, values: item.values)
                n.channelSpec = item.channelSpec
                XCTAssertEqual(ETStageRun.resolve(n, on: ETLayerBus(channels: 12)).state, .runs,
                               "\(preset.id) \(item.spec.name)")
            }
        }
    }

    // MARK: - JSFX を足したとき

    /// 3 本以上を出すスクリプトは、足しただけで全部の出口が使われる。
    func testScriptsWithMoreThanTwoOutputsStartOnAll() throws {
        XCTAssertEqual([0, 1, 2, 3, 12].map(ETStageRun.initialChannel(scriptOutputs:)), [-1, -1, -1, -2, -2])
        var n = ETChainNode(spec: ETEffect.external(type: "External:jsfx:x", name: "x", category: "JSFX"), values: [])
        n.externalID = "jsfx:x"
        n.channelSpec = ETStageRun.initialChannel(scriptOutputs: 12)
        XCTAssertEqual(ETStageRun.reach(of: n) { _ in 12 }, Set(2..<12))
    }

    // MARK: - Section の札

    /// 閉じた Section でも、配下が外れているわけが分かる。
    func testSectionReportsWhatItsEffectsReport() throws {
        func placed(_ type: String, _ channel: String?, on bus: ETLayerBus, enabled: Bool = true) throws -> ETChainNode {
            var n = try node(type, channel: channel)
            n.enabled = enabled
            n.run = ETStageRun.resolve(n, on: bus)
            return n
        }
        let phone = ETLayerBus(channels: 2)
        XCTAssertNil(ETSectionRest([]))
        XCTAssertNil(ETSectionRest([try placed("VolumePlugin", nil, on: phone)]))

        // 一部だけ外れているときは、数を出せる。切ってある段と、測るだけの段は数えない。
        let part = try XCTUnwrap(ETSectionRest([
            try placed("VolumePlugin", nil, on: phone),
            try placed("VolumePlugin", "56", on: phone),
            try placed("VolumePlugin", "78", on: phone),
            try placed("VolumePlugin", "910", on: phone, enabled: false),
            try placed("LevelMeterPlugin", "56", on: phone),
        ]))
        XCTAssertEqual(part.state, .missing)
        XCTAssertEqual([part.count, part.total], [2, 3])
        XCTAssertFalse(part.isWhole)

        // 鎖ごと譲っているときは、全部。
        let yields = ETLayerBus(channels: 2, engine: 12, yields: true)
        let whole = try XCTUnwrap(ETSectionRest([
            try placed("VolumePlugin", nil, on: yields),
            try placed("LevelMeterPlugin", nil, on: yields),
            try placed("VolumePlugin", "56", on: yields),
        ]))
        XCTAssertEqual(whole.state, .yielded)
        XCTAssertTrue(whole.isWhole)
        XCTAssertEqual(whole.total, 2)
    }
}
