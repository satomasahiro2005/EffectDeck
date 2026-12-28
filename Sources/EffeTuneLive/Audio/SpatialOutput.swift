//  SpatialOutput.swift
//  5.1 を畳まずに iOS へ渡し、AirPods の空間オーディオに描かせる出口。**試験用。**
//
//  AVAudioEngine の出口は、AirPods では 2 本しか無い（空間オーディオが入でも
//  outputNumberOfChannels は 2）。AVSampleBufferAudioRenderer は本数の印が付いた
//  PCM をそのまま受け、畳み方をシステムに任せる。
//
//  時計は「いま耳に届いている時刻」なので、出力の遅れ（AirPods で 160ms ほど）より
//  先に積まないと間に合わない。それより先へは積まない。入力が実時間で届くので、
//  積んだぶんがそのまま遅れになる。

import AVFoundation
import os

/// 試験の切り替え。Preferences に混ぜない（製品の設定ではない）。
enum ETSpatialTest {
    enum Margin: Int, CaseIterable, Identifiable {
        // 負の値は、outputLatency（AirPods で 163ms）より手前まで詰める試し。ヘッドトラッキングの
        // 間、iOS の中の遅れは 63ms だった（2026-12-28 実機、audiomxd の dynamicLatency）。
        case minus80 = -80, minus40 = -40, ms10 = 10, ms60 = 60
        var id: Int { rawValue }
        var label: String { "\(rawValue) ms" }
    }

    private static var d: UserDefaults { .standard }

    static var enabled: Bool {
        get { d.object(forKey: "test.spatial.on") as? Bool ?? true }
        set { d.set(newValue, forKey: "test.spatial.on") }
    }
    static var margin: Margin {
        get { Margin(rawValue: d.integer(forKey: "test.spatial.margin")) ?? .ms60 }
        set { d.set(newValue.rawValue, forKey: "test.spatial.margin") }
    }

    /// この出口を使う経路か。本体のスピーカーでは鳴らないので、耳に着けるものだけ。
    static func wants(_ route: AVAudioSessionRouteDescription) -> Bool {
        guard enabled, let out = route.outputs.first,
              !ETAudioSessionRules.isOwnDevice(portName: out.portName) else { return false }
        return [.bluetoothA2DP, .bluetoothLE, .headphones].contains(out.portType)
    }

    static func name(_ mode: AVAudioSession.RenderingMode) -> String {
        switch mode {
        case .notApplicable: return "Not applicable"
        case .monoStereo:    return "Stereo"
        case .surround:      return "Surround"
        case .spatialAudio:  return "Spatial Audio"
        case .dolbyAudio:    return "Dolby Audio"
        case .dolbyAtmos:    return "Dolby Atmos"
        @unknown default:    return "Unknown (\(mode.rawValue))"
        }
    }
}

final class ETSpatialOutput: @unchecked Sendable {

    typealias Render = @Sendable (UInt32, UnsafeMutablePointer<AudioBufferList>) -> Void

    struct Stats {
        var leadMs: Double = 0
        var targetMs: Double = 0
        var restarts = 0
        var flushes = 0
        var lastRestart = "none"
        /// 積む処理が止まっていた最長の時間（読むたびに 0 へ戻す）と、無音で埋めた回数。
        var longestStallMs: Double = 0
        var silentChunks = 0
        var failed = false
        var error = ""
    }

    /// L R C LFE Ls Rs。EffeTune の 5.1 Upmix と同じ並び。
    static let channels = 6
    private static let chunk = 240          // 48kHz で 5ms

    private let sampleRate: Double
    private let render: Render
    private let queue = DispatchQueue(label: "ai.nemut.effetune.spatial", qos: .userInteractive)
    private let stats = OSAllocatedUnfairLock(initialState: Stats())
    private let tone = OSAllocatedUnfairLock(initialState: false)
    /// 出力の遅れ。**queue の上で AVAudioSession に聞かない。**プロセス間の問い合わせなので、
    /// 返事を待つ間、積む処理が止まる。別の queue で 1 秒おきに読み直して置いておく。
    private let latency = OSAllocatedUnfairLock(initialState: 0.0)
    private let latencyQueue = DispatchQueue(label: "ai.nemut.effetune.spatial.latency", qos: .utility)
    private var latencyTimer: DispatchSourceTimer?

    // ここから下は queue の上だけで触る。
    private var renderer = AVSampleBufferAudioRenderer()
    private var clock = AVSampleBufferRenderSynchronizer()
    private var timer: DispatchSourceTimer?
    private var flushObserver: NSObjectProtocol?
    private let format: CMAudioFormatDescription
    private let samples: UnsafeMutablePointer<Float>
    private let list: UnsafeMutableAudioBufferListPointer
    private var queued: Int64 = 0
    private var started = false
    private var clockSeen = -1.0
    private var clockSince = 0.0
    private var lastPump = 0.0
    private var toneFrame = 0
    private var noise: UInt32 = 0x1234_5678

    init?(sampleRate: Double, render: @escaping Render) {
        self.sampleRate = sampleRate
        self.render = render

        let bytesPerFrame = UInt32(Self.channels * MemoryLayout<Float>.size)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(Self.channels), mBitsPerChannel: 32, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A
        var made: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &made) == noErr, let made else { return nil }
        format = made

