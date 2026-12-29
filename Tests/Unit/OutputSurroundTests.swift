//  OutputSurroundTests.swift
//  鎖の下の行で選んだものの入れ物（DSP/OutputSurroundCore.swift）と、プリセットの付け替え・削除に
//  付いていくこと（PresetStoreCore）。
//
//  壊れると: AirPods のために入れたものがスピーカーでも鳴る、名前を付け替えると外れる、
//  使えなくなったプリセットを選んだまま残る。

import XCTest

final class OutputSurroundTests: XCTestCase {

    private func form(_ vl: Double = 0) -> [[String: Any]] {
        [["nm": "Volume", "en": true, "vl": vl]]
    }

    private func stores(_ presets: [String: Any]) -> (presets: PresetStoreCore, core: ETSurroundStoreCore) {
        let s = ETMemoryStorage()
        s.set(presets, forKey: PresetStoreCore.key)
        return (PresetStoreCore(storage: s, patch: { _, _ in }), ETSurroundStoreCore(storage: s))
    }

    func testPickNames() {
        for pick in [ETSurroundPick.system("Upmix"), .user("A"), .user("F/system:B")] {
            XCTAssertEqual(ETSurroundPick(raw: pick.raw), pick)
        }
        XCTAssertNil(ETSurroundPick(raw: "arena"))
        XCTAssertEqual(ETSurroundPick.user("Live/My Stage").title, "My Stage")
        XCTAssertEqual(ETSurroundPick.system("Upmix").title, "Upmix")
    }

    /// 切っても選んだものは残る。同じなら書かない。
    func testRoundTrip() {
        let s = ETMemoryStorage()
        let core = ETSurroundStoreCore(storage: s)
        XCTAssertFalse(core.isOn(.airPods))
        XCTAssertNil(core.pick(.airPods))
        core.set(nil, on: false, for: .airPods)
        XCTAssertEqual(s.writes, 0)
        core.set(.system("Arena Stage"), on: true, for: .airPods)
        let w = s.writes
        core.set(.system("Arena Stage"), on: true, for: .airPods)
        XCTAssertEqual(s.writes, w)
        core.set(.user("Live/My Stage"), on: false, for: .airPods)
        let again = ETSurroundStoreCore(storage: s)
        XCTAssertEqual(again.pick(.airPods), .user("Live/My Stage"))
        XCTAssertFalse(again.isOn(.airPods))
        XCTAssertTrue(s.rejected.isEmpty)
    }

    /// AirPods とスピーカーは別々に選ぶ。
    func testUsesAreIndependent() {
        let core = ETSurroundStoreCore(storage: ETMemoryStorage())
        core.set(.system("Upmix"), on: true, for: .airPods)
        XCTAssertNil(core.pick(.speakers))
        XCTAssertFalse(core.isOn(.speakers))
        core.set(.system("Club Stage"), on: true, for: .speakers)
        core.set(.system("Upmix"), on: false, for: .airPods)
        XCTAssertEqual(core.pick(.speakers), .system("Club Stage"))
        XCTAssertTrue(core.isOn(.speakers))
    }

    /// 自分のプリセットの名前を付け替えたら付いていき、消したら外れて切になる。同梱のものは動かない。
    func testFollowsPresetNames() {
        for use in ETSurroundUse.allCases {
            let x = stores(["A": form(1), "F/B": form(2)])
            x.core.set(.user("A"), on: true, for: use)
            x.presets.rename("A", to: "C")
            XCTAssertEqual(x.core.pick(use), .user("C"))
            XCTAssertTrue(x.core.isOn(use))
            x.presets.remove("C")
            XCTAssertNil(x.core.pick(use))
            XCTAssertFalse(x.core.isOn(use))

            x.core.set(.user("F/B"), on: true, for: use)
            x.presets.renameFolder("F", to: "G")
            XCTAssertEqual(x.core.pick(use), .user("G/B"))
            x.core.set(.system("Upmix"), on: true, for: use)
            x.core.retarget([(from: "Upmix", to: nil)])
            XCTAssertEqual(x.core.pick(use), .system("Upmix"))
            XCTAssertTrue(x.core.isOn(use))
        }
    }

    func testSwapResolvesOnce() {
        let core = ETSurroundStoreCore(storage: ETMemoryStorage())
        core.set(.user("A"), on: true, for: .airPods)
        core.retarget([(from: "A", to: "B"), (from: "B", to: "A")])
        XCTAssertEqual(core.pick(.airPods), .user("B"))
    }

    /// ステレオのもので上書きしたら、消したときと同じく外す。前は、選んであるのに何も掛からなかった。
    func testOverwritingWithStereoClearsThePick() {
        let stereo = ETSurroundChoice(pick: .user("A"), isOn: true, layout: nil)
        XCTAssertEqual(stereo.checked(), ETSurroundChoice())
        XCTAssertNil(stereo.active)
        let good = ETSurroundChoice(pick: .user("A"), isOn: true, layout: .height714)
        XCTAssertEqual(good.checked(), good)
        XCTAssertEqual(good.active, .height714)
        XCTAssertNil(ETSurroundChoice(pick: .user("A"), isOn: false, layout: .height714).active)
        XCTAssertEqual(ETSurroundChoice().checked(), ETSurroundChoice())
    }

    func testOfferIsShownOnce() {
        let s = ETMemoryStorage()
        let core = ETSurroundStoreCore(storage: s)
        XCTAssertFalse(core.isOffered)
        core.setOffered()
        core.setOffered()
        XCTAssertEqual(s.writes, 1)
        XCTAssertTrue(ETSurroundStoreCore(storage: s).isOffered)
    }
}
