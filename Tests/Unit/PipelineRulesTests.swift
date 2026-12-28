//  PipelineRulesTests.swift
//  鎖の意味と正規形を、並びだけで確かめる。
//
//  ここで試すのは **Node を知らない純粋関数だけ**（ETPipelineAnalysis と
//  ETRootResetRule）。模型（EffeTuneDSP）は AVFoundation と SwiftUI を連れてくるので
//  実機なしでは動かせない。判断をあちらから出してあるのはそのため。
//
//  記法（設計の議論と揃えてある）:
//
//      X, Y, Z   段
//      A+        Section("A", 入)
//      A-        Section("A", 切)
//      O+        名前の無い普通の Section（入）
//      O-        同（切）
//      R         rootReset
//
//  **O+ と R を取り違えないことが、この一式のいちばんの目的。**
//  渡す形ではどちらも `Section(cm: "")` になるが、こちらの中では別物で、
//  R だけが掃除の対象になる。

import XCTest

// MARK: - 並びを組み立てる

/// 試すための 1 段。`ETPipelineAnalysis` が要るのは役目・身元・入切だけ。
private struct Item {
    let id = UUID()
    let role: ETItemRole
    let name: String
    let enabled: Bool
    /// 見出し（失敗したときにどの段かが分かるように）。
    let label: String
}

private func effect(_ label: String) -> Item {
    Item(role: .effect, name: "", enabled: true, label: label)
}
private func section(_ label: String, _ name: String, on: Bool = true) -> Item {
    Item(role: .section, name: name, enabled: on, label: label)
}
private func reset() -> Item {
    Item(role: .rootReset, name: "", enabled: true, label: "R")
}

private extension Array where Element == Item {
    var roles: [ETItemRole] { map(\.role) }
    var ids: [UUID] { map(\.id) }
    var flags: [Bool] { map(\.enabled) }
    var analysis: ETPipelineAnalysis {
        ETPipelineAnalysis.analyze(roles: roles, ids: ids, enabled: flags)
    }
    /// 正規形へ落とした並び。
    var normalized: [Item] {
        let keep = ETRootResetRule.keep(roles: roles)
        return indices.filter { keep[$0] }.map { self[$0] }
    }
    /// 見た目の記号。失敗したときに読めるように。
    var shape: String {
        map { item in
            switch item.role {
            case .effect:    return item.label
            case .rootReset: return "R"
            case .section:
                let body = item.name.isEmpty ? "O" : item.name
                return body + (item.enabled ? "+" : "-")
            }
        }.joined(separator: " ")
    }
}

// MARK: - 1. 不変条件

/// 設計で決めた「正しい形」。**すべての変形のあとでこれを通す。**
private func assertCanonical(_ items: [Item],
                             _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
    let roles = items.roles

    // 頭に印は来ない（まだ root に居る）。
    if roles.first == .rootReset {
        XCTFail("頭に R が居る: \(items.shape) \(message)", file: file, line: line)
    }
    // 末尾に印は来ない（戻した先に何も無い）。
    if roles.last == .rootReset {
        XCTFail("末尾に R が居る: \(items.shape) \(message)", file: file, line: line)
    }
    // 印は並ばない。
    for i in roles.indices.dropLast() where roles[i] == .rootReset && roles[i + 1] == .rootReset {
        XCTFail("R が並んでいる: \(items.shape) \(message)", file: file, line: line)
    }
    // 印の後ろ、次の Section より前に段が在る。
    for i in roles.indices where roles[i] == .rootReset {
        var found = false
        var j = i + 1
        while j < roles.count, roles[j] != .section {
            if roles[j] == .effect { found = true; break }
            j += 1
        }
        if !found {
            XCTFail("R の後ろに段が無い: \(items.shape) \(message)", file: file, line: line)
        }
    }
    // 身元が重なっていない。
    XCTAssertEqual(Set(items.ids).count, items.count,
                   "身元が重なっている: \(items.shape) \(message)", file: file, line: line)
    // もう一度通しても変わらない。
    XCTAssertEqual(items.normalized.shape, items.shape,
                   "正規形ではない: \(items.shape) \(message)", file: file, line: line)
}

// MARK: - 2. 所属と gate

final class PipelineAnalysisTests: XCTestCase {