        let count = Self.chunk * Self.channels
        samples = .allocate(capacity: count)
        samples.initialize(repeating: 0, count: count)
        list = AudioBufferList.allocate(maximumBuffers: 1)
        list[0] = AudioBuffer(mNumberChannels: UInt32(Self.channels),
                              mDataByteSize: UInt32(count * MemoryLayout<Float>.size),
                              mData: UnsafeMutableRawPointer(samples))
    }

    deinit {
        samples.deallocate()
        free(list.unsafeMutablePointer)
    }

    var snapshot: Stats {
        stats.withLock { let s = $0; $0.longestStallMs = 0; return s }
    }
    var isRunning: Bool { !stats.withLock { $0.failed } }

    /// 1 本ずつ順に雑音を鳴らす（C → R → Rs → Ls → L）。鎖の音の代わりに出す。
    var testTone: Bool {
        get { tone.withLock { $0 } }
        set { tone.withLock { $0 = newValue } }
    }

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
        queue.sync {
            fresh()
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .nanoseconds(0))
            t.setEventHandler { [weak self] in self?.pump() }
            t.resume()
            timer = t
        }
    }

    /// 戻ったあとは render を呼ばない（鎖を畳む前に呼ぶ）。
    func stop() {
        latencyTimer?.cancel()
        latencyTimer = nil
        queue.sync {
            timer?.cancel()
            timer = nil
            clock.setRate(0, time: .zero)
            renderer.flush()
            clock.removeRenderer(renderer, at: .zero, completionHandler: nil)
            if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
            flushObserver = nil
        }
    }

    // MARK: - queue の上

    private func fresh() {
        if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
        renderer = AVSampleBufferAudioRenderer()
        renderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        clock = AVSampleBufferRenderSynchronizer()
        // 既定の true だと、システムが十分と見るまで（こちらの先積みより多く）待つ。
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        clock.addRenderer(renderer)
        flushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer, queue: nil) { [stats] _ in stats.withLock { $0.flushes += 1 } }
        queued = 0
        started = false
        clockSeen = -1
        clockSince = ProcessInfo.processInfo.systemUptime
    }

    private func restart(_ why: String) {
        clock.setRate(0, time: .zero)
        renderer.flush()
        clock.removeRenderer(renderer, at: .zero, completionHandler: nil)
        fresh()
        stats.withLock { $0.restarts += 1; $0.lastRestart = why }
    }

    private func pump() {
        let now = ProcessInfo.processInfo.systemUptime
        let stall = lastPump > 0 ? (now - lastPump) * 1000 : 0
        lastPump = now
        stats.withLock { $0.longestStallMs = max($0.longestStallMs, stall) }
        if renderer.status == .failed {
            let text = renderer.error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "?"
            // 作り直しは AudioIO（followPeer が isRunning を見て start() し直す）。
            stats.withLock { $0.failed = true; $0.error = text }
            timer?.cancel()
            return
        }

        var heard = started ? CMTimeGetSeconds(clock.currentTime()) : 0
        if started {
            if heard != clockSeen { clockSeen = heard; clockSince = now }
            if clock.rate == 0 { restart("paused by iOS"); heard = 0 }
            else if Double(queued) / sampleRate < heard { restart("fell behind"); heard = 0 }
            else if now - clockSince > 1 { restart("clock stopped"); heard = 0 }
        }

        let target = max(0.02, latency.withLock { $0 } + Double(ETSpatialTest.margin.rawValue) / 1000)
        // 1 回に回す数を切る。目覚めが遅れても、ここで音のスレッドを占有し続けない。
        var budget = 100
        while budget > 0, Double(queued) / sampleRate - heard < target,
              renderer.isReadyForMoreMediaData {
            budget -= 1
            // 立ち上げと、遅れの読みが伸びたときの大きな穴は無音で埋める。入力は実時間で
            // しか届かないので、まとめて引くと受信の輪が枯れ、溜める量を増やされる。
            let gap = target - (Double(queued) / sampleRate - heard)
            // 少し止まっただけなら、その間に届いたぶんが輪に溜まっているので普通に引く。
            let silent = !started || gap > 0.12
            if silent, started { stats.withLock { $0.silentChunks += 1 } }
            guard enqueue(silent: silent) else { break }
        }
        if !started, queued > 0 {
            clock.setRate(1, time: .zero)
            started = true
            clockSince = now
        }
        let lead = (Double(queued) / sampleRate - heard) * 1000
        stats.withLock { $0.leadMs = lead; $0.targetMs = target * 1000 }
    }

    private func enqueue(silent: Bool) -> Bool {
        let bytes = Self.chunk * Self.channels * MemoryLayout<Float>.size
        list[0].mDataByteSize = UInt32(bytes)
        if silent {
            samples.update(repeating: 0, count: Self.chunk * Self.channels)
        } else {
            render(UInt32(Self.chunk), list.unsafeMutablePointer)
            if testTone { writeTone() }
        }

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
            sampleCount: Self.chunk,
            presentationTimeStamp: CMTime(value: queued, timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample
        else { return false }
        renderer.enqueue(sample)
        queued += Int64(Self.chunk)
        return true
    }

    private func writeTone() {
        let order = [2, 1, 5, 4, 0]
        let step = Int(sampleRate)
        let on = step * 7 / 10
        for i in 0..<Self.chunk {
            let position = toneFrame % step
            let lane = order[(toneFrame / step) % order.count]
            noise ^= noise << 13; noise ^= noise >> 17; noise ^= noise << 5
            let edge = min(1, Float(min(position, max(0, on - position))) / 480)
            let value = (Float(noise) / Float(UInt32.max) * 2 - 1) * 0.12 * edge
            for c in 0..<Self.channels { samples[i * Self.channels + c] = c == lane ? value : 0 }
            toneFrame += 1
        }
    }
}
