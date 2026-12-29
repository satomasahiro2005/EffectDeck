//  ChainLayerTests.swift
//  鎖・広げる層・出力補正の 3 つの層の数え方と、後ろの 2 つに入れるものの段取り（DSP/ChainLayer.swift）。
//
//  壊れると: slot の数え違いで別の段を消す、片方の層を替えただけでもう片方まで作り直す、
//  名前を付け替えただけで音が切れる、切っても効いたまま。

import XCTest

final class ChainLayerTests: XCTestCase {

    // MARK: - slot

    private func counts(_ main: Int, _ surround: Int, _ correction: Int) -> (ETChainLayer) -> Int {
        { [.main: main, .surround: surround, .correction: correction][$0]! }
    }

    func testLocate() {
        func at(_ slot: Int, _ c: (ETChainLayer) -> Int) -> String {
            ETChainSlots.locate(slot, count: c).map { "\($0.layer) \($0.local)" } ?? "-"
        }
        let all = counts(3, 2, 1)
        XCTAssertEqual((-1...6).map { at($0, all) },
                       ["-", "main 0", "main 1", "main 2", "surround 0", "surround 1", "correction 0", "-"])
        // 空の層は飛ばす。
        XCTAssertEqual(at(0, counts(0, 0, 1)), "correction 0")
        XCTAssertEqual(at(0, counts(0, 2, 1)), "surround 0")
        XCTAssertEqual(at(3, counts(3, 0, 1)), "correction 0")
        XCTAssertEqual(at(0, counts(0, 0, 0)), "-")
    }

    /// 層の先頭から数えても、全部の並びで数えても同じ段を指す。
    func testStartRoundTrips() {
        for c in [counts(3, 2, 1), counts(0, 2, 1), counts(3, 0, 1), counts(1, 1, 0)] {
            for layer in ETChainLayer.allCases {
                for local in 0..<c(layer) {
                    let slot = ETChainSlots.start(of: layer, count: c) + local
                    let back = ETChainSlots.locate(slot, count: c)
                    XCTAssertEqual(back?.layer, layer)
                    XCTAssertEqual(back?.local, local)
                }
            }
        }
    }

    func testSplit() {
        let parts = ETChainSlots.split(IndexSet([1, 3, 4, 5, 9]), count: counts(3, 2, 1))
        XCTAssertEqual(parts, [.main: IndexSet([1]), .surround: IndexSet([0, 1]), .correction: IndexSet([0])])
        XCTAssertEqual(ETChainSlots.split(IndexSet([7]), count: counts(3, 2, 1)), [:])
    }

    // MARK: - 段取り

    private func t(_ device: String = "A", _ preset: String = "P", _ stamp: UInt8 = 1) -> ETLayerTarget {
        ETLayerTarget(device: device, preset: preset, stamp: Data([stamp]))
    }

    private func step(on: Bool = true, remote: Bool = false, ready: Bool = true,
                      wanted: ETLayerTarget?, loaded: ETLayerTarget?) -> ETLayerStep? {
        ETLayerPolicy.step(ETLayerState(isOn: on, isRemote: remote, ready: ready, wanted: wanted, loaded: loaded))
    }

    func testLoadsWhatIsWanted() {
        XCTAssertEqual(step(wanted: t(), loaded: nil), .load(t()))
        XCTAssertNil(step(wanted: nil, loaded: nil))
        XCTAssertNil(step(wanted: t(), loaded: t()))
        XCTAssertNil(step(on: false, wanted: t(), loaded: nil))
    }

    func testUnloads() {
        XCTAssertEqual(step(wanted: nil, loaded: t()), .unload)
        XCTAssertEqual(step(on: false, wanted: t(), loaded: t()), .unload)
        XCTAssertEqual(step(remote: true, wanted: t(), loaded: t()), .unload)
        XCTAssertEqual(step(wanted: t(), loaded: nil), .load(t()), "リモートから戻ったら入れ直す")
    }

    /// 出力先が替わったら、同じプリセットでも読み直す。上書きと選び直しも。
    func testReloads() {
        XCTAssertEqual(step(wanted: t("B"), loaded: t("A")), .load(t("B")))
        XCTAssertEqual(step(wanted: t("A", "P", 2), loaded: t("A", "P", 1)), .load(t("A", "P", 2)))
        XCTAssertEqual(step(wanted: t("A", "Q", 2), loaded: t("A", "P", 1)), .load(t("A", "Q", 2)))
    }

    /// 名前の付け替え（フォルダへ動かすのも）は中身が同じなので、段に触らない。
    func testRenameKeepsTheSound() {
        XCTAssertEqual(step(wanted: t("A", "Q", 1), loaded: t("A", "P", 1)), .relabel(t("A", "Q", 1)))
    }

    func testNotReadyDoesNothing() {
        XCTAssertNil(step(ready: false, wanted: t("B"), loaded: t("A")))
        XCTAssertNil(step(on: false, ready: false, wanted: t(), loaded: t()))
        XCTAssertNil(step(ready: false, wanted: t(), loaded: nil))
    }

    func testStampIgnoresKeyOrder() {
        let a: [[String: Any]] = [["a": 1, "b": 2]]
        let b: [[String: Any]] = [["b": 2, "a": 1]]
        let c: [[String: Any]] = [["a": 1, "b": 3]]
        XCTAssertEqual(ETLayerTarget.stamp(a), ETLayerTarget.stamp(b))
        XCTAssertNotEqual(ETLayerTarget.stamp(a), ETLayerTarget.stamp(c))
        XCTAssertFalse(ETLayerTarget.stamp(a).isEmpty)
        // JSON にできない値でも落ちない。
        let bad: [[String: Any]] = [["v": Double.nan]]
        XCTAssertEqual(ETLayerTarget.stamp(bad), Data())
    }
}