    /// A01〜A12。**O+ / O- と R を取り違えない**ことをここで直に押さえる。
    func testOwnerAndGate() {
        let cases: [(name: String, items: [Item], owner: [String?], gate: [UInt8])] = [
            ("A01 X Y",            [effect("X"), effect("Y")],                                   [nil, nil],    [1, 1]),
            ("A02 A+ X Y",         [section("A", "A"), effect("X"), effect("Y")],                ["A", "A"],    [1, 1]),
            ("A03 A- X Y",         [section("A", "A", on: false), effect("X"), effect("Y")],     ["A", "A"],    [0, 0]),
            ("A04 A+ X B- Y",      [section("A", "A"), effect("X"),
                                    section("B", "B", on: false), effect("Y")],                  ["A", "B"],    [1, 0]),
            ("A05 A+ X R Y",       [section("A", "A"), effect("X"), reset(), effect("Y")],       ["A", nil],    [1, 1]),
            ("A06 A- X R Y",       [section("A", "A", on: false), effect("X"),
                                    reset(), effect("Y")],                                        ["A", nil],    [0, 1]),
            ("A07 A- X R Y B- Z",  [section("A", "A", on: false), effect("X"), reset(),
                                    effect("Y"), section("B", "B", on: false), effect("Z")],     ["A", nil, "B"], [0, 1, 0]),
            ("A08 O+ X",           [section("O", ""), effect("X")],                              ["O"],         [1]),
            ("A09 O- X",           [section("O", "", on: false), effect("X")],                   ["O"],         [0]),
            ("A10 A+ R X",         [section("A", "A"), reset(), effect("X")],                    [nil],         [1]),
            ("A11 A- R X",         [section("A", "A", on: false), reset(), effect("X")],         [nil],         [1]),
            ("A12 A+ R X B+ Y",    [section("A", "A"), reset(), effect("X"),
                                    section("B", "B"), effect("Y")],                             [nil, "B"],    [1, 1]),
        ]

        for c in cases {
            let a = c.items.analysis
            let effects = c.items.filter { $0.role == .effect }
            XCTAssertEqual(effects.count, c.owner.count, "\(c.name) の数が合わない")

            for (i, e) in effects.enumerated() {
                let owner = a.owner(of: e.id)
                let expected = c.owner[i].flatMap { label in
                    c.items.first { $0.role == .section && $0.label == label }?.id
                }
                XCTAssertEqual(owner, expected,
                               "\(c.name): \(e.label) の持ち主。並びは \(c.items.shape)")
                XCTAssertEqual(a.gate(of: e.id), c.gate[i],
                               "\(c.name): \(e.label) の gate。並びは \(c.items.shape)")
            }
        }
    }

    /// **切ってある名前無し Section は配下を止める。**R と同じに扱うと音が変わる。
    func testDisabledUnnamedSectionStillGates() {
        let items = [section("O", "", on: false), effect("X")]
        XCTAssertEqual(items.analysis.gate(of: items[1].id), 0)

        // 同じ形を R にすると止まらない。**この差が O と R を分ける理由。**
        let asReset = [reset(), effect("X")]
        XCTAssertEqual(asReset.analysis.gate(of: asReset[1].id), 1)
    }

    /// 配下は Analysis だけが知っている（画面は range を数えない）。
    func testMembers() {
        let a = section("A", "A"), x = effect("X"), y = effect("Y")
        let items = [a, x, reset(), y]
        XCTAssertEqual(items.analysis.members(of: a.id), [x.id])
    }
}

// MARK: - 3. 正規形

final class RootResetNormalizeTests: XCTestCase {

    /// N01〜N12。
    func testNormalizeTable() {
        let cases: [(name: String, before: [Item], after: String)] = [
            ("N01 R X",          [reset(), effect("X")],                                    "X"),
            ("N02 A+ X R",       [section("A", "A"), effect("X"), reset()],                 "A+ X"),
            ("N03 A+ R X",       [section("A", "A"), reset(), effect("X")],                 "A+ R X"),
            ("N04 A+ X R Y",     [section("A", "A"), effect("X"), reset(), effect("Y")],    "A+ X R Y"),
            ("N05 A+ X R R Y",   [section("A", "A"), effect("X"), reset(), reset(), effect("Y")],
                                                                                            "A+ X R Y"),
            ("N06 A+ X R B+ Y",  [section("A", "A"), effect("X"), reset(),
                                  section("B", "B"), effect("Y")],                          "A+ X B+ Y"),
            ("N07 A+ R B+ X",    [section("A", "A"), reset(), section("B", "B"), effect("X")],
                                                                                            "A+ B+ X"),
            ("N08 A+ R X B+ Y",  [section("A", "A"), reset(), effect("X"),
                                  section("B", "B"), effect("Y")],                          "A+ R X B+ Y"),
            ("N09 A+ R X Y",     [section("A", "A"), reset(), effect("X"), effect("Y")],    "A+ R X Y"),
            ("N10 O+ R X",       [section("O", ""), reset(), effect("X")],                  "O+ R X"),
            ("N11 O- R X",       [section("O", "", on: false), reset(), effect("X")],       "O- R X"),
            ("N12 A+ R R R X",   [section("A", "A"), reset(), reset(), reset(), effect("X")],
                                                                                            "A+ R X"),
        ]

        for c in cases {
            XCTAssertEqual(c.before.normalized.shape, c.after, c.name)
            assertCanonical(c.before.normalized, c.name)
        }
    }

