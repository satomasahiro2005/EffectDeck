//  SpatialOutput.swift
//  多チャンネルを畳まずに iOS へ渡し、AirPods の空間オーディオに描かせる出口。
//
//  AVAudioEngine の出口は、AirPods では 2 本しか無い（空間オーディオが入でも
//  outputNumberOfChannels は 2）。AVSampleBufferAudioRenderer は並びの印が付いた
//  PCM をそのまま受け、頭の外へ置くのも頭の向きに合わせるのもシステムがやる。
//
//  時計は「いま耳に届いている時刻」なので、出力の遅れ（AirPods で 160ms ほど）より
//  先に積まないと間に合わない。それより先へは積まない。入力が実時間で届くので、
//  積んだぶんがそのまま遅れになる。
//
//  数字はどれも 2026-12-28 に実機（iPhone 16・AirPods Pro・iOS 27）で決めた。

import AVFoundation
import os

extension ETSurroundLayout {
    /// iOS へ渡す並びの印。
    var tag: AudioChannelLayoutTag {
        self == .quad ? kAudioChannelLayoutTag_Quadraphonic : kAudioChannelLayoutTag_Atmos_7_1_4
    }
}

final class ETSpatialOutput: @unchecked Sendable {

    /// 1 回ぶん作る。返すのは、入力が無音で鎖も休んでいて、何も鳴らしていないか。
    typealias Render = @Sendable (UInt32, UnsafeMutablePointer<AudioBufferList>) -> Bool

    struct Stats {
        /// iOS へ渡し終えた所と再生時計の差。記録に出す。
        var leadMs: Double = 0
        var restarts = 0
        var lastRestart = "none"
        /// 時計が積んだ所より先へ飛び、作り直さずに飛び越えた回数。
        var skips = 0
        /// iOS が捨てるよう言ってきた・捨てた回数。
        var flushes = 0
        var realtime = false
        /// 無音が続いて、立体化を止めているか。
        var resting = false
        var failed = false
        var error = ""
    }

    static let chunk = 240                  // 鎖を回す単位。48kHz で 5ms
    /// iOS へ 1 回に渡す長さ（chunk の数）。iOS は受け取ったものを 8 個ほどしか再生待ちに
    /// 並べないので、5ms だと 40ms 分しか溜まらず、補充が少し遅れるだけで途切れる。20ms。
    private static let blockChunks = 4
    /// outputLatency（AirPods で 163ms）に足す量。iOS は始動のたびに、内部の遅れを実際の
    /// 63ms（ヘッドトラッキング）と見るか、控えの 163ms と見るかが変わり、アプリからは
    /// 読めない。60ms だと悪いほうで再生待ちが 40ms まで減って途切れた。
    private static let margin = 0.14
    /// 受信の輪に溜めておく量（フレーム、48kHz で 64ms）。時計で引くので受信の刻みと揃わず、
    /// 平均の溜まりが 1300〜1600 だと 7〜17 秒ごとに枯れた。
    static let inputTarget: UInt32 = 3072
    /// EffectDeck が足す遅れ（ms）。出力そのものの遅れは入れない（Total delay の数え方）。
    static let addedMs = margin * 1000 + Double(blockChunks) * 5

    let layout: ETSurroundLayout
    private let channels: Int
    private let sampleRate: Double
    private let render: Render
    private let log = Logger(subsystem: "ai.nemut.effetune", category: "spatial")
    private let stats = OSAllocatedUnfairLock(initialState: Stats())
    /// 出力の遅れ。**積むスレッドで AVAudioSession に聞かない。**プロセス間の問い合わせなので、
    /// 返事を待つ間、積む処理が止まる。別の queue で 1 秒おきに読み直して置いておく。
    private let latency = OSAllocatedUnfairLock(initialState: 0.0)
    private let latencyQueue = DispatchQueue(label: "ai.nemut.effetune.spatial.latency", qos: .utility)
    private var latencyTimer: DispatchSourceTimer?

    private var loop: ETRealtimeLoop?

