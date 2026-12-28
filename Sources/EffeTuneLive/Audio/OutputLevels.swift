//  OutputLevels.swift
//  出口のチャンネルごとの音量。出力先の画面の図（SurroundMapView）だけが読む。
//
//  音のスレッドは、図が出ている間だけ 1 ブロックごとに実効値を 1 段書く。鎖を通してから耳に
//  届くまで 0.3 秒ほどあるので、時刻を添えて輪に残し、図は「いま耳に届いている所」を読む。
//  鍵が取れなければその段は捨てる（音のスレッドは待たない）。

import Accelerate
import Foundation
import os

final class ETOutputLevels: @unchecked Sendable {

    static let shared = ETOutputLevels()

    private static let slots = 512
    private static let width = 16
    /// 図の 1 コマで見る長さ（秒）。
    private static let window = 0.04

    private struct Ring {
        var active = false
        var next = 0
        var channels = 0
    }

    private let ring = OSAllocatedUnfairLock(initialState: Ring())
    private let levels: UnsafeMutablePointer<Float>
    private let times: UnsafeMutablePointer<Double>

    private init() {
        levels = .allocate(capacity: Self.slots * Self.width)
        levels.initialize(repeating: 0, count: Self.slots * Self.width)
        times = .allocate(capacity: Self.slots)
        times.initialize(repeating: 0, count: Self.slots)
    }

    /// 図が出ている間だけ true にする。
    func setActive(_ on: Bool) {
        ring.withLockUnchecked { r in
            guard r.active != on else { return }
            r.active = on
            times.update(repeating: 0, count: Self.slots)
        }
    }

    /// 音のスレッドから 1 ブロックごとに。planar は channel * frames の並び、nil は無音。
    func write(_ planar: UnsafePointer<Float>?, channels: Int, frames: Int, at time: Double) {
        _ = ring.withLockIfAvailableUnchecked { r in
            guard r.active, frames > 0 else { return }
            let count = min(channels, Self.width)
            let row = levels + r.next * Self.width
            for ch in 0..<count {
                if let planar {
                    vDSP_rmsqv(planar + ch * frames, 1, row + ch, vDSP_Length(frames))
                } else {
                    row[ch] = 0
                }
            }
            times[r.next] = time
            r.next = (r.next + 1) % Self.slots
            r.channels = count
        }
    }

    /// その時刻に出ていた音量（実効値）。無い所は 0。
    func read(at time: Double, into out: inout [Float]) {
        for i in out.indices { out[i] = 0 }
        ring.withLockUnchecked { r in
            for slot in 0..<Self.slots where times[slot] > time - Self.window && times[slot] <= time {
                let row = levels + slot * Self.width
                for ch in 0..<min(out.count, r.channels) { out[ch] = max(out[ch], row[ch]) }
            }
        }
    }
}