    /// **`A+ R X` を `A+ X` に戻してはいけない。**A が空でも印は要る。
    /// 消すと X が A のものになり、あとで A を切ったときに X まで止まる。
    func testEmptySectionKeepsItsReset() {
        let items = [section("A", "A"), reset(), effect("X")]
        XCTAssertEqual(items.normalized.shape, "A+ R X")

        // 意味が変わっていないことも直に見る。
        let before = items.analysis
        let after = items.normalized.analysis
        XCTAssertNil(before.owner(of: items[2].id))
        XCTAssertNil(after.owner(of: items[2].id))
    }

    /// 2 度掛けても変わらない。
    func testIdempotent() {
        for items in Self.everyShape(upTo: 5) {
            let once = items.normalized
            let twice = once.normalized
            XCTAssertEqual(twice.shape, once.shape, "2 度目で変わった: \(items.shape)")
        }
    }

    /// **段と普通の Section は触らない。**落としてよいのは R だけ。
    func testOnlyResetsAreRemoved() {
        for items in Self.everyShape(upTo: 5) {
            let kept = items.normalized
            let before = items.filter { $0.role != .rootReset }.map(\.id)
            let after = kept.filter { $0.role != .rootReset }.map(\.id)
            XCTAssertEqual(before, after, "R 以外が動いた: \(items.shape) → \(kept.shape)")
        }
    }

    /// 意味（段ごとの持ち主と gate）が変わらない。
    func testSemanticsPreserved() {
        for items in Self.everyShape(upTo: 5) {
            let before = items.analysis
            let after = items.normalized.analysis
            for e in items where e.role == .effect {
                XCTAssertEqual(before.owner(of: e.id), after.owner(of: e.id),
                               "持ち主が変わった: \(items.shape)")
                XCTAssertEqual(before.gate(of: e.id), after.gate(of: e.id),
                               "gate が変わった: \(items.shape)")
            }
        }
    }

    /// 長さ n までの並びを全部作る。**数が少ないので総当たりできる。**
    fileprivate static func everyShape(upTo n: Int) -> [[Item]] {
        var out: [[Item]] = []
        func build(_ current: [Item]) {
            if !current.isEmpty { out.append(current) }
            guard current.count < n else { return }
            build(current + [effect("X\(current.count)")])
            build(current + [section("S\(current.count)", "S\(current.count)")])
            build(current + [section("O\(current.count)", "")])
            build(current + [section("D\(current.count)", "", on: false)])
            build(current + [reset()])
        }
        build([])
        return out
    }
}

// MARK: - 4. 組から出す

final class LeaveSectionTests: XCTestCase {

    /// 並びと位置を渡して、印を挿した後の形を返す。nil なら何も起きない。
    private func leave(_ items: [Item], _ label: String) -> [Item]? {
        guard let at = items.firstIndex(where: { $0.label == label }) else { return nil }
        guard let insert = ETRootResetRule.insertion(roles: items.roles,
                                                     enabled: items.flags, at: at) else { return nil }
        var out = items
        out.insert(reset(), at: insert)
        return out
    }

    /// L01 組にただ 1 つの段を外へ。
    func testL01() {
        let items = [section("A", "A"), effect("X")]
        let after = leave(items, "X")
        XCTAssertEqual(after?.shape, "A+ R X")
        assertCanonical(after ?? [])
        XCTAssertNil(after?.analysis.owner(of: items[1].id))
    }

    /// L02 組の最後の段を外へ。
    func testL02() {
        let items = [section("A", "A"), effect("X"), effect("Y")]
        XCTAssertEqual(leave(items, "Y")?.shape, "A+ X R Y")
    }

    /// L03 **途中の段を外すと、後ろも一緒に出る。**
    /// 上流の形には組の終わりが無いので、これは避けられない。仕様として固定する。
    func testL03() {
        let items = [section("A", "A"), effect("X"), effect("Y")]
        let after = leave(items, "X")
        XCTAssertEqual(after?.shape, "A+ R X Y")
        let a = after!.analysis
        XCTAssertNil(a.owner(of: items[1].id))
        XCTAssertNil(a.owner(of: items[2].id), "Y も root へ出る（形式の制約）")
    }