    // ここから下は、回っている間は loop のスレッドだけが触る。start() と stop() が触るのは、
    // 回し始める前と、回り終わったあとだけ。
    private var renderer = AVSampleBufferAudioRenderer()
    private var clock = AVSampleBufferRenderSynchronizer()
    private var receiver: AVSampleBufferAudioRenderer.Receiver?
    private let format: CMAudioFormatDescription
    private let samples: UnsafeMutablePointer<Float>
    private let list: UnsafeMutableAudioBufferListPointer
    /// iOS へ渡し終えたフレーム数と、いま作っているひとまとまりの進み。
    private var queued: Int64 = 0
    private var filled = 0
    private var beat = 0
    private var started = false
    private var clockSeen = -1.0
    /// ならした再生時計。生の値は iOS が合わせ直すたびに飛ぶので、そのまま追うと
    /// 引く量が乱れて受信の輪が枯れたり溢れたりする。
    private var smooth = 0.0
    private var offSince = 0.0
    /// 作り直した直後は、ここまで鳴らし始めない。止めてすぐ始めると、iOS が AirPods の
    /// 遅れをまだ読めておらず、控えの長い値で組む（すぐ始めた 7 回のうち 4 回）。
    private var holdUntil = 0.0
    private static let settle = 1.2

    /// 無音がこれだけ続いたら立体化を止める（秒）。曲の間の無音では止めない長さ。
    ///
    /// 止めないと、曲を止めて放っておいても iOS が 12ch の立体化と頭の追従を続け、iPhone と
    /// AirPods の電池を使う。**出口ごと無くしてはいけない。**何も鳴らしていないアプリは背景で
    /// 止められ、拡張から音が届かなくなる（docs/battery-log.md「直さなかったもの」）。そこで、
    /// 休んでいる間は立体化しない無音（SilentOutput）だけを鳴らし、音が届いたら受信の側に起こしてもらう。
    private static let restAfter = 10.0
    private let sound = DispatchSemaphore(value: 0)
    private var keeper: SilentOutput?
    /// 起きた直後、立体化した音が鳴り始めるまで残しておく無音。
    private var leaving: SilentOutput?
    private var quiet = false
    private var quietSince = 0.0

    private static let lastStop = OSAllocatedUnfairLock(initialState: -10.0)
    private var report: Report

    /// 5 秒ぶんの控え。途切れた時刻と突き合わせるために、記録へ 1 行出す。
    private struct Report {
        var at = 0.0
        var leadMin = 1.0e9
        var gapMax = 0.0, workMax = 0.0
        /// チャンネルごとの二乗和と、足したフレーム数（どこが鳴っているかを見る）。
        var power: [Double]
        var frames = 0
        init(channels: Int) { power = [Double](repeating: 0, count: channels) }
    }
    private var clockSince = 0.0
    private var lastPump = 0.0

    init?(sampleRate: Double, layout: ETSurroundLayout, render: @escaping Render) {
        self.layout = layout
        channels = layout.channels
        report = Report(channels: layout.channels)
        self.sampleRate = sampleRate
        self.render = render

        let bytesPerFrame = UInt32(channels * MemoryLayout<Float>.size)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var order = AudioChannelLayout()
        order.mChannelLayoutTag = layout.tag
        var made: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &order,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &made) == noErr, let made else { return nil }
        format = made

