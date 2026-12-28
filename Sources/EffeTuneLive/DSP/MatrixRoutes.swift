//  MatrixRoutes.swift
//  Matrix の経路（`mx`）の読み書き。**Foundation だけ。**
//
//  上流は経路を文字列で持つ（plugins/basics/matrix.js）:
//      parseRouting    :129-160  2 字で 1 本（入力・出力の順に 16 進 1 字ずつ）。反転は前に p
//      generateRouting :161-176  入力が外、出力が内の順
//  params.json に席が無い（カーネルへは matrix-routes-v1 の並びで渡す）ので、designer の材料
//  （DesignParams.swift）と同じく Node.design に文字列で持つ。
//
//  前は画面の置き場にしか無かった。アプリを開き直すと対角へ戻り、プリセットや共有リンクの
//  経路は読まれず、同梱の「4 Channel」の 2 つは後ろの 2 本へ何も送っていなかった。

import Foundation

enum ETMatrixRoutes {

    static let type = "MatrixPlugin"
    static let key = "mx"

    /// 鍵は 入力<<4 | 出力、値は位相反転。
    typealias Routes = [UInt8: Bool]

    /// 既定は対角 2 本。matrix.js:105-111 の "0011"、カーネルのメンバ初期化も同じ。
    static let initial: Routes = [0x00: false, 0x11: false]

    /// その段の経路。材料に無ければ既定。
    static func routes(_ design: [String: String]) -> Routes {
        design[key].map(parse) ?? initial
    }

    /// 上流の parseRouting と同じ読み方。16 進の小文字だけを受け、読めない 2 字は飛ばす。
    static func parse(_ text: String) -> Routes {
        let chars = Array(text.utf8)
        var out: Routes = [:]
        var i = 0
        while i < chars.count {
            let inverted = chars[i] == UInt8(ascii: "p")
            if inverted { i += 1 }
            guard i + 1 < chars.count else { break }
            if let input = digit(chars[i]), let output = digit(chars[i + 1]) {
                out[input << 4 | output] = inverted
            }
            i += 2
        }
        return out
    }

    static func text(_ routes: Routes) -> String {
        routes.keys.sorted().map { key in
            (routes[key] == true ? "p" : "") + String(key >> 4, radix: 16) + String(key & 0x0f, radix: 16)
        }.joined()
    }

    /// matrix/kernel.cpp の stageParameterBytes が読む並び。
    ///     0 u8 版(1) / 1 u8 0 / 2 u16 本数 / 4+ u8×3 入力・出力・位相
    static func packed(_ routes: Routes) -> [UInt8] {
        let keys = routes.keys.sorted()
        var bytes: [UInt8] = [1, 0, UInt8(keys.count & 0xff), UInt8(keys.count >> 8)]
        bytes.reserveCapacity(4 + keys.count * 3)
        for key in keys {
            bytes.append(key >> 4)
            bytes.append(key & 0x0f)
            bytes.append(routes[key] == true ? 1 : 0)
        }
        return bytes
    }

    private static func digit(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        default: return nil
        }
    }
}