    /// L04 もう外に居るなら何もしない。
    func testL04() {
        XCTAssertNil(leave([section("A", "A"), reset(), effect("X")], "X"))
    }

    /// L05 root の段は何もしない。
    func testL05() {
        XCTAssertNil(leave([effect("X")], "X"))
    }

    /// L06 切ってある組から出すと、**音が戻る**。
    func testL06() {
        let items = [section("A", "A", on: false), effect("X")]
        let after = leave(items, "X")
        XCTAssertEqual(after?.shape, "A- R X")
        XCTAssertEqual(after?.analysis.gate(of: items[1].id), 1)
    }

    /// L07 **何度繰り返しても増えない。**今回の不具合そのもの。
    func testL07_noGrowth() {
        var items = [section("A", "A"), effect("X")]
        for step in 1...1000 {
            if let next = leave(items, "X") { items = next.normalized }
            XCTAssertEqual(items.shape, "A+ R X", "\(step) 回目で形が変わった")
            assertCanonical(items, "\(step) 回目")
        }
        XCTAssertEqual(items.filter { $0.role == .rootReset }.count, 1)
    }

    /// 印そのものや Section を「外へ出す」ことはできない。
    func testOnlyEffectsLeave() {
        let items = [section("A", "A"), effect("X"), reset(), effect("Y")]
        XCTAssertNil(ETRootResetRule.insertion(roles: items.roles, enabled: items.flags, at: 0))
        XCTAssertNil(ETRootResetRule.insertion(roles: items.roles, enabled: items.flags, at: 2))
    }
}

// MARK: - 8. 上流との突き合わせ

/// **上流そのままの走り方**（dsp-pipeline-descriptor.js:190-212）。
/// こちらの Analyzer を使い回さない。使い回すと同じ間違いを 2 回して一致してしまう。
private func referenceGates(section: [Bool?], enabled: [Bool]) -> [UInt8] {
    var out: [UInt8] = []
    var insideSection = false
    var sectionEnabled = true
    for i in section.indices {
        if let isOn = section[i] {          // Section（R も渡す形では Section）
            insideSection = true
            sectionEnabled = isOn
            continue
        }
        out.append(!insideSection || sectionEnabled ? 1 : 0)
    }
    return out
}

final class WireCodecTests: XCTestCase {

    /// W01/W02 **R も名前無し Section も、渡す形では同じ**になる。
    /// W03/W04 戻すときに R とは推測しない（模型の側の約束。ここでは形だけ見る）。
    func testBothBecomeEmptySection() {
        // 渡す形へ落としたときの「Section か・入っているか」。
        func wire(_ items: [Item]) -> [Bool?] {
            items.map { item in
                switch item.role {
                case .effect:    return nil
                case .section:   return item.enabled
                case .rootReset: return true      // Section(cm: "", enabled: true)
                }
            }
        }
        XCTAssertEqual(wire([reset()]), [true])
        XCTAssertEqual(wire([section("O", "")]), [true])
    }

    /// **音の意味が上流と一致する。**総当たりで確かめる。
    func testGatesMatchUpstream() {
        for items in RootResetNormalizeTests.everyShape(upTo: 6) {
            let mine = items.analysis
            let wire: [Bool?] = items.map { item in
                switch item.role {
                case .effect:    return nil
                case .section:   return item.enabled
                case .rootReset: return true
                }
            }
            let theirs = referenceGates(section: wire, enabled: items.flags)
            let effects = items.filter { $0.role == .effect }
            XCTAssertEqual(effects.count, theirs.count)
            for (i, e) in effects.enumerated() {
                XCTAssertEqual(mine.gate(of: e.id), theirs[i],
                               "上流と違う: \(items.shape) の \(e.label)")
            }
        }
    }
}

// MARK: - 12/13. 乱数と繰り返し

final class PipelineFuzzTests: XCTestCase {