        let count = Self.chunk * Self.blockChunks * channels
        samples = .allocate(capacity: count)
        samples.initialize(repeating: 0, count: count)
        list = AudioBufferList.allocate(maximumBuffers: 1)
        list[0] = AudioBuffer(mNumberChannels: UInt32(channels),
                              mDataByteSize: UInt32(Self.chunk * channels * MemoryLayout<Float>.size),
                              mData: UnsafeMutableRawPointer(samples))
    }

    deinit {
        samples.deallocate()
        free(list.unsafeMutablePointer)
    }

    var snapshot: Stats {
        let promoted = loop?.promoted ?? false
        return stats.withLock {
            var s = $0
            s.realtime = promoted
            return s
        }
    }

    var isRunning: Bool { !stats.withLock { $0.failed } }

    /// 作ってから耳に届くまでの秒数。作る所はいつも時計のこれだけ先に置いている（pump の goal）。
    /// **leadMs は使わない。**20ms ずつ渡すぶんだけ行き来するので、伝えるたびに値が揺れる。
    var leadSeconds: Double { latency.withLock { $0 } + Self.addedMs / 1000 }

    func start() {
        let first = AVAudioSession.sharedInstance().outputLatency
        latency.withLock { $0 = first }
        let poll = DispatchSource.makeTimerSource(queue: latencyQueue)
        poll.schedule(deadline: .now() + 1, repeating: 1)
        poll.setEventHandler { [latency] in
            let now = AVAudioSession.sharedInstance().outputLatency
            latency.withLock { $0 = now }
        }
        poll.resume()
        latencyTimer = poll
        fresh()
        let loop = ETRealtimeLoop(period: Double(Self.chunk) / sampleRate, computation: 0.003) {
            [weak self] in self?.pump() ?? false
        }
        self.loop = loop
        loop.start(name: "ai.nemut.effetune.spatial")
    }

    /// 戻ったあとは render を呼ばない（鎖を畳む前に呼ぶ）。
    func stop() {
        latencyTimer?.cancel()
        latencyTimer = nil
        ETLinkReceiver.shared.wake(onSound: nil)
        sound.signal()      // 休んでいれば、待っている所から起こす
        loop?.stop()
        loop = nil
        halt()
        keeper?.stop()
        leaving?.stop()
        keeper = nil
        leaving = nil
    }

    // MARK: - 積むスレッド

    private func halt() {
        guard let receiver else { return }
        clock.setRate(0, time: .zero)
        receiver.flush()
        self.receiver = nil
        clock.removeRenderer(renderer, at: .zero, completionHandler: nil)
        let now = ProcessInfo.processInfo.systemUptime
        Self.lastStop.withLock { $0 = now }
    }

    private func fresh() {
        renderer = AVSampleBufferAudioRenderer()
        renderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        clock = AVSampleBufferRenderSynchronizer()
        // 既定の true だと、システムが十分と見るまで（こちらの先積みより多く）待つ。
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        receiver = clock.sampleBufferReceiver(adding: renderer)
        queued = 0
        filled = 0
        started = false
        clockSeen = -1
        smooth = 0
        offSince = 0
        report = Report(channels: channels)
        clockSince = ProcessInfo.processInfo.systemUptime
        report.at = clockSince
        holdUntil = Self.lastStop.withLock { $0 } + Self.settle
    }

    private func restart(_ why: String) {
        halt()
        fresh()
        stats.withLock { $0.restarts += 1; $0.lastRestart = why }
        log.notice("feed restarted: \(why, privacy: .public)")
    }

    // MARK: - 無音の間

    private func beginRest() {
        guard let silence = SilentOutput(sampleRate: sampleRate) else {
            quietSince = 0
            return
        }
        ETLinkReceiver.shared.wake(onSound: { [sound] in sound.signal() })
        // 無音を鳴らし始めてから止める。間が空くと、背景で止められうる。
        silence.start()
        halt()
        keeper = silence
        stats.withLock { $0.resting = true }
        log.notice("feed resting")
    }

    /// 休んでいる間の 1 回。0.1 秒ごとに、溜まった無音を捨てて無音を継ぎ足す。
    /// 音が届くと、待っている途中で起こされる。
    private func rest(_ silence: SilentOutput, now: Double) -> Bool {
        if !ETLinkReceiver.shared.discardSilence() || ETPreviewTone_Active(sampleRate) != 0 {
            fresh()
            keeper = nil
            leaving = silence
            quiet = false
            quietSince = 0
            lastPump = 0
            stats.withLock { $0.resting = false }
            log.notice("feed waking")
            return true
        }
        // 休んでいる間に足した効果も、ここで反映しておく。
        ETPipeline_ApplyPending()
        guard silence.feed() else {
            fail(nil)
            return false
        }
        _ = sound.wait(timeout: .now() + 0.1)
        return true
    }

    /// 作り終えた所。渡し終えた所より、作りかけのぶんだけ先にある。
    private var frontier: Double {
        Double(queued + Int64(filled * Self.chunk)) / sampleRate
    }

    /// 5ms に 1 回。false を返したら回すのをやめる。
    private func pump() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let keeper { return rest(keeper, now: now) }
        let elapsed = lastPump > 0 ? now - lastPump : 0
        lastPump = now
        report.gapMax = max(report.gapMax, elapsed)
        beat += 1
        if beat % 100 == 0, renderer.status == .failed {
            fail(renderer.error)
            return false
        }

        if started {
            let raw = CMTimeGetSeconds(clock.currentTime())
            if raw != clockSeen { clockSeen = raw; clockSince = now }
            if clock.rate == 0 { restart("paused by iOS") }
            else if Double(queued) / sampleRate < raw { skip(to: raw) }
            else if now - clockSince > 1 { restart("clock stopped") }
            else { follow(raw, now: now, elapsed: elapsed) }
        }
        if !started, now < holdUntil { return true }

        let target = latency.withLock { $0 } + Self.margin
        if started { report.leadMin = min(report.leadMin, Double(queued) / sampleRate - clockSeen) }

        // ふだんは 1 回に 1 つ（5ms）だけ作る。計算が 1 か所に固まらない。
        // 遅れを取り返すときも 1 回に 8 つまでにして、このスレッドを占有し続けない。
        var budget = 8
        while budget > 0 {
            // まとめて渡すので、渡し終えた所が target を割らないよう、ひとまとまり先まで作る。
            let goal = target + Double(Self.blockChunks * Self.chunk) / sampleRate
            let gap = goal - (frontier - smooth)
            guard gap > 0 else { break }
            // 立ち上げと大きな穴は無音で埋める。入力は実時間でしか届かないので、まとめて引くと
            // 受信の輪が枯れ、溜める量を増やされる。少し遅れただけなら、その間に届いたぶんが
            // 輪に溜まっているので普通に引く。
            let silent = !started || gap > 0.15
            if !silent { budget -= 1 }
            guard fill(silent: silent) else { break }
        }
        if stats.withLock({ $0.failed }) { return false }
        if !started, queued > 0 {
            clock.setRate(1, time: .zero)
            started = true
            clockSince = now
            leaving?.stop()
            leaving = nil
        }

        let work = ProcessInfo.processInfo.systemUptime - now
        report.workMax = max(report.workMax, work)
        let lead = (Double(queued) / sampleRate - smooth) * 1000
        stats.withLock { $0.leadMs = lead }
        writeReport(now)

        if !quiet {
            quietSince = 0
        } else if quietSince == 0 {
            quietSince = now
        } else if started, now - quietSince > Self.restAfter {
            beginRest()
        }
        return true
    }

    /// 時計が積んだ所を追い越した（iOS が経路を組み直したとき）。**作り直さない。**
    /// 作り直すと遅れの見込みが変わり、余りが減ることがある。先へ飛んで積み直す。
    private func skip(to raw: Double) {
        queued = Int64(((raw + 0.02) * sampleRate).rounded(.up))
        filled = 0
        smooth = raw
        offSince = 0
        stats.withLock { $0.skips += 1 }
        log.notice("feed skipped ahead to \(raw, privacy: .public)")
    }

    /// 生の時計へ、約 1.5 秒かけて寄せる。大きなずれが続いたとき（モードの切り替え）だけ飛び移る。
    private func follow(_ raw: Double, now: Double, elapsed: Double) {
        let predicted = smooth + elapsed
        let off = raw - predicted
        if abs(off) > 0.04 {
            if offSince == 0 { offSince = now }
        } else {
            offSince = 0
        }
        if offSince > 0, now - offSince > 0.5 {
            smooth = raw
            offSince = 0
        } else {
            smooth = predicted + off * min(1, elapsed / 1.5)
        }
    }

    private func writeReport(_ now: Double) {
        guard started, now - report.at >= 5 else { return }
        let r = report
        let n = Double(max(1, r.frames))
        let levels = r.power.map { String(format: "%.0f", 10 * log10($0 / n + 1e-12)) }.joined(separator: " ")
        let line = String(format: "feed ch=%d lead=%.0f gap=%.1f work=%.1f ring=%u dry=%u lv=[%@]",
                          channels, r.leadMin * 1000, r.gapMax * 1000, r.workMax * 1000,
                          ETLinkReceiver.shared.bufferedFrames, ETLinkReceiver.starveCount, levels)
        log.notice("\(line, privacy: .public)")
        report = Report(channels: channels)
        report.at = now
    }

    private func fail(_ error: Error?) {
        let text = error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "?"
        // 作り直しは AudioIO（followPeer が isRunning を見て start() し直す）。
        stats.withLock { $0.failed = true; $0.error = text }
        log.error("feed failed: \(text, privacy: .public)")
    }

    /// 5ms ぶん作る。ひとまとまり揃ったら iOS へ渡す。
    private func fill(silent: Bool) -> Bool {
        let at = samples + filled * Self.chunk * channels
        if silent {
            at.update(repeating: 0, count: Self.chunk * channels)
        } else {
            list[0].mData = UnsafeMutableRawPointer(at)
            list[0].mDataByteSize = UInt32(Self.chunk * channels * MemoryLayout<Float>.size)
            quiet = render(UInt32(Self.chunk), list.unsafeMutablePointer)
            for ch in 0..<channels {
                var sum: Float = 0
                for i in 0..<Self.chunk { let v = at[i * channels + ch]; sum += v * v }
                report.power[ch] += Double(sum)
            }
            report.frames += Self.chunk
        }
        filled += 1
        guard filled >= Self.blockChunks else { return true }
        let frames = filled * Self.chunk
        filled = 0
        return hand(frames)
    }

    private func hand(_ frames: Int) -> Bool {
        let bytes = frames * channels * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block,
            CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes) == noErr
        else { return false }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: frames,
            presentationTimeStamp: CMTime(value: queued, timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample
        else { return false }
        guard let receiver else { return false }
        switch receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sample)) {
        case .enqueued:
            break
        case .enqueuedWithSuggestedFlush, .cancelledDueToFlush:
            // 経路が変わったときなど。積み直さずに続ける（時計が先へ飛べば skip が追いつく）。
            stats.withLock { $0.flushes += 1 }
        case .cancelledDueToError(let error):
            fail(error)
            return false
        @unknown default:
            break
        }
        queued += Int64(frames)
        return true
    }
}

