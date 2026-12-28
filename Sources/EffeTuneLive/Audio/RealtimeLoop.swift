//  RealtimeLoop.swift
//  決まった間隔で仕事を回すスレッド。音の IO スレッドと同じ種類の優先度（time constraint）で動く。
//
//  DispatchQueue の userInteractive では足りない。アプリが背景に回ると後回しにされ、
//  最長 1.15 秒止まった（2026-12-28 実機、Spotify を操作している間）。AVAudioEngine の
//  コールバックは iOS が用意したスレッドで動くので、この心配が無い。自前で時計に合わせて
//  音を作る所（SpatialOutput.swift）だけがこれを使う。

import Darwin
import Foundation
import os

final class ETRealtimeLoop: @unchecked Sendable {

    private let period: Double
    private let computation: Double
    private let body: () -> Bool
    private let running = OSAllocatedUnfairLock(initialState: false)
    private let promotedState = OSAllocatedUnfairLock(initialState: false)
    private let finished = DispatchSemaphore(value: 0)

    /// - Parameters:
    ///   - period: 回す間隔（秒）。
    ///   - computation: そのうち計算に要る時間の見込み（秒）。
    ///   - body: 1 回ぶん。false を返したらそこで終わる。
    init(period: Double, computation: Double, body: @escaping () -> Bool) {
        self.period = period
        self.computation = computation
        self.body = body
    }

    /// 優先度の約束が通ったか。
    var promoted: Bool { promotedState.withLock { $0 } }

    func start(name: String) {
        running.withLock { $0 = true }
        let thread = Thread { [self] in run() }
        thread.name = name
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// 回り終わるまで待つ。戻ったあとは body を呼ばない。**回しているスレッドから呼ばない。**
    func stop() {
        let was = running.withLock { state in
            let before = state
            state = false
            return before
        }
        if was { finished.wait() }
    }

    private func run() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let ticksPerSecond = 1e9 * Double(info.denom) / Double(info.numer)
        let ok = promote(ticksPerSecond)
        promotedState.withLock { $0 = ok }

        let step = UInt64(period * ticksPerSecond)
        var next = mach_absolute_time()
        while running.withLock({ $0 }) {
            guard autoreleasepool(invoking: { body() }) else { break }
            next += step
            let now = mach_absolute_time()
            // 間に合わなかったぶんを続けて回して取り返さない（どれだけ作るかは body が時計で
            // 決める）。休まずに回り続けると優先度を取り上げられるので、必ず一度は待つ。
            if now >= next { next = now + step / 5 }
            mach_wait_until(next)
        }
        finished.signal()
    }

    private func promote(_ ticksPerSecond: Double) -> Bool {
        var policy = thread_time_constraint_policy_data_t(
            period: UInt32(period * ticksPerSecond),
            computation: UInt32(computation * ticksPerSecond),
            constraint: UInt32(period * ticksPerSecond),
            preemptible: 1)
        let count = mach_msg_type_number_t(
            MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()),
                                  thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
        return result == KERN_SUCCESS
    }
}
