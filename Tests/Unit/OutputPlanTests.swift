//  OutputPlanTests.swift
//  何本でどう出すか（Audio/OutputPlan.swift）と、空間オーディオの出口の時間の決まり（Audio/SpatialTiming.swift）。
//
//  壊れると: 組み直しが止まらない、2ch の機器へ 12ch を畳んで出す、選んだプリセットが鳴らない、
//  コントロールセンターで空間オーディオを二度と入れられない、AirPods のための広げ方が
//  オーディオ機器の空いている端子から鳴る。

import XCTest

final class OutputPlanTests: XCTestCase {

    private func node(_ channel: String, on: Bool = true) throws -> ETChainNode {
        let spec = try XCTUnwrap(ETCatalog.first { $0.type == "VolumePlugin" })
        var n = ETChainNode(spec: spec, values: spec.defaults)
        n.channelSpec = ETChannel.spec(from: channel)
        n.enabled = on
        return n
    }

    private func reach(_ channels: String..., on: Bool = true) throws -> ETChainReach {
        ETChainReach(try channels.map { try node($0, on: on) })
    }

    private static let pods = ETOutputPort(channels: 2, support: .confirmed, spatialOn: true)
    private static let podsOff = ETOutputPort(channels: 2, support: .confirmed, spatialOn: false)
    private static let plain = ETOutputPort(channels: 2)

    private func decide(_ port: ETOutputPort, _ edit: (inout ETOutputSituation) -> Void = { _ in }) -> ETOutputPlan {
        var s = ETOutputSituation(port: port)
        edit(&s)
        return ETOutputPlan.decide(s)
    }

    // MARK: - 出力ごと

    /// 2ch の出力には、鎖が何を使っていても、何を選んであっても 2ch で出す。
    func testTwoChannelOutputStaysTwoChannels() throws {
        XCTAssertEqual(ETOutputPlan.stereo.channels, 2)
        XCTAssertFalse(ETOutputPlan.stereo.spatial || ETOutputPlan.stereo.spreads)
        for chain in [ETChainReach(), try reach("34"), try reach("56")] {
            for pick in [nil, .quad, .height714] as [ETSurroundLayout?] {
                for channels in [1, 2] {
                    let plan = decide(ETOutputPort(channels: channels)) {
                        $0.chain = chain
                        $0.airPods = pick
                        $0.speakers = pick
                    }
                    XCTAssertEqual(plan, .stereo)
                }
            }
        }
        XCTAssertEqual(decide(Self.pods), .stereo, "AirPods でも、使うものが無ければ 2ch")
    }

    /// AirPods では、入れてあるプリセットが必ず鳴る。鎖が多チャンネルでも変わらない。
    func testAirPodsPlayThePick() throws {
        for layout in ETSurroundLayout.allCases {
            for chain in [ETChainReach(), try reach("34"), try reach("56"), try reach("1314")] {
                let plan = decide(Self.pods) { $0.airPods = layout; $0.chain = chain }
                XCTAssertEqual(plan.channels, layout.channels)
                XCTAssertEqual([plan.layout, plan.spread], [layout, layout])
                XCTAssertNil(plan.chainLayout, "鎖はステレオのつもりで動く")
            }
        }
        // スピーカーのために選んだものは、AirPods では使わない。
        XCTAssertEqual(decide(Self.pods) { $0.speakers = .height714 }, .stereo)
    }

    /// 選んでいなければ、鎖が自分で広げる。
    func testAirPodsFollowTheChain() throws {
        for (chain, layout) in [(try reach("34"), ETSurroundLayout.quad), (try reach("56"), .height714)] {
            let plan = decide(Self.pods) { $0.chain = chain }
            XCTAssertEqual([plan.layout, plan.chainLayout], [layout, layout])
            XCTAssertFalse(plan.spreads)
        }
        XCTAssertEqual(decide(Self.pods) { $0.chain = try! reach("1314") }, .stereo, "7.1.4 に無いチャンネルだけ")
        // 段を切っただけでは戻さない（入切するたびに音が切れる）。止まっていたら、切ってあるものでは始めない。
        let own = decide(Self.pods) { $0.chain = try! reach("56") }
        let off = try reach("56", on: false)
        XCTAssertEqual(decide(Self.pods) { $0.chain = off; $0.plan = own; $0.running = true }, own)
        XCTAssertEqual(decide(Self.pods) { $0.chain = off; $0.plan = own }, .stereo)
        XCTAssertEqual(decide(Self.pods) { $0.plan = own; $0.running = true }, .stereo, "段を消せば戻る")
    }

