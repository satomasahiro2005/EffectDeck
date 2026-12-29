//  OutputLevels.swift
//  出口のチャンネルごとの音量。AirPods Spatial Audio の画面（SurroundView）だけが読む。
//
//  音のスレッドは、画面が出ている間だけ 1 ブロックごとに最大の振幅を 1 段書く。鎖を通してから耳に
//  届くまで 0.3 秒ほどあるので、時刻を添えて輪に残し、画面は「いま耳に届いている所」を読む。
//  鍵が取れなければその段は捨てる（音のスレッドは待たない）。

import Accelerate
import Foundation
import os

final class ETOutputLevels: @unchecked Sendable {

    static let shared = ETOutputLevels()

    private static let slots = 512
    private static let width = 16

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

    /// 画面が出ている間だけ true にする。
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
                    vDSP_maxmgv(planar + ch * frames, 1, row + ch, vDSP_Length(frames))
                } else {
                    row[ch] = 0
                }
            }
            times[r.next] = time
            r.next = (r.next + 1) % Self.slots
            r.channels = count
        }
    }

    /// start より後、end までに出た最大の振幅。無い所は 0。
    func read(after start: Double, upTo end: Double, into out: inout [Float]) {
        for i in out.indices { out[i] = 0 }
        ring.withLockUnchecked { r in
            for slot in 0..<Self.slots where times[slot] > start && times[slot] <= end {
                let row = levels + slot * Self.width
                for ch in 0..<min(out.count, r.channels) { out[ch] = max(out[ch], row[ch]) }
            }
        }
    }
}