    /// 決まった目を出す乱数。**失敗したら同じ種で再現できる。**
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    /// 操作をでたらめに積んで、毎回 assertCanonical を通す。
    func testRandomMutations() {
        for seed in 1...60 {
            var rng = Seeded(state: UInt64(seed) &* 0x9E3779B97F4A7C15 | 1)
            var items: [Item] = [effect("X0")]
            var serial = 1

            for step in 1...300 {
                switch Int.random(in: 0..<6, using: &rng) {
                case 0:
                    items.insert(effect("X\(serial)"),
                                 at: Int.random(in: 0...items.count, using: &rng))
                    serial += 1
                case 1:
                    let on = Bool.random(using: &rng)
                    let named = Bool.random(using: &rng)
                    items.insert(section("S\(serial)", named ? "S\(serial)" : "", on: on),
                                 at: Int.random(in: 0...items.count, using: &rng))
                    serial += 1
                case 2:
                    guard !items.isEmpty else { break }
                    items.remove(at: Int.random(in: 0..<items.count, using: &rng))
                case 3:
                    guard items.count >= 2 else { break }
                    let from = Int.random(in: 0..<items.count, using: &rng)
                    let to = Int.random(in: 0..<items.count, using: &rng)
                    let moved = items.remove(at: from)
                    items.insert(moved, at: to)
                case 4:
                    guard !items.isEmpty else { break }
                    let at = Int.random(in: 0..<items.count, using: &rng)
                    if let insert = ETRootResetRule.insertion(roles: items.roles,
                                                              enabled: items.flags, at: at) {
                        items.insert(reset(), at: insert)
                    }
                default:
                    break
                }
                items = items.normalized
                assertCanonical(items, "seed=\(seed) step=\(step)")
            }
        }
    }

    /// 出して戻してを繰り返しても、印が積み上がらない。
    func testLeaveAndReturnTorture() {
        let a = section("A", "A")
        let x = effect("X"), y = effect("Y"), z = effect("Z")
        var items = [a, x, y, z]

        for round in 1...300 {
            for target in ["Z", "Y", "X"] {
                // 外へ。
                if let at = items.firstIndex(where: { $0.label == target }),
                   let insert = ETRootResetRule.insertion(roles: items.roles,
                                                          enabled: items.flags, at: at) {
                    items.insert(reset(), at: insert)
                    items = items.normalized
                }
                assertCanonical(items, "round=\(round) 外へ \(target)")
                XCTAssertLessThanOrEqual(items.filter { $0.role == .rootReset }.count, 1,
                                         "印が積み上がった: \(items.shape)")
                // 戻す（印を外す）。
                items = items.filter { $0.role != .rootReset }.normalized
                assertCanonical(items, "round=\(round) 戻す \(target)")
            }
            XCTAssertEqual(items.shape, "A+ X Y Z", "round=\(round) で元に戻らない")
        }
    }
}

// MARK: - 14. 足したものは組の外

final class AddPlacementTests: XCTestCase {

    /// 並びの記法から作る。"A+ X B- R Y" のように空白区切り。
    /// 名前+ / 名前- が Section、R が rootReset、それ以外は段。
    private func chain(_ text: String) -> [Item] {
        text.split(separator: " ").map { token in
            let t = String(token)
            if t == "R" { return reset() }
            if t.hasSuffix("+") || t.hasSuffix("-") {
                let name = String(t.dropLast())
                return section(name, name, on: t.hasSuffix("+"))
            }
            return effect(t)
        }
    }

    /// 計画どおりに足す。印を挿すなら印、そのあとに新しい段 "N"（Section を足すなら "N+"）。
    private func add(_ items: [Item], _ target: ETChainEditing.AddTarget,
                     role: ETItemRole = .effect) -> (items: [Item], new: Item, plan: ETChainEditing.Addition) {
        let plan = ETChainEditing.addition(roles: items.roles, adding: role, to: target)
        var out = items
        var at = plan.index
        if plan.leavesSection { out.insert(reset(), at: at); at += 1 }
        let new = role == .section ? section("N", "N") : effect("N")
        out.insert(new, at: at)
        return (out, new, plan)
    }

    private func owner(_ items: [Item], _ item: Item) -> String? {
        guard let id = items.analysis.owner(of: item.id) else { return nil }
        return items.first { $0.id == id }?.label
    }

    func testEndAfterOpenGroupLeavesIt() {
        let r = add(chain("A+ X"), .end)
        XCTAssertEqual(r.items.shape, "A+ X R N")
        XCTAssertNil(owner(r.items, r.new))
        assertCanonical(r.items)
    }

    func testEndAfterSwitchedOffGroupIsStillOn() {
        // 切った組の末尾に足したものが鳴らない、という訴え。
        let r = add(chain("A- X"), .end)
        XCTAssertEqual(r.items.shape, "A- X R N")
        XCTAssertEqual(r.items.analysis.gate(of: r.new.id), 1)
        assertCanonical(r.items)
    }

    func testEndAtRootNeedsNoMarker() {
        XCTAssertEqual(add(chain("X"), .end).items.shape, "X N")
        XCTAssertEqual(add(chain("A+ X R Y"), .end).items.shape, "A+ X R Y N")
        XCTAssertEqual(add([], .end).items.shape, "N")
    }

