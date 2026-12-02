// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreImage
import Foundation
import VideoToolbox

/// 仪表经媒体控制通道（cmdType 0x20）回传的一次输入动作。
/// 坐标已按仪表上报的画布尺寸归一化到 0…1，便于直接喂给 CarPlay 触摸。
struct InstrumentTouch: Equatable {
    var id: Int
    var x: Double
    var y: Double
    var down: Bool
}

// Original CarWithin v1.0.3 6.2-inch stack, isolated from SE+ adaptations.
// Only the connection prelude adds optional IP discovery and reuses its socket.
enum Zeeho62Legacy {
    // BEGIN ORIGINAL62 output
    /// Runs codecs and UDP writes off the CarPlay receive queue.
    final class ZeehoOutput {
        static let width = 1024
        static let height = 512
        /// 1.0.88 给的春风档是 30 FPS；这里默认对齐，设置里可切回 25 对比稳定性/发热。
        static let defaultFPS = 30

        private let queue = DispatchQueue(label: "CarWithin.zeeho", qos: .userInitiated)
        private var session: Session?
        private var launcher: Launcher?
        private var restartWork: DispatchWorkItem?
        private var restartAttempts = 0
        private var connectedOnce = false
        private var waitingForWiFi = false
        private let stateLock = NSLock()
        private var linkUp = false
        /// Invalidates a pending scheduled connect as soon as another path connects directly.
        private var connectToken = UUID()

        private struct Launcher {
            var localAddress: String
            let targetAddress: String
            let phone: TailingPhoneInfo
            let screenShape: InstrumentScreenShape
            let frameRate: Int
            let onState: (String) -> Void
            let onLog: (String) -> Void
            let requestKeyframe: () -> Void
            let onTouch: (InstrumentTouch) -> Void
        }

        deinit { stop() }

        func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo,
                   screenShape: InstrumentScreenShape = .full, frameRate: Int = ZeehoOutput.defaultFPS,
                   onState: @escaping (String) -> Void,
                   onLog: @escaping (String) -> Void, requestKeyframe: @escaping () -> Void,
                   onTouch: @escaping (InstrumentTouch) -> Void) {
            stop()
            launcher = Launcher(localAddress: localAddress, targetAddress: targetAddress, phone: phone,
                                screenShape: screenShape, frameRate: frameRate, onState: onState, onLog: onLog,
                                requestKeyframe: requestKeyframe, onTouch: onTouch)
            connectedOnce = false
            restartAttempts = 0
            connect()
        }

        /// Called when Wi-Fi comes back so a pending backoff does not delay the reconnection.
        func retryNow() {
            stateLock.lock()
            let busy = linkUp
            stateLock.unlock()
            guard !busy, launcher != nil, connectedOnce else { return }
            restartWork?.cancel(); restartWork = nil
            waitingForWiFi = false
            connect()
        }

        private func connect() {
            // Any queued connect is now stale: this call owns the next session.
            connectToken = UUID()
            guard var launcher else { return }
            // A lock/unlock or a Wi-Fi drop can hand the phone a new DHCP lease. Binding to the
            // stale address then fails for every attempt, which looks like "the instrument vanished".
            if let current = ReceiverConfiguration.wifiIPv4Address() {
                waitingForWiFi = false
                if current != launcher.localAddress {
                    launcher.onLog("本机 Wi-Fi 地址已变更：\(launcher.localAddress) → \(current)，按新地址重连")
                    launcher.localAddress = current
                    self.launcher = launcher
                }
            } else {
                if !waitingForWiFi {
                    waitingForWiFi = true
                    launcher.onLog("当前没有 Wi-Fi 地址，等待重新连上仪表 Wi-Fi…")
                    launcher.onState("等待 Wi-Fi…")
                }
                scheduleConnect(after: 3)
                return
            }
            // Frames arrive on the CarPlay queue while reconnects happen on the main queue, so the
            // current session is always read and replaced under the same lock.
            currentSession()?.cancel()
            let next = Session(queue: queue, localAddress: launcher.localAddress, targetAddress: launcher.targetAddress,
                               phone: launcher.phone, screenShape: launcher.screenShape, frameRate: launcher.frameRate,
                               resumed: connectedOnce,
                               onState: launcher.onState, onLog: launcher.onLog,
                               requestKeyframe: launcher.requestKeyframe, onTouch: launcher.onTouch,
                               onReady: { [weak self] in
                                   self?.stateLock.lock(); self?.connectedOnce = true; self?.linkUp = true; self?.stateLock.unlock()
                               },
                               onFailure: { [weak self] in self?.scheduleReconnect(after: $0) })
            replaceSession(with: next)
            next.start()
        }

        private func currentSession() -> Session? {
            stateLock.lock(); defer { stateLock.unlock() }
            return session
        }

        @discardableResult
        private func replaceSession(with next: Session?) -> Session? {
            stateLock.lock(); defer { stateLock.unlock() }
            let previous = session
            session = next
            return previous
        }

        private func scheduleConnect(after delay: TimeInterval) {
            restartWork?.cancel()
            let token = UUID()
            connectToken = token
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.launcher != nil, self.connectToken == token else { return }
                self.connect()
            }
            restartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        /// Reconnects after an established link drops: the instrument TFT sleeping, a Wi-Fi hiccup,
        /// or the bike leaving the phone-link page. Links that never came up are not retried.
        /// The bike can sleep for a long time, so the retries keep going (with a longer backoff)
        /// until the user stops the session.
        private func scheduleReconnect(after uptime: TimeInterval) {
            guard let launcher, connectedOnce else { return }
            stateLock.lock(); linkUp = false; stateLock.unlock()
            if uptime > 30 { restartAttempts = 0 }
            restartAttempts += 1
            if restartAttempts <= 5 || restartAttempts % 5 == 0 {
                launcher.onLog("仪表连接已断开，自动重连（第 \(restartAttempts) 次）")
            }
            if restartAttempts == 30 {
                launcher.onLog("仍在等待仪表：如果车已熄火，请下次上车前回到 App 确认投屏；这里会一直重试")
            }
            launcher.onState("仪表连接已断开，正在重连…")
            let delay: TimeInterval = restartAttempts <= 5 ? 3 : restartAttempts <= 15 ? 8 : 15
            scheduleConnect(after: delay)
        }