/// 立体化しない 2ch の無音。休んでいる間、アプリを「鳴らしている」状態に保つためだけに居る。
/// 0.5 秒ずつまとめて渡すので、ほとんど起きない。使うのは積むスレッドだけ。
private final class SilentOutput {
    private static let frames = 24_000
    private let sampleRate: Double
    private let renderer = AVSampleBufferAudioRenderer()
    private let clock = AVSampleBufferRenderSynchronizer()
    private let receiver: AVSampleBufferAudioRenderer.Receiver
    private let format: CMAudioFormatDescription
    private let zeros: CMBlockBuffer
    private var queued: Int64 = 0

    init?(sampleRate: Double) {
        self.sampleRate = sampleRate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var made: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &made) == noErr, let made else { return nil }
        format = made
        let bytes = Self.frames * 8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block,
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: block,
                                       offsetIntoDestination: 0, dataLength: bytes) == noErr
        else { return nil }
        zeros = block
        renderer.allowedAudioSpatializationFormats = []
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        receiver = clock.sampleBufferReceiver(adding: renderer)
    }

    func start() {
        _ = feed()
        clock.setRate(1, time: .zero)
    }

    /// 1.5 秒先まで継ぎ足す。鳴らせなくなっていたら false。
    func feed() -> Bool {
        guard renderer.status != .failed else { return false }
        let now = CMTimeGetSeconds(clock.currentTime())
        if Double(queued) / sampleRate < now { queued = Int64(now * sampleRate) }
        while Double(queued) / sampleRate - now < 1.5 {
            var sample: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: zeros, formatDescription: format,
                sampleCount: Self.frames,
                presentationTimeStamp: CMTime(value: queued, timescale: CMTimeScale(sampleRate)),
                packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample
            else { return false }
            if case .cancelledDueToError = receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sample)) {
                return false
            }
            queued += Int64(Self.frames)
        }
        return true
    }

    func stop() {
        clock.setRate(0, time: .zero)
        receiver.flush()
        clock.removeRenderer(renderer, at: .zero, completionHandler: nil)
    }
}