    func testEndAfterEmptySection() {
        let r = add(chain("A+"), .end)
        XCTAssertEqual(r.items.shape, "A+ R N")
        assertCanonical(r.items)
    }

    func testDropOnMemberCardStaysInGroup() {
        let r = add(chain("A+ X Y"), .card(2))
        XCTAssertEqual(r.items.shape, "A+ X N Y")
        XCTAssertEqual(owner(r.items, r.new), "A")
        assertCanonical(r.items)
    }

    func testDropOnRootCardStaysAtRoot() {
        XCTAssertEqual(add(chain("X"), .card(0)).items.shape, "N X")
        let r = add(chain("A+ X R Y"), .card(3))
        XCTAssertEqual(r.items.shape, "A+ X R N Y")
        XCTAssertNil(owner(r.items, r.new))
    }

    func testDropOnHeaderCardJoinsThatGroup() {
        let r = add(chain("A+ X B+ Y"), .card(2))
        XCTAssertEqual(r.items.shape, "A+ X B+ N Y")
        XCTAssertEqual(owner(r.items, r.new), "B")
        assertCanonical(r.items)
    }

    func testDropOnEmptyHeaderCardFillsIt() {
        let r = add(chain("A+ R Y"), .card(0))
        XCTAssertEqual(r.items.shape, "A+ N R Y")
        XCTAssertEqual(owner(r.items, r.new), "A")
        assertCanonical(r.items)
    }

    /// 左の一覧: 見出しの行の真下。空の組にも入る。下の行が組の中の段なら `.gap(next)` と同じ。
    /// （2列では組は畳めないので、下の行が別の見出しになるのは空の組のときだけ。）
    func testHeadRowGapJoinsThatGroup() {
        let member = add(chain("A+ X B+ Y"), .head(section: 0, next: 1))
        XCTAssertEqual(member.items.shape, "A+ N X B+ Y")
        XCTAssertEqual(owner(member.items, member.new), "A")
        XCTAssertEqual(member.plan, add(chain("A+ X B+ Y"), .gap(1)).plan)
        let empty = add(chain("A+ R Y"), .head(section: 0, next: 1))
        XCTAssertEqual(empty.items.shape, "A+ N R Y")
        XCTAssertEqual(owner(empty.items, empty.new), "A")
        let last = add(chain("X A+"), .head(section: 1, next: nil))
        XCTAssertEqual(last.items.shape, "X A+ N")
        XCTAssertEqual(owner(last.items, last.new), "A")
        assertCanonical(member.items)
        assertCanonical(empty.items)
        assertCanonical(last.items)
    }

    /// 足すのが Section なら、見出しの真下でも今までの .gap と同じ位置。
    func testHeadRowGapForSectionIsGap() {
        let items = chain("A+ X B+ Y")
        XCTAssertEqual(add(items, .head(section: 0, next: 2), role: .section).plan,
                       add(items, .gap(2), role: .section).plan)
        XCTAssertEqual(add(items, .head(section: 2, next: nil), role: .section).plan,
                       add(items, .end, role: .section).plan)
    }

    func testGapBeforeHeaderLeavesPreviousGroup() {
        let r = add(chain("A+ X B+ Y"), .gap(2))
        XCTAssertEqual(r.items.shape, "A+ X R N B+ Y")
        XCTAssertNil(owner(r.items, r.new))
        assertCanonical(r.items)
    }

    func testGapBeforeMemberStaysInGroup() {
        let r = add(chain("A+ X B+ Y"), .gap(3))
        XCTAssertEqual(r.items.shape, "A+ X B+ N Y")
        XCTAssertEqual(owner(r.items, r.new), "B")
    }

    func testAddingASectionNeverGetsAMarker() {
        let end = add(chain("A+ X"), .end, role: .section)
        XCTAssertEqual(end.items.shape, "A+ X N+")
        let card = add(chain("A+ X"), .card(0), role: .section)
        XCTAssertEqual(card.plan.index, 0)
        XCTAssertEqual(card.items.shape, "N+ A+ X")
    }

    func testTargetOnMarkerSkipsPastIt() {
        let r = add(chain("A+ X R Y"), .gap(2))
        XCTAssertEqual(r.items.shape, "A+ X R N Y")
        assertCanonical(r.items)
    }

    func testTargetIsClamped() {
        XCTAssertEqual(add(chain("X Y"), .gap(-3)).items.shape, "N X Y")
        XCTAssertEqual(add(chain("X Y"), .card(99)).items.shape, "X Y N")
        XCTAssertEqual(add(chain("A+ X"), .card(99)).items.shape, "A+ X R N")
    }

