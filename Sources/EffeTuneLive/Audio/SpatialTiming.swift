//  SpatialTiming.swift
//  空間オーディオの出口（ETSpatialOutput）の時間の決まり。**Foundation だけ**（OutputPlanTests）。
//
//  数字はどれも 2026-12-28 に実機（iPhone 16・AirPods Pro・iOS 27）で決めた。

import Foundation

enum ETSpatialTiming {
    /// 鎖を回す単位（フレーム）。48kHz で 5ms。
    static let chunk = 240
    /// iOS へ 1 回に渡す長さ（chunk の数）。iOS は受け取ったものを 8 個ほどしか再生待ちに
    /// 並べないので、5ms だと 40ms 分しか溜まらず、補充が少し遅れるだけで途切れる。20ms。
    static let blockChunks = 4
    /// outputLatency（AirPods で 163ms）に足す量（秒）。iOS は始動のたびに、内部の遅れを実際の
    /// 63ms（ヘッドトラッキング）と見るか、控えの 163ms と見るかが変わり、アプリからは
    /// 読めない。60ms だと悪いほうで再生待ちが 40ms まで減って途切れた。
    static let margin = 0.14
    /// EffectDeck が足す遅れ（秒）。
    static let added = margin + Double(blockChunks * chunk) / ETAudioSessionRules.linkSampleRate
    /// 受信の輪に溜めておく量（フレーム、48kHz で 64ms）。時計で引くので受信の刻みと揃わず、
    /// 平均の溜まりが 1300〜1600 だと 7〜17 秒ごとに枯れた。
    static let inputTarget: UInt32 = 3072
    /// 無音がこれだけ続いたら立体化を止める（秒）。曲の間の無音では止めない長さ。
    static let restAfter = 10.0

    private static let settle = 1.2

    /// 作り直したあと、いつまで鳴らし始めないか。
    ///
    /// 止めてすぐ始めると、iOS が AirPods の遅れをまだ読めておらず、控えの長い値で組む（すぐ始めた 7 回の
    /// うち 4 回）。
    ///
    /// **休みから起きるときは待たない。**待っている間も音は届き続け、受信の輪が古いものから捨てるので、
    /// 鳴り始めが最大 1 秒ほど欠ける。長い値で組まれても margin の中に収まる。
    static func holdUntil(lastStop: Double, waking: Bool) -> Double {
        waking ? 0 : lastStop + settle
    }
}