    /// 本物の多チャンネル出力。その本数で出し、鎖が自分で使っていれば何も重ねない。
    func testRealMultichannelOutput() throws {
        for channels in [3, 4, 6, 8, 12, 16] {
            let port = ETOutputPort(channels: channels)
            let plain = decide(port)
            XCTAssertEqual(plain.channels, channels)
            XCTAssertFalse(plain.spatial || plain.spreads)
            for chain in [try reach("3"), try reach("34"), try reach("56"), try reach("1314")] {
                XCTAssertEqual(decide(port) { $0.chain = chain; $0.speakers = .height714 }, plain)
            }
            // AirPods のために入れたものは、ここでは鳴らさない。
            XCTAssertEqual(decide(port) { $0.airPods = .height714 }, plain)
        }
        XCTAssertEqual(decide(ETOutputPort(channels: 40)).channels, 16)

        // 7.1.4 は 6 本から、4ch のものは 4・5 本だけ。
        func spreads(_ channels: Int, _ layout: ETSurroundLayout) -> Bool {
            let plan = decide(ETOutputPort(channels: channels)) { $0.speakers = layout }
            XCTAssertEqual(plan.channels, channels)
            XCTAssertNil(plan.layout)
            XCTAssertEqual(plan.spread, layout.fits(channels) ? layout : nil)
            return plan.spreads
        }
        XCTAssertEqual([3, 4, 5, 6, 8, 12, 16].map { spreads($0, .height714) },
                       [false, false, false, true, true, true, true])
        XCTAssertEqual([4, 5, 6, 8].map { spreads($0, .quad) }, [true, true, false, false])
    }

    // MARK: - 同じ答え

    /// **組み直したあとに同じ問いを出すと、必ず同じ答えになる。**違うと組み直しが止まらない。
    /// 前は、本物の多チャンネル出力でプリセットを選ぶと、答えと組んだ形が食い違って再起動を繰り返した。
    func testDecidingAgainChangesNothing() throws {
        let ports = [1, 2, 3, 4, 5, 6, 8, 12, 16].flatMap { channels in
            [ETSpatialSupport.unknown, .guessed, .confirmed].flatMap { support in
                [true, false].map { ETOutputPort(channels: channels, support: support, spatialOn: $0) }
            }
        }
        let chains = [ETChainReach(), try reach("34"), try reach("56"), try reach("1314"), try reach("56", on: false)]
        let picks: [ETSurroundLayout?] = [nil, .quad, .height714]
        let before = [ETOutputPlan.stereo, decide(Self.pods) { $0.airPods = .height714 },
                      decide(Self.pods) { $0.chain = chains[1] }, decide(ETOutputPort(channels: 8)) { $0.speakers = .height714 }]
        var count = 0
        for port in ports { for chain in chains { for airPods in picks { for speakers in picks { for old in before {
            for flags in 0..<32 {
                var s = ETOutputSituation(port: port, chain: chain, airPods: airPods, speakers: speakers, plan: old,
                                          running: flags & 1 != 0, remote: flags & 2 != 0, choosing: flags & 4 != 0,
                                          covered: flags & 8 != 0, background: flags & 16 != 0)
                let first = ETOutputPlan.decide(s)
                s.plan = first
                s.running = true
                guard ETOutputPlan.decide(s) != first else { count += 1; continue }
                return XCTFail("答えが揺れる: \(s)")
            }
        } } } } }
        XCTAssertGreaterThan(count, 100_000)
    }

    // MARK: - コントロールセンター

    /// 空間オーディオが切ってあればステレオ。選ぶ画面を開いている間だけ、入れ直せるように多チャンネルで出す。
    func testTheScreenUnlocksControlCenter() {
        XCTAssertEqual(decide(Self.podsOff) { $0.airPods = .height714 }, .stereo)
        let open = decide(Self.podsOff) { $0.airPods = .height714; $0.choosing = true }
        XCTAssertTrue(open.spatial && open.spreads)
        // 何も選んでいなくても入れられる。入ったら、使うものが無いのでステレオへ戻る。
        XCTAssertTrue(decide(Self.podsOff) { $0.choosing = true }.spatial)
        XCTAssertEqual(decide(Self.pods) { $0.choosing = true }, .stereo)
        XCTAssertEqual(decide(Self.plain) { $0.choosing = true }, .stereo, "対応していない出力では出さない")
        XCTAssertEqual(decide(Self.podsOff) { $0.choosing = true; $0.background = true }, .stereo)
    }