        func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
            guard codec == .h264 else { return }
            currentSession()?.append(data, keyframe: keyframe)
        }

        func stop() {
            launcher = nil
            restartWork?.cancel(); restartWork = nil
            stateLock.lock(); connectedOnce = false; linkUp = false; stateLock.unlock()
            restartAttempts = 0
            waitingForWiFi = false
            guard let previous = replaceSession(with: nil) else { return }
            previous.cancel()
            queue.async { previous.close() }
        }

        private final class Session: @unchecked Sendable {
            let queue: DispatchQueue
            let onState: (String) -> Void
            let onLog: (String) -> Void
            let requestKeyframe: () -> Void
            let onTouch: (InstrumentTouch) -> Void
            private let onReady: () -> Void
            private let onFailure: (TimeInterval) -> Void
            private let lock = NSLock()
            private var cancelled = false
            private var acceptingFrames = true
            private var queued = 0
            private var skipping = false
            private var decoded: CVPixelBuffer?
            private var decodeError: Error?
            private var encoded: Result<H264EncodedFrame, Error>?

            private let connection: TailingConnection
            private var decoder: TailingH264Decoder?
            private var encoder: H264Encoder?
            private var parameters = VideoParameterSets(codec: .h264)
            private var waitingForIDR = true
            private var latest: CVPixelBuffer?
            private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
            private var fresh = false
            private var loggedResize = false
            private let screenShape: InstrumentScreenShape
            private let frameRate: Int
            private let origin = ProcessInfo.processInfo.systemUptime
            private var lastFrame = -Double.infinity
            private var lastKeyframe = -Double.infinity
            private var lastCodecFailure = -Double.infinity
            private var nextHeartbeat = 0.0
            private var counter: UInt32 = 0
            private var lastReply: Double?
            private var sentPicture = false
            private var status = ""
            /// 这一轮是掉线后的重连。仪表按 BACK 后会停在原生页面：TCP 照收，但一帧都不拉。
            /// 这时保持会话干等，比每 10 秒断开重连更容易在用户回到「手机互联」时接上。
            private let resumed: Bool

            init(queue: DispatchQueue, localAddress: String, targetAddress: String, phone: TailingPhoneInfo,
                 screenShape: InstrumentScreenShape, frameRate: Int, resumed: Bool,
                 onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
                 requestKeyframe: @escaping () -> Void, onTouch: @escaping (InstrumentTouch) -> Void, onReady: @escaping () -> Void, onFailure: @escaping (TimeInterval) -> Void) {
                self.queue = queue
                self.onTouch = onTouch
                self.screenShape = screenShape
                self.resumed = resumed
                self.frameRate = (20...60).contains(frameRate) ? frameRate : ZeehoOutput.defaultFPS
                self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                    profile: .zeeho62, phone: phone, log: onLog, onTouch: onTouch)
                self.onState = onState
                self.onLog = onLog
                self.requestKeyframe = requestKeyframe
                self.onReady = onReady
                self.onFailure = onFailure
            }

            func start() {
                report("正在连接极核仪表…")
                let began = ProcessInfo.processInfo.systemUptime
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        try connection.start()
                        guard active else { return }
                        onReady()
                        if resumed {
                            onLog("已重新接上仪表，等它开始拉流…")
                        }
                        report("仪表已连接，等待 CarPlay 画面…")
                        var first = true
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        // 30 FPS 压力测试：每 5 秒报一次真实发送帧率和热状态，方便实车对比。
                        var statsStart = ProcessInfo.processInfo.systemUptime
                        var sentInWindow = 0
                        var recoveries = 0
                        let interval = 1.0 / Double(frameRate)
                        while active {
                            try connection.checkHealth()
                            let ready = queue.sync { latest != nil }
                            if !ready { Thread.sleep(forTimeInterval: 0.05); continue }
                            let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                            if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                            try connection.waitForH264Request(timeout: 5)
                            nextFrame = ProcessInfo.processInfo.systemUptime + interval
                            guard active else { break }
                            let result = queue.sync { () -> H264EncodedFrame? in
                                guard active, let image = latest else { return nil }
                                return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                            }
                            let status = "正在投屏 · \(ZeehoOutput.width)×\(ZeehoOutput.height) · H.264 · 目标 \(frameRate) FPS"
                            guard let result else {
                                // Preserve the pending pull request until an encodable frame is available.
                                var recovered: H264EncodedFrame?
                                for _ in 0..<20 where active && recovered == nil {
                                    Thread.sleep(forTimeInterval: 0.05)
                                    recovered = queue.sync {
                                        guard let image = latest else { return nil }
                                        return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                                guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                                recoveries += 1
                                try connection.sendH264(recovered.data)
                                sentInWindow += 1
                                first = false
                                report(status)
                                continue
                            }
                            try connection.sendH264(result.data)
                            sentInWindow += 1
                            first = false
                            report(status)

                            let now = ProcessInfo.processInfo.systemUptime
                            let elapsed = now - statsStart
                            if elapsed >= 5 {
                                let actual = Double(sentInWindow) / elapsed
                                let thermal = Self.thermalName(ProcessInfo.processInfo.thermalState)
                                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled ? "开" : "关"
                                onLog(String(format: "投屏实测：%.1f 秒发送 %d 帧（%.1f FPS / 目标 %d），热状态 %@，低电量 %@，编码重试 %d 次",
                                             elapsed, sentInWindow, actual, frameRate, thermal, lowPower, recoveries))
                                statsStart = now; sentInWindow = 0; recoveries = 0
                            }
                        }
                    } catch {
                        if active {
                            onLog("极核输出失败：\(error.localizedDescription)")
                            connection.dumpRecentEvents()
                            report(resumed ? "仪表断开了投屏，正在重新连接…"
                                           : "连接仪表失败，正在重试…")
                            finish()
                            onFailure(ProcessInfo.processInfo.systemUptime - began)
                        }
                    }
                    connection.close()
                    queue.async { [self] in close() }
                }
            }

            /// Marks the session dead so late frames are dropped while a reconnect is pending.
            private func finish() {
                lock.withLock {
                    cancelled = true
                    acceptingFrames = false
                }
            }

            private var active: Bool { lock.withLock { !cancelled } }

            func cancel() { lock.withLock { cancelled = true }; connection.close() }

            func append(_ data: Data, keyframe: Bool) {
                let (accepted, needsKeyframe) = lock.withLock {
                    guard !cancelled, acceptingFrames else { return (false, false) }
                    if queued >= 6 {
                        let request = !skipping
                        skipping = true
                        return (false, request)
                    }
                    guard !skipping || keyframe else { return (false, false) }
                    skipping = false
                    queued += 1
                    return (true, false)
                }
                if needsKeyframe { requestKeyframe() }
                guard accepted else { return }
                queue.async { [self] in
                    defer { lock.withLock { queued -= 1 } }
                    guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                    decode(data, keyframe: keyframe)
                }
            }

            private func decode(_ data: Data, keyframe: Bool) {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        // Throttle rebuilds while VideoToolbox is unavailable during a lock transition.
                        guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
                        decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                        waitingForIDR = false
                    }
                    guard let decoder, !picture.isEmpty else { return }
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image { latest = image; fresh = true }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure("解码", error)
                    requestKeyframe()
                }
            }

            private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
                do {
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        encoder = try H264Encoder(width: ZeehoOutput.width, height: ZeehoOutput.height,
                                                  fps: frameRate, bitrate: 2_500_000) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    try encoder.encode(try fittedImage(image), presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure("编码", error)
                    return nil
                }
            }

            /// 把 CarPlay 帧放进 1024×512 画布。
            /// 开启圆角自适应时，先缩进仪表圆角的安全区：仪表是 1024×515 的圆角屏，满屏输出会把
            /// 状态栏时间、左侧 Dock 第一格和右下角压在屏幕圆角上。安全区尺寸与 CarPlay 出流
            /// 尺寸一致时只做逐行拷贝，不走 CoreImage 缩放（逐帧重采样会把内存吃光）。
            private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
                let width = ZeehoOutput.width, height = ZeehoOutput.height
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                let content = screenShape.contentRect(in: bounds)
                let sourceWidth = CVPixelBufferGetWidth(image), sourceHeight = CVPixelBufferGetHeight(image)
                if sourceWidth == width, sourceHeight == height, !screenShape.isAdaptive { return image }
                if screenShape.isAdaptive, sourceWidth == Int(content.width), sourceHeight == Int(content.height) {
                    return try place(image, in: content)
                }
                if !loggedResize {
                    loggedResize = true
                    let target = screenShape.isAdaptive ? "\(Int(content.width))×\(Int(content.height)) 安全区" : "\(width)×\(height)"
                    onLog("极核画面缩放：\(sourceWidth)×\(sourceHeight) → \(target)（逐帧软件缩放，内存与耗时都很高，应让 CarPlay 直接出 \(Int(content.width))×\(Int(content.height))）")
                }
                var buffer: CVPixelBuffer?
                let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                                 [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
                guard status == kCVReturnSuccess, let buffer else { throw ConfigurationError("无法分配极核缩放画面（\(status)）") }
                let source = CIImage(cvPixelBuffer: image)
                let scale = min(content.width / source.extent.width, content.height / source.extent.height)
                let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let positioned = scaled.transformed(by: CGAffineTransform(
                    translationX: content.midX - scaled.extent.width / 2,
                    y: content.midY - scaled.extent.height / 2))
                compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                                  to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
                if screenShape.isAdaptive { roundCorners(of: buffer, in: content) }
                return buffer
            }

            /// CarPlay 正好按安全区尺寸出流时，逐行拷贝到画布中央，四角再按屏幕圆角切掉。
            private func place(_ image: CVPixelBuffer, in rect: CGRect) throws -> CVPixelBuffer {
                let width = ZeehoOutput.width, height = ZeehoOutput.height
                var buffer: CVPixelBuffer?
                let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                                 [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
                guard status == kCVReturnSuccess, let buffer else { throw ConfigurationError("无法分配圆角画布（\(status)）") }
                CVPixelBufferLockBaseAddress(buffer, [])
                guard let destination = CVPixelBufferGetBaseAddress(buffer) else {
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    throw ConfigurationError("圆角画布没有可写内存")
                }
                let destinationStride = CVPixelBufferGetBytesPerRow(buffer)
                memset(destination, 0, destinationStride * height)

                CVPixelBufferLockBaseAddress(image, .readOnly)
                guard let source = CVPixelBufferGetBaseAddress(image) else {
                    CVPixelBufferUnlockBaseAddress(image, .readOnly)
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    throw ConfigurationError("CarPlay 画面没有可读内存")
                }
                let sourceStride = CVPixelBufferGetBytesPerRow(image)
                let rows = CVPixelBufferGetHeight(image)
                let rowBytes = min(CVPixelBufferGetWidth(image) * 4, min(sourceStride, destinationStride))
                let x = Int(rect.minX), y = Int(rect.minY)
                for row in 0..<rows {
                    memcpy(destination + (y + row) * destinationStride + x * 4,
                           source + row * sourceStride, rowBytes)
                }
                CVPixelBufferUnlockBaseAddress(image, .readOnly)
                CVPixelBufferUnlockBaseAddress(buffer, [])
                roundCorners(of: buffer, in: rect)
                return buffer
            }

            /// 把安全区四个角涂黑：圆弧与仪表屏幕圆角同心，切出来的角正好贴合屏幕。
            private func roundCorners(of buffer: CVPixelBuffer, in rect: CGRect) {
                let bounds = CGRect(x: 0, y: 0, width: ZeehoOutput.width, height: ZeehoOutput.height)
                let radius = screenShape.contentRadius(for: rect, in: bounds)
                guard radius >= 1 else { return }
                CVPixelBufferLockBaseAddress(buffer, [])
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                guard let base = CVPixelBufferGetBaseAddress(buffer),
                      let context = CGContext(data: base, width: ZeehoOutput.width, height: ZeehoOutput.height,
                                              bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                else { return }
                context.setFillColor(gray: 0, alpha: 1)
                let path = CGMutablePath()
                path.addRect(rect)
                path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
                context.addPath(path)
                context.fillPath(using: .evenOdd)
            }

            private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
                switch state {
                case .nominal: return "正常"
                case .fair: return "偏高"
                case .serious: return "较高"
                case .critical: return "过高（系统会降频）"
                @unknown default: return "未知"
                }
            }

            private func logCodecFailure(_ stage: String, _ error: Error) {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastCodecFailure > 4 { onLog("极核\(stage)恢复：\(error.localizedDescription)") }
                lastCodecFailure = now
            }

            private func report(_ message: String) {
                guard active, message != status else { return }
                status = message
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active else { return }
                    self.onState(message)
                }
            }

            private func fail(_ error: Error) {
                let message = "极核输出失败：\(error.localizedDescription)"
                onLog(message)
                report(message)
                close()
            }

            func close() {
                lock.withLock { acceptingFrames = false }
                connection.close()
                decoder?.invalidate()
                decoder = nil
                encoder?.invalidate()
                encoder = nil
                latest = nil
            }
        }
    }
    // END ORIGINAL62 output

    // BEGIN ORIGINAL62 connection
    // Adapted from xmz28/ninebot_pro: NinebotPro/Networking/TailingConnection.swift
    struct TailingDisplayProfile {
        let width: Int
        let height: Int
        let isZeeho: Bool
        static let tailing43 = TailingDisplayProfile(width: 480, height: 272, isZeeho: false)
        static let zeeho62 = TailingDisplayProfile(width: 1024, height: 512, isZeeho: true)
    }


    struct TailingPhoneInfo {
        let package: String
        let versionCode: Int
        let model: String
        let systemVersion: String
        let width: Int
        let height: Int
        let rotation: Int

        func display(mode: Int) -> [String: Any] {
            ["displayRotation": mode == 2 ? 0 : rotation,
             "width": mode == 2 ? min(width, height) : width,
             "height": mode == 2 ? max(width, height) : height,
             "enableAccessibility": false, "enableAOAHid": false, "mode": mode]
        }
    }

    struct TailingPorts {
        let control: UInt16
        let auxiliary: UInt16
        let video: UInt16
        let announcement: UInt16
        static let ios = TailingPorts(control: 10922, auxiliary: 10711, video: 10710, announcement: 10930)
    }

    /// 台铃 JPEG 和极核 H.264 共用的 PXC 投屏会话。
    final class TailingConnection: @unchecked Sendable {
        private let localIP: String
        private var targetIP: String
        private let profile: TailingDisplayProfile
        private let phone: TailingPhoneInfo
        private let ports: TailingPorts
        private let identityProvider: () throws -> TailingIdentity
        private let log: (String) -> Void
        private let onTouch: ((InstrumentTouch) -> Void)?
        private let condition = NSCondition()
        private var resources: [TailingSocket] = []
        private var timers: [DispatchSourceTimer] = []
        private var closed = false
        private var closeComplete = false
        private var failure: Error?
        private var identity: TailingIdentity?
        private var huid: String?
        private var signedHUID: Data?
        private var video: TailingSocket?
        private var reverseControl: TailingSocket?
        private var sentH264Prefix = false
        private var mediaStarted = false
        /// 仪表上报的画布尺寸，用来把反控帧坐标归一化。
        private var canvasWidth = 0
        private var canvasHeight = 0
        /// 原始反控帧只记前几帧，够实车校准即可，避免刷屏。
        private var loggedInputFrames = 0
        private var loggedUnknownAux = 0
        private var configured = false
        /// 最近 30 条协议事件。掉线时整段打出来，用来确认 BACK 之前仪表有没有发过隐藏指令。
        private var recentEvents: [String] = []
        private let eventClock = ProcessInfo.processInfo.systemUptime
        private var notedFirstPull = false
        private var notedFirstFrame = false
        private var isZeeho: Bool { profile.isZeeho }
        private var dashboard: String { profile.isZeeho ? "极核" : "台铃" }

        init(localIP: String, targetIP: String, profile: TailingDisplayProfile, phone: TailingPhoneInfo,
             ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
             log: @escaping (String) -> Void, onTouch: ((InstrumentTouch) -> Void)? = nil) {
            self.localIP = localIP; self.targetIP = targetIP; self.profile = profile; self.phone = phone
            self.ports = ports; self.identityProvider = identityProvider; self.log = log; self.onTouch = onTouch
        }

        /// 解析 cmdType 0x20 的反控帧：action(u16) x(u16) y(u16) pointer(u16) …
        /// action 2=按下 3=移动 1=抬起。坐标按仪表画布归一化后交回上层。
        private func handleInstrumentInput(_ body: Data) {
            guard body.count >= 8 else {
                log("仪表反控帧过短：\(body.count) 字节")
                return
            }
            let action = body.uint16LE(0)
            let rawX = body.uint16LE(2)
            let rawY = body.uint16LE(4)
            let pointer = body.uint16LE(6)
            if loggedInputFrames < 8 {
                loggedInputFrames += 1
                let hex = body.prefix(18).map { String(format: "%02x", $0) }.joined(separator: " ")
                log("仪表反控帧 #\(loggedInputFrames)：action=\(action) x=\(rawX) y=\(rawY) id=\(pointer) 长度=\(body.count) 原始=\(hex)")
            }
            guard let onTouch else { return }
            let width = Double(canvasWidth > 0 ? canvasWidth : profile.width)
            let height = Double(canvasHeight > 0 ? canvasHeight : profile.height)
            guard width > 0, height > 0 else { return }
            switch action {
            case 1, 2, 3:
                let x = min(max(Double(rawX) / width, 0), 1)
                let y = min(max(Double(rawY) / height, 0), 1)
                onTouch(InstrumentTouch(id: Int(pointer), x: x, y: y, down: action != 1))
            default:
                log("仪表反控帧动作未识别：\(action)")
            }
        }

        func start() throws {
            let loaded = try identityProvider()
            condition.lock(); identity = loaded; condition.unlock()
            var discoveredSocket: TailingSocket?
            if targetIP.isEmpty {
                log("极核 6.2 寸正在自动查找仪表 IP，本机 Wi-Fi 地址 \(localIP)")
                let discovered = try TailingDiscovery.connect(localIP: localIP, port: ports.announcement,
                    track: { [self] in try tracked($0) }, check: { [self] in try checkHealth() },
                    log: { [self] in log($0) }, waitForInstrument: true)
                targetIP = discovered.address
                discoveredSocket = discovered.socket
                log("极核 6.2 寸发现候选地址 \(targetIP)，继续使用原版协商")
            }
            // 先全部监听，再请求仪表反向连接；不使用所有网卡的通配地址。
            var listeners: [(UInt16, TailingSocket)] = []
            for port in [ports.control, ports.auxiliary, ports.video] {
                let server = try tracked(TailingSocket.create())
                try server.listen(localIP: localIP, port: port)
                listeners.append((port, server))
            }
            for (port, server) in listeners {
                DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
            }
            log("\(dashboard) TCP 已监听 \(localIP):\(ports.control)/\(ports.auxiliary)/\(ports.video)，正在协商")
            let announcement: TailingSocket
            if let discoveredSocket { announcement = discoveredSocket }
            else {
                // 手动 IP 模式：仪表投屏服务可能尚未开启，持续重试等待 10930 响应。
                var connected: TailingSocket?
                var attempt = 0
                while connected == nil {
                    try checkHealth()
                    attempt += 1
                    let candidate = try TailingSocket.create()
                    do {
                        try candidate.connect(localIP: localIP, remoteIP: targetIP, port: ports.announcement, timeout: 3)
                        connected = try tracked(candidate)
                    } catch {
                        candidate.close()
                        if attempt <= 3 || attempt % 10 == 0 {
                            log("等待 \(targetIP):\(ports.announcement) 开启投屏（第 \(attempt) 次）：\(error.localizedDescription)")
                        }
                        Thread.sleep(forTimeInterval: 1.5)
                    }
                }
                announcement = connected!
            }
            defer { announcement.close() }
            try announcement.write(TailingProtocol.control(0x70000010, payload: TailingProtocol.json([
                "phoneType": "iOS", "packageName": phone.package
            ])))
            let reply = try TailingProtocol.readControl { try announcement.readExactly($0, timeout: 3) }
            guard reply.command == 0x70000011,
                  try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
                throw TailingError.protocolFailure("仪表未接受 iOS 投屏请求")
            }
            let deadline = Date().addingTimeInterval(20)
            condition.lock()
            defer { condition.unlock() }
            while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || (isZeeho && reverseControl == nil)) {
                if !condition.wait(until: deadline) { throw TailingError.timeout("媒体会话未就绪，请退出官方投屏并重新开启仪表投屏") }
            }
            try checkLocked()
            UserDefaults.standard.set(targetIP, forKey: TailingDiscovery.savedAddressKey)
            log("\(dashboard) 媒体协商完成，等待仪表逐帧请求")
        }

        @discardableResult
        func sendJPEG(_ jpeg: Data) throws -> (pullWait: TimeInterval, writeTime: TimeInterval) {
            let (socket, pullWait) = try readFrameRequest(timeout: 5)
            let packet = try TailingProtocol.jpeg(jpeg)
            let writeStarted = ProcessInfo.processInfo.systemUptime
            do {
                try socket.write(packet)
            } catch {
                throw terminalError(or: TailingError.channel("发送 JPEG", error))
            }
            return (pullWait, ProcessInfo.processInfo.systemUptime - writeStarted)
        }

        func waitForH264Request(timeout: TimeInterval = 5) throws {
            _ = try readFrameRequest(timeout: timeout)
        }

        // 视频请求与发送由同一个会话任务顺序执行。
        func sendH264(_ accessUnit: Data) throws {
            let socket = try videoSocket()
            let packet = try TailingProtocol.h264(accessUnit, includePrefix: !sentH264Prefix)
            do {
                try socket.write(packet)
                sentH264Prefix = true
                if !notedFirstFrame {
                    notedFirstFrame = true
                    note("首个 H.264 帧已发出")
                }
            } catch {
                throw terminalError(or: TailingError.channel("发送 H.264", error))
            }
        }

        private func videoSocket() throws -> TailingSocket {
            condition.lock()
            defer { condition.unlock() }
            try checkLocked()
            guard let video else { throw TailingError.closed }
            return video
        }

        private func readFrameRequest(timeout: TimeInterval) throws -> (TailingSocket, TimeInterval) {
            let socket = try videoSocket()
            let pullStarted = ProcessInfo.processInfo.systemUptime
            let request: TailingProtocol.Auxiliary
            do {
                request = try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: timeout) }
            } catch {
                throw terminalError(or: TailingError.channel("等待视频拉帧请求", error))
            }
            let pullWait = ProcessInfo.processInfo.systemUptime - pullStarted
            guard request.command == 0x72, request.payload.isEmpty else {
                throw TailingError.protocolFailure(String(format: "视频通道收到 0x%04x（%d 字节），预期空载荷 0x72",
                                                         Int(request.command), request.payload.count))
            }
            if !notedFirstPull {
                notedFirstPull = true
                note("视频通道开始拉流")
            }
            return (socket, pullWait)
        }

        func checkHealth() throws {
            condition.lock()
            defer { condition.unlock() }
            try checkLocked()
        }

        private func terminalError(or fallback: Error) -> Error {
            do { try checkHealth() } catch { return error }
            return fallback
        }

        /// 只留最近 30 条，够看清掉线前的最后动作，又不会把日志撑爆。
        private func note(_ text: String) {
            condition.lock()
            let elapsed = ProcessInfo.processInfo.systemUptime - eventClock
            recentEvents.append(String(format: "%.1fs %@", elapsed, text))
            if recentEvents.count > 30 { recentEvents.removeFirst(recentEvents.count - 30) }
            condition.unlock()
        }

        /// 掉线时把事件流水整段打出来：有隐藏控制帧就藏在这里，没有就彻底死心。
        func dumpRecentEvents() {
            condition.lock()
            let events = recentEvents
            condition.unlock()
            guard !events.isEmpty else { return }
            log("断线前最近 \(events.count) 条协议事件：")
            for event in events { log("  " + event) }
        }

        func close() {
            condition.lock()
            if closed {
                while !closeComplete { condition.wait() }
                condition.unlock()
                return
            }
            closed = true
            let sockets = resources
            let pendingTimers = timers
            // Even after a failed channel the instrument may still believe it is mirroring;
            // tell it to stop so the next announcement is accepted instead of ignored.
            let reverse = reverseControl
            resources.removeAll(); timers.removeAll()
            condition.broadcast()
            condition.unlock()
            pendingTimers.forEach { $0.cancel() }
            if let reverse {
                do {
                    try sendMirrorControl(reverse, start: false, identifier: UInt32.max, timeout: 0.25)
                    log("极核已发送停止投屏通知")
                } catch {
                    log("极核停止通知发送失败：\(error.localizedDescription)")
                }
            }
            sockets.forEach { $0.close() }
            condition.lock()
            closeComplete = true
            condition.broadcast()
            condition.unlock()
        }

        private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
            condition.lock()
            defer { condition.unlock() }
            if closed { socket.close(); throw TailingError.closed }
            resources.append(socket)
            return socket
        }

        private func accept(_ server: TailingSocket, port: UInt16) {
            do {
                while true {
                    let socket = try tracked(server.accept(remoteIP: targetIP))
                    if isZeeho { log("极核 TCP\(port) 已回连") }
                    note("仪表连接 TCP\(port)")
                    if port == ports.video {
                        condition.lock()
                        if video == nil && !closed { video = socket; condition.broadcast() }
                        else { socket.close() }
                        condition.unlock()
                    } else {
                        DispatchQueue.global(qos: .userInitiated).async { [self] in
                            do {
                                if port == ports.auxiliary { try auxiliary(socket) }
                                else { try control(socket) }
                            } catch {
                                let channel = port == ports.auxiliary ? "媒体控制 TCP\(port)" : "会话控制 TCP\(port)"
                                fail(TailingError.channel(channel, error))
                            }
                        }
                    }
                }
            } catch { fail(error) }
        }

        private func control(_ socket: TailingSocket) throws {
            var reverseStarted = false
            var reportedUnsupported = false
            while true {
                // 连接在两条完整消息之间可以静默，收到半条消息后仍限制读取时间。
                var readingHeader = true
                let request = try TailingProtocol.readControl { count in
                    defer { readingHeader = false }
                    return try socket.readExactly(count, waitForFirstByte: readingHeader)
                }
                if request.command != 0x70000000 {
                    note(String(format: "控制 0x%08x %d 字节", request.command, request.payload.count))
                }
                var payload = Data()
                switch request.command {
                case 0x10000, 0x20000, 0x10740, 0x10040, 0x70000000:
                    break
                case 0x10690 where isZeeho, 0x10780 where isZeeho:
                    // 极核上报 FTP 速率和运行日志，投屏会话只确认收到。
                    break
                case 0x103e0 where isZeeho:
                    // 0x103e1 是收件确认。序列号校验结果使用独立命令。
                    log("极核收到序列号校验请求，等待仪表继续媒体协商")
                case 0x10010:
                    let object = try TailingProtocol.object(request.payload)
                    guard let name = object["HUName"] as? String, !name.isEmpty, name.utf8.count <= 128,
                          let huid = object["HUID"] as? String, !huid.isEmpty else {
                        throw TailingError.protocolFailure("仪表设备资料不完整")
                    }
                    if isZeeho && name == "TL-DASH-V2" {
                        throw TailingError.protocolFailure("目标报告台铃 TL-DASH-V2，请检查仪表配置")
                    }
                    if !isZeeho && name != "TL-DASH-V2" {
                        throw TailingError.protocolFailure("目标能力不是已支持的 TL-DASH-V2")
                    }
                    condition.lock(); let identity = self.identity; condition.unlock()
                    guard let identity else { throw TailingError.closed }
                    let signature = try identity.sign(huid)
                    payload = try TailingProtocol.json([
                        "pxcVersion": "1.0.2", "phoneUUID": identity.phoneID,
                        "phoneBrand": "iPhone", "phoneModel": phone.model,
                        "phoneOsVersion": phone.systemVersion, "phoneOs": "iOS",
                        "package": phone.package, "versionCode": phone.versionCode, "token": 0,
                        "pubkey": try identity.publicKey().base64EncodedString(),
                        "encryptedHUID": signature.base64EncodedString(), "bluetoothName": "",
                        "supportH264IFrame": isZeeho, "supportFunction": 128, "mirrorRequestReconnect": true
                    ])
                    try replyControl(socket, request, payload: payload)
                    condition.lock()
                    self.huid = huid; signedHUID = signature; condition.broadcast()
                    condition.unlock()
                    log("仪表报告 HUName=\(name.debugDescription)，已回应本机 RSA2048 身份")
                    continue
                case 0x10450:
                    let time = Int64(Date().timeIntervalSince1970 * 1_000)
                    payload = try TailingProtocol.json([
                        "time": time, "currentTime": time + Int64(TimeZone.current.secondsFromGMT()) * 1_000,
                        "currentTimeZone": TimeZone.current.identifier
                    ])
                case 0x80000010:
                    // 与安卓修正一致：这是“不支持”回应，不是请求。可选状态不被支持时，
                    // 仍等待身份、媒体配置与启动三个必要条件，不触发额外状态发送。
                    if !reportedUnsupported {
                        reportedUnsupported = true
                        log("仪表报告不支持某项控制消息，继续核对必要媒体协商")
                    }
                    continue
                case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:
                    continue // 回应不再回应，避免往返循环。
                default:
                    let hex = request.payload.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                    log(String(format: "未支持的协商命令 0x%08x（%d 字节）载荷=%@", request.command, request.payload.count, hex))
                    throw TailingError.protocolFailure(String(format: "未支持的协商命令 0x%08x", request.command))
                }
                try replyControl(socket, request, payload: payload)
                if request.command == 0x20000 && !reverseStarted {
                    reverseStarted = true
                    try sendControl(socket, command: 0x204c0, identifier: 1, object: ["state": 0, "msg": ""])
                    try sendControl(socket, command: 0x20020, identifier: 2, object: phone.display(mode: 2))
                    try sendControl(socket, command: 0x20030, identifier: 3, object: phone.display(mode: 1))
                    try socket.write(TailingProtocol.control(0x20050, identifier: 4))
                    try sendControl(socket, command: 0x205a0, identifier: 5, object: ["isMaskVisible": false])
                    if isZeeho { try startZeehoMirror(socket) }
                    startHeartbeat(socket)
                }
            }
        }

        private func replyControl(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
            try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier, payload: payload))
        }

        private func sendControl(_ socket: TailingSocket, command: UInt32, identifier: UInt32,
                                 object: [String: Any]) throws {
            try socket.write(TailingProtocol.control(command, identifier: identifier, payload: TailingProtocol.json(object)))
        }

        private func startZeehoMirror(_ socket: TailingSocket) throws {
            condition.lock()
            defer { condition.unlock() }
            try checkLocked()
            guard reverseControl == nil else { return }
            try sendMirrorControl(socket, start: true, identifier: 6, timeout: 0.25)
            reverseControl = socket
            log("极核已发送开始投屏通知")
            condition.broadcast()
        }

        private func sendMirrorControl(_ socket: TailingSocket, start: Bool, identifier: UInt32,
                                       timeout: TimeInterval) throws {
            let payload = try TailingProtocol.json(["control": start ? 1 : 0])
            try socket.write(TailingProtocol.control(0x20590, identifier: identifier, payload: payload), timeout: timeout)
        }

        private func startHeartbeat(_ socket: TailingSocket) {
            // iOS 成功抓包中同屏状态只在启动时发送，反向连接随后用 0x70000000 保活。
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.hanlin.ninebotpro.tailing.status"))
            var identifier: UInt32 = isZeeho ? 7 : 6
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self, weak socket] in
                guard let self, let socket else { return }
                do {
                    try socket.write(TailingProtocol.control(0x70000000, identifier: identifier))
                    identifier &+= 1
                } catch { self.fail(TailingError.channel("发送会话保活", error)) }
            }
            condition.lock()
            let stopped = closed
            if !stopped { timers.append(timer) }
            // 即便已经停止，也先激活再取消，避免释放未激活的 dispatch source。
            timer.resume()
            if stopped { timer.cancel() }
            condition.unlock()
        }

        private func auxiliary(_ socket: TailingSocket) throws {
            while true {
                // 此通道可能长时间空闲，停止通过 shutdown 唤醒。
                var readingHeader = true
                let request = try TailingProtocol.readAuxiliary { count in
                    defer { readingHeader = false }
                    return try socket.readExactly(count, waitForFirstByte: readingHeader)
                }
                note(String(format: "媒体 0x%02x %d 字节", request.command, request.payload.count))
                var payload = Data()
                let response: UInt16
                switch request.command {
                case 0x10:
                    guard request.payload.count >= 32 else {
                        throw TailingError.protocolFailure("媒体配置载荷不足 32 字节")
                    }
                    let width = request.payload.uint16LE(0)
                    let height = request.payload.uint16LE(2)
                    canvasWidth = Int(width); canvasHeight = Int(height)
                    // 春风 150AURA 上报 1024×515，按 16 对齐后实际编码 1024×512。
                    let validDimensions = isZeeho
                        ? width == 1024 && (height == 480 || height == 488 || height == 512 || height == 515 || height == 516)
                        : width == 480 && height == 272
                    guard validDimensions else {
                        throw TailingError.protocolFailure("仪表媒体尺寸 \(width)×\(height) 与 \(dashboard) 配置不符")
                    }
                    let deadline = Date().addingTimeInterval(5)
                    condition.lock()
                    while signedHUID == nil && !closed {
                        if !condition.wait(until: deadline) { break }
                    }
                    let signature = signedHUID, huid = self.huid, identity = self.identity
                    condition.unlock()
                    guard let signature, let huid, let identity,
                          let echoed = Data(base64Encoded: request.payload.dropFirst(32), options: .ignoreUnknownCharacters),
                          echoed == signature else { throw TailingError.protocolFailure("媒体身份回显不匹配") }
                    try identity.verify(echoed, huid: huid)
                    payload.appendLE(UInt32(isZeeho ? 2 : 1))
                    payload.appendLE(UInt16(profile.width))
                    payload.appendLE(UInt16(profile.height))
                    response = 0x11
                    condition.lock(); configured = true; condition.unlock()
                    log("媒体身份回显校验通过，仪表报告 \(width)×\(height)，回应 \(isZeeho ? "H.264" : "JPEG") / \(profile.width)×\(profile.height)")
                case 0x70:
                    condition.lock(); let ready = configured; condition.unlock()
                    guard ready else { throw TailingError.protocolFailure("仪表在配置完成前请求媒体启动") }
                    try socket.write(TailingProtocol.auxiliary(0x71, token: request.token))
                    condition.lock(); mediaStarted = true; condition.broadcast(); condition.unlock()
                    continue
                case 0x40: response = 0x41
                case 0x30:
                    response = 0x31; payload.appendLE(UInt32(5002)); payload.appendLE(UInt32(1))
                case 0x60:
                    response = 0x61; payload = try TailingProtocol.json(["supportFunction": 0])
                case 0x20:
                    // 仪表把车把/触摸操作按这条通道回传。丢掉它，仪表上的操作就永远到不了 CarPlay。
                    handleInstrumentInput(request.payload)
                    continue
                default:
                    response = 0x7f02
                    if loggedUnknownAux < 12 {
                        loggedUnknownAux += 1
                        let hex = request.payload.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                        log(String(format: "媒体控制通道暂不支持 0x%04x（%d 字节）载荷=%@", request.command, request.payload.count, hex))
                    }
                }
                try socket.write(TailingProtocol.auxiliary(response, token: request.token, payload: payload))
            }
        }

        private func checkLocked() throws {
            if let failure { throw failure }
            if closed { throw TailingError.closed }
        }

        private func fail(_ error: Error) {
            note("链路失败：\(error.localizedDescription)")
            condition.lock()
            let shouldFail = !closed && failure == nil
            if shouldFail { failure = error }
            condition.unlock()
            if shouldFail { close() }
        }
    }
    // END ORIGINAL62 connection

    // BEGIN ORIGINAL62 protocol
    enum TailingProtocol {
        struct Control: Equatable {
            let command: UInt32
            let identifier: UInt32
            let payload: Data
        }

        struct Auxiliary: Equatable {
            let command: UInt16
            let token: UInt32
            let payload: Data
        }

        static func control(_ command: UInt32, identifier: UInt32 = 0, payload: Data = Data()) throws -> Data {
            guard payload.count <= 65_536 - 16 else { throw TailingError.protocolFailure("控制帧过长") }
            let size = UInt32(16 + payload.count)
            var data = Data()
            for value in [command, size, command ^ size, identifier] { data.appendLE(value) }
            data.append(payload)
            return data
        }

        static func readControl(_ read: (Int) throws -> Data) throws -> Control {
            let head = try read(16)
            guard head.count == 16 else { throw TailingError.protocolFailure("控制头截断") }
            let command = head.uint32LE(0), length = Int(head.uint32LE(4))
            guard (16...65_536).contains(length), head.uint32LE(8) == command ^ UInt32(length) else {
                throw TailingError.protocolFailure("控制帧长度或异或校验错误")
            }
            // iOS 样本第 4 字段存在非零值；保存并在回复时回显，不将其强制视为零。
            let payload = try read(length - 16)
            guard payload.count == length - 16 else { throw TailingError.protocolFailure("控制载荷截断") }
            return Control(command: command, identifier: head.uint32LE(12), payload: payload)
        }

        static func auxiliary(_ command: UInt16, token: UInt32 = 0, payload: Data = Data()) throws -> Data {
            guard payload.count <= 8_192 else { throw TailingError.protocolFailure("媒体控制帧过长") }
            var data = Data()
            data.appendLE(command); data.appendLE(UInt16(payload.count)); data.appendLE(token)
            data.append(payload)
            return data
        }

        static func readAuxiliary(_ read: (Int) throws -> Data) throws -> Auxiliary {
            let head = try read(8)
            guard head.count == 8 else { throw TailingError.protocolFailure("媒体控制头截断") }
            let length = Int(head.uint16LE(2))
            guard length <= 8_192 else { throw TailingError.protocolFailure("媒体控制载荷过长") }
            let payload = try read(length)
            guard payload.count == length else { throw TailingError.protocolFailure("媒体控制载荷截断") }
            return Auxiliary(command: head.uint16LE(0), token: head.uint32LE(4), payload: payload)
        }

        static func jpeg(_ jpeg: Data) throws -> Data {
            guard jpeg.count >= 4, jpeg.count <= 8 * 1_024 * 1_024,
                  jpeg.starts(with: [0xff, 0xd8]), jpeg.suffix(2) == Data([0xff, 0xd9]) else {
                throw TailingError.protocolFailure("JPEG 不完整或过长")
            }
            var data = Data()
            data.appendLE(UInt32(jpeg.count)); data.append(jpeg)
            return data
        }

        static func h264(_ accessUnit: Data, includePrefix: Bool) throws -> Data {
            guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
                  accessUnit.starts(with: [0, 0, 0, 1]) else {
                throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
            }
            var data = Data(count: includePrefix ? 8 : 0)
            data.appendLE(UInt32(accessUnit.count))
            data.append(accessUnit)
            return data
        }

        static func json(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }

        static func object(_ data: Data) throws -> [String: Any] {
            // 官方 iOS 的部分 JSON 以 NUL 结尾。
            var payload = data
            while payload.last == 0 { payload.removeLast() }
            guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                throw TailingError.protocolFailure("控制 JSON 无效")
            }
            return object
        }
    }
    // END ORIGINAL62 protocol

    // BEGIN ORIGINAL62 errors
    enum TailingError: LocalizedError {
        case protocolFailure(String)
        case timeout(String)
        case closed
        case system(String, Int32)
        case channel(String, Error)

        var errorDescription: String? {
            switch self {
            case .protocolFailure(let text): return "台铃协议：\(text)"
            case .timeout(let text): return "台铃等待超时：\(text)"
            case .closed: return "台铃会话已关闭"
            case .channel(let name, let error): return "\(name)：\(error.localizedDescription)"
            case .system(let text, let code): return "台铃\(text)失败（\(code)）"
            }
        }
    }
    // END ORIGINAL62 errors

}