    /// 乱数の鎖 × 全ての落とし先。正規形が保たれ、既存の段の所属と gate は変わらない。
    func testFuzzAllTargets() {
        var rng = Seeded(state: 0x1234_5678_9ABC_DEF1)
        for round in 1...200 {
            var items: [Item] = []
            for k in 0..<Int.random(in: 0...8, using: &rng) {
                switch Int.random(in: 0..<5, using: &rng) {
                case 0: items.append(section("S\(k)", "S\(k)", on: Bool.random(using: &rng)))
                case 1: items.append(reset())
                default: items.append(effect("X\(k)"))
                }
            }
            items = items.normalized
            let before = items.analysis
            var targets: [ETChainEditing.AddTarget] = [.end]
            for i in 0...items.count { targets += [.card(i), .gap(i)] }
            for (i, e) in items.enumerated() where e.role == .section {
                targets += [.head(section: i, next: i + 1 < items.count ? i + 1 : nil)]
            }

            for target in targets {
                let r = add(items, target)
                let msg = "round=\(round) \(items.shape) <- \(target)"
                assertCanonical(r.items, msg)
                let after = r.items.analysis
                for e in items where e.role == .effect {
                    XCTAssertEqual(after.owner(of: e.id), before.owner(of: e.id),
                                   "既存の段の所属が変わった: \(msg)")
                    XCTAssertEqual(after.gate(of: e.id), before.gate(of: e.id),
                                   "既存の段の gate が変わった: \(msg)")
                }
                // 例外そのもの: 組のカード（見出し・配下の段）に落としたら、その組に入る。
                switch target {
                case .card(let i) where items.indices.contains(i) && items[i].role == .section:
                    XCTAssertEqual(owner(r.items, r.new), items[i].label, "見出しのカードなのに組に入らない: \(msg)")
                case .card(let i), .gap(let i):
                    if items.indices.contains(i), items[i].role == .effect {
                        XCTAssertEqual(after.owner(of: r.new.id), before.owner(of: items[i].id),
                                       "配下の段に落としたのに、その段と同じ組でない: \(msg)")
                    }
                case .head(let s, _):
                    XCTAssertEqual(owner(r.items, r.new), items[s].label, "見出しの真下なのに組に入らない: \(msg)")
                case .end:
                    break
                }
                // 組に入るのは、落とし先が組のカード（配下の段か見出し）のときだけ。
                guard owner(r.items, r.new) != nil else { continue }
                switch target {
                case .end:
                    XCTFail("末尾なのに組に入った: \(msg)")
                case .card(let i):
                    let role = items.indices.contains(i) ? items[i].role : nil
                    if role != .section && role != .effect { XCTFail("組のカードでないのに組に入った: \(msg)") }
                case .gap(let i):
                    if !(items.indices.contains(i) && items[i].role == .effect) {
                        XCTFail("配下の段の手前でないのに組に入った: \(msg)")
                    }
                case .head:
                    break
                }
            }
        }
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }
}

// MARK: - 15. 閉じた組を越える並べ替え

/// 閉じた組には何も出入りしない（ETChainEditing.reordered）。前は越えるたびに組が開き、
/// 動かした段がその中へ入っていた。
final class ReorderTests: XCTestCase {

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    /// "X P+ a b R Y" のように書く（AddPlacementTests と同じ記法）。
    private func chain(_ text: String) -> [Item] {
        text.split(separator: " ").map { token in
            let t = String(token)
            if t == "R" { return reset() }
            if t.hasSuffix("+") || t.hasSuffix("-") {
                let name = String(t.dropLast())
                return section(name, name, on: t.hasSuffix("+"))
            }
            return effect(t)
        }
    }

    private func shut(_ item: Item, _ closed: Set<String>) -> Bool {
        item.role == .section && closed.contains(item.label)
    }

    /// 画面に出る行の、鎖の中の位置。閉じた組の配下と終端は出ない（PipelineView.rows）。
    private func rows(_ items: [Item], _ closed: Set<String>) -> [Int] {
        var hiding = false
        return items.indices.filter { i in
            switch items[i].role {
            case .section:   hiding = shut(items[i], closed); return true
            case .rootReset: hiding = false; return false
            case .effect:    return !hiding
            }
        }
    }

    /// 画面の行 row を、行 to の前へ動かす（PipelineView.move と同じ数え方）。
    private func move(_ items: [Item], _ row: Int, to: Int, closed: Set<String>) -> [Item] {
        let visible = rows(items, closed)
        let grabbed = items[visible[row]]
        var moving = IndexSet(integer: visible[row])
        if shut(grabbed, closed) {
            for id in items.analysis.members(of: grabbed.id) {
                if let at = items.firstIndex(where: { $0.id == id }) { moving.insert(at) }
            }
        }
        let target = visible.indices.contains(to) ? visible[to] : items.count
        return ETChainEditing.reordered(roles: items.roles, closed: items.map { shut($0, closed) },
                                        moving: moving, to: target)
            .map { $0.map { items[$0] } ?? reset() }
    }