    /// コントロールセンターを開いている間は、いま出している形を変えない。
    func testControlCenterKeepsTheShape() {
        let on = decide(Self.pods) { $0.airPods = .height714 }
        XCTAssertEqual(decide(Self.podsOff) { $0.airPods = .height714; $0.plan = on; $0.running = true; $0.covered = true }, on)
        XCTAssertEqual(decide(Self.podsOff) { $0.airPods = .height714; $0.plan = on; $0.running = true }, .stereo)
        XCTAssertEqual(decide(Self.podsOff) { $0.airPods = .height714; $0.covered = true }, .stereo, "ステレオから勝手に始めない")
    }

    /// PC の鎖を編集している間は、いまの形のまま。出力が替わったときだけ合わせる。
    func testRemoteKeepsTheShape() throws {
        let spread = decide(Self.pods) { $0.airPods = .height714 }
        let own = decide(Self.pods) { $0.chain = try! reach("34") }
        for plan in [spread, own, .stereo] {
            let kept = decide(Self.pods) { $0.plan = plan; $0.running = true; $0.remote = true; $0.chain = try! reach("56") }
            XCTAssertEqual(kept, plan)
        }
        XCTAssertEqual(decide(Self.plain) { $0.plan = spread; $0.running = true; $0.remote = true }, .stereo)
    }

    // MARK: - 出力の事実

    private func port(_ kind: ETOutputDevice.Kind, _ name: String, enabled: Bool = false, seen: Bool = false,
                      channels: Int = 2) -> ETOutputPort {
        ETOutputPort(channels: channels, device: ETOutputDevice(kind: kind, uid: "u", name: name),
                     enabled: enabled, seen: seen)
    }

    /// 確かめたことと、名前からの推測を混ぜない。
    func testSupportKeepsGuessesApart() {
        XCTAssertEqual(port(.bluetooth, "AirPods Pro", enabled: true).support, .confirmed)
        XCTAssertEqual(port(.bluetooth, "AirPods Pro").support, .guessed)
        XCTAssertEqual(port(.bluetooth, "書斎のイヤホン", seen: true).support, .confirmed)
        XCTAssertEqual(port(.bluetooth, "書斎のイヤホン").support, .unknown)
        XCTAssertEqual(port(.bluetooth, "Beats Pill").support, .unknown)
        // 本体のスピーカーも true を返すが、この出口からは鳴らない。
        let speaker = port(.speaker, "iPhone", enabled: true, seen: true)
        XCTAssertEqual(speaker, ETOutputPort(channels: 2))
        XCTAssertEqual(ETOutputPort(channels: 2, device: nil, enabled: true, seen: true), ETOutputPort(channels: 2))
    }

    func testState() {
        XCTAssertEqual(Self.pods.state, .on)
        XCTAssertEqual(Self.podsOff.state, .off)
        XCTAssertEqual(port(.bluetooth, "AirPods").state, .off)
        XCTAssertEqual(Self.plain.state, .away)
        XCTAssertEqual(ETOutputPort(channels: 8, support: .confirmed, spatialOn: true).state, .speakers)
    }

    // MARK: - 層から見える出力

    func testLayersSeeTheirWidth() throws {
        let spread = decide(Self.pods) { $0.airPods = .height714 }
        XCTAssertEqual(spread.bus(for: .main), ETLayerBus(channels: 2, engine: 12))
        XCTAssertEqual(spread.bus(for: .surround), ETLayerBus(channels: 12))
        XCTAssertEqual(spread.bus(for: .correction), ETLayerBus(channels: 12, widens: true))
        let own = decide(Self.pods) { $0.chain = try! reach("56") }
        XCTAssertEqual(own.bus(for: .main), ETLayerBus(channels: 12))
        XCTAssertEqual(own.bus(for: .correction), ETLayerBus(channels: 12, widens: true))
        // 本物の出力では、補正は置いた Ch のまま。
        XCTAssertEqual(decide(ETOutputPort(channels: 8)).bus(for: .correction), ETLayerBus(channels: 8))
        for layer in ETChainLayer.allCases {
            XCTAssertEqual(ETOutputPlan.stereo.bus(for: layer), ETLayerBus(channels: 2))
        }
    }

    // MARK: - 時間の決まり

    /// 休みから起きるときは待たない。待つと、届き始めた音の頭が欠ける
    /// （欠ける量は Tests/Native/link/link_jitter.c）。
    func testWakingNeverWaits() {
        XCTAssertEqual(ETSpatialTiming.holdUntil(lastStop: 100, waking: true), 0)
        XCTAssertGreaterThan(ETSpatialTiming.holdUntil(lastStop: 100, waking: false), 101)
    }

    func testAddedDelay() {
        XCTAssertEqual(ETSpatialTiming.added * 1000, 160, accuracy: 0.001)
    }
}