    private func check(_ before: String, _ row: Int, to: Int, closed: Set<String> = ["P"],
                       _ after: String, line: UInt = #line) {
        XCTAssertEqual(move(chain(before), row, to: to, closed: closed).shape, chain(after).shape, line: line)
    }

    /// 段が、閉じたプリセットを上下に越える。中には入らない。
    func testEffectPassesAClosedPreset() {
        check("X P+ a b", 0, to: 2, "P+ a b R X")
        check("P+ a b R X", 1, to: 0, "X P+ a b")
        check("X P+ a b R Y", 0, to: 2, "P+ a b R X Y")
        check("X P+ a Q+ q", 0, to: 2, "P+ a R X Q+ q")
        check("X P- a b", 0, to: 2, "P- a b R X")
    }

    /// 閉じたプリセットが、段を上下に越える。越えられた段を中へ取り込まない。
    func testClosedPresetPassesAnEffect() {
        check("P+ a b R Y Z", 0, to: 2, "Y P+ a b R Z")
        check("Y P+ a b R Z", 1, to: 0, "P+ a b R Y Z")
        check("P+ a b R Y", 0, to: 2, "Y P+ a b")
    }

    /// 閉じたプリセットが 2 つ並んでいても、間に置ける。
    func testBetweenTwoClosedPresets() {
        let both: Set<String> = ["P", "Q"]
        check("X P+ a Q+ q", 0, to: 2, closed: both, "P+ a R X Q+ q")
        check("P+ a R X Q+ q", 1, to: 3, closed: both, "P+ a Q+ q R X")
        check("P+ a Q+ q R X", 2, to: 1, closed: both, "P+ a R X Q+ q")
        check("P+ a Q+ q", 0, to: 2, closed: both, "Q+ q P+ a")
    }

    /// 開いている組には、これまでどおり入れる。
    func testOpenGroupStillAccepts() {
        check("X P+ a b", 0, to: 2, closed: [], "P+ X a b")
        check("X P+ a b", 0, to: 4, closed: [], "P+ a b X")
    }

    /// 閉じた組が、開いた組を丸ごと越える（PipelineView.neighbor が 1 つと数える）。
    func testClosedPresetPassesAnOpenGroup() {
        check("P+ a Q+ q r", 0, to: 4, "Q+ q r P+ a")
        check("Q+ q r P+ a", 3, to: 0, "P+ a Q+ q r")
        check("P+ a Q+ q r R Z", 0, to: 4, "Q+ q r P+ a R Z")
    }

    /// 出たらめに動かし続けても、画面の行は増えも減りもせず、閉じた組の中身も変わらない。
    func testRandomMovesNeverOpenOrFillAClosedGroup() {
        func bodies(_ items: [Item], _ closed: Set<String>) -> [UUID: [UUID]] {
            items.filter { shut($0, closed) }
                .reduce(into: [:]) { $0[$1.id] = items.analysis.members(of: $1.id) }
        }
        for seed in 1...300 {
            var rng = Seeded(state: UInt64(seed) &* 0x9E3779B97F4A7C15 | 1)
            var items: [Item] = []
            var closed: Set<String> = []
            for i in 0..<Int.random(in: 2...12, using: &rng) {
                switch Int.random(in: 0..<5, using: &rng) {
                case 0:
                    items.append(section("S\(i)", "S\(i)", on: Bool.random(using: &rng)))
                    if Bool.random(using: &rng) { closed.insert("S\(i)") }
                case 1:
                    items.append(reset())
                default:
                    items.append(effect("e\(i)"))
                }
            }
            items = items.normalized
            for step in 0..<12 {
                let visible = rows(items, closed)
                guard visible.count > 1 else { break }
                let after = move(items, Int.random(in: visible.indices, using: &rng),
                                 to: Int.random(in: 0...visible.count, using: &rng), closed: closed)
                let what = "seed=\(seed) step=\(step) \(items.shape) → \(after.shape)"
                XCTAssertEqual(Set(rows(after, closed).map { after[$0].id }), Set(visible.map { items[$0].id }),
                               "画面の行が変わった \(what)")
                XCTAssertEqual(bodies(after, closed), bodies(items, closed), "閉じた組の中身が変わった \(what)")
                assertCanonical(after, what)
                items = after
            }
        }
    }
}
