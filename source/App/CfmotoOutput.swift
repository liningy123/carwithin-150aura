import CoreImage
import Foundation
import VideoToolbox

/// 春风仪表（HUName 形如 CFMOTO-xxxxxx）的输出规格。
/// 仪表原生像素：5 寸 800×386，6.2 寸 1024×515；H.264 4:2:0 要求偶数，
/// 1024×515 按 1024×516 编码，协议里回给仪表的就是实际编码尺寸。
struct CfmotoProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int
    let label: String

    static let fiveInch = CfmotoProfile(width: 800, height: 386, fps: 30, bitrate: 3_500_000, label: "春风 5 寸")
    static let sixInch = CfmotoProfile(width: 1024, height: 515, fps: 30, bitrate: 4_500_000, label: "春风 6.2 寸")

    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var title: String { "\(width)×\(height)" }

    /// 仪表在 PXC 媒体配置里报的尺寸按 16 对齐（800×386 → 800×384，1024×515 → 1024×512）。
    var pxcWidth: Int { width & ~0xF }
    var pxcHeight: Int { height & ~0xF }
}

/// 春风仪表投屏输出：把 CarPlay 的 H.264 解回像素，缩放成仪表尺寸重新编码，
/// 再按仪表逐帧请求（PXC 协议，10920/10921/10922）送过去。
/// 握手、身份、SN 校验、媒体配置全部由 PxcConnection 负责。
///
/// 车把上的 BACK 由仪表固件自己消费：按下就退出「手机互联」页，连接的三个 TCP 同时被关，
/// App 收不到任何按键帧，也没有协议可以回绝。既然拦不住，这里改成**守着**：
/// 会话一断就保留 CarPlay、重新监听 10920/10921/10922 并继续探测 10930，
/// 用户按回仪表上的「手机互联」，一两秒内自动重新握手出画，手机不用碰。
final class CfmotoOutput {
    /// 断线后重新尝试的间隔。仪表刚退出时端口还没释放，留一点余量。
    private static let retryDelay: TimeInterval = 1.2

    private let queue: DispatchQueue
    private var session: Session?

    init(name: String = "cfmoto") {
        queue = DispatchQueue(label: "CarWithin.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo, profile: CfmotoProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           phone: phone, profile: profile,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let profile: CfmotoProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let localAddress: String
        private let targetAddress: String
        private let phone: TailingPhoneInfo
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        /// 每一轮重连都换一个新的 PxcConnection：它的端口和 socket 不能复用。
        private var connection: PxcConnection?
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private var encodeWidth: Int
        private var encodeHeight: Int
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var status = ""
        /// 上一次失败的原因，用来避免重连循环把同一条错误刷满日志。
        private var lastFailure = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, phone: TailingPhoneInfo,
             profile: CfmotoProfile, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phone = phone
            self.profile = profile
            self.encodeWidth = profile.pxcWidth
            self.encodeHeight = profile.pxcHeight
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func start() {
            report("正在连接\(profile.label)仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var attempt = 0
                while active {
                    attempt += 1
                    queue.sync { prepareForAttempt() }
                    if attempt > 1, attempt <= 3 || attempt % 10 == 0 {
                        onLog("\(profile.label)投屏已断开，\(Int(CfmotoOutput.retryDelay * 1000)) ms 后自动重连（第 \(attempt) 次）")
                    }
                    sleepWhileActive(attempt == 1 ? 0 : CfmotoOutput.retryDelay)
                    guard active else { break }
                    let connection = makeConnection()
                    guard install(connection) else { connection.close(); break }
                    var connected = false
                    do {
                        try run(connection, freshKeyframe: attempt > 1) { connected = true }
                    } catch {
                        connection.close()
                        guard active else { break }
                        if Self.isClosed(error) { break }
                        let text = error.localizedDescription
                        if text != lastFailure || attempt <= 3 || attempt % 10 == 0 {
                            onLog("\(profile.label)输出失败：\(text)")
                            lastFailure = text
                        }
                        report(connected ? "仪表已退出投屏，正在等它回到「手机互联」…"
                               : "\(profile.label)连接失败，正在重试…")
                    }
                }
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        private static func isClosed(_ error: Error) -> Bool {
            if let tailing = error as? TailingError, case .closed = tailing { return true }
            return false
        }

        private func makeConnection() -> PxcConnection {
            PxcConnection(localIP: localAddress, targetIP: targetAddress, phone: phone,
                          dashboard: profile.label, log: onLog)
        }

        private func install(_ next: PxcConnection) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                connection = next
                return true
            }
        }

        func cancel() {
            let open = lock.withLock { () -> PxcConnection? in
                cancelled = true
                acceptingFrames = false
                return connection
            }
            open?.close()
        }

        /// 等 `seconds` 秒，期间随时可以被停止。
        private func sleepWhileActive(_ seconds: TimeInterval) {
            guard seconds > 0 else { return }
            let deadline = Date().addingTimeInterval(seconds)
            while active, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        }

        /// 新一轮重连前清掉上一轮的解码 / 编码状态：尺寸可能变了，旧帧也不能再送。
        private func prepareForAttempt() {
            lock.withLock {
                guard !cancelled else { return }
                acceptingFrames = true
            }
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            parameters = VideoParameterSets(codec: .h264)
            waitingForIDR = true
            latest = nil
            lastKeyframe = -.infinity
            encodeWidth = profile.pxcWidth
            encodeHeight = profile.pxcHeight
        }

        /// 一轮完整的会话：握手 → 仪表逐帧拉流。只有被停止时才会正常返回。
        private func run(_ connection: PxcConnection, freshKeyframe: Bool, onConnected: () -> Void) throws {
            try connection.start()
            guard active else { return }
            let size = connection.mediaSize
            queue.sync {
                encodeWidth = size.width
                encodeHeight = size.height
            }
            onConnected()
            report("仪表已连接，等待 CarPlay 画面…")
            // 重连时解码器是新建的，要等一个 IDR 才能出画；主动向 CarPlay 讨一个，别干等。
            if freshKeyframe { requestKeyframe() }
            var first = true
            var nextFrame = ProcessInfo.processInfo.systemUptime
            while active {
                try connection.checkHealth()
                let ready = queue.sync { latest != nil }
                if !ready { Thread.sleep(forTimeInterval: 0.05); continue }
                let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                try connection.waitForH264Request(timeout: 4)
                nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(profile.fps)
                guard active else { break }
                let result = queue.sync { () -> H264EncodedFrame? in
                    guard active, let image = latest else { return nil }
                    return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                }
                guard let result else {
                    // 仪表已经拉帧，这里保留请求，等一帧可编码画面用关键帧补上。
                    var recovered: H264EncodedFrame?
                    for _ in 0..<20 where active && recovered == nil {
                        Thread.sleep(forTimeInterval: 0.05)
                        recovered = queue.sync {
                            guard let image = latest else { return nil }
                            return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                        }
                    }
                    guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                    try connection.sendH264(recovered.data)
                    first = false
                    report("正在投屏 · \(profile.title) · H.264")
                    continue
                }
                try connection.sendH264(result.data)
                first = false
                report("正在投屏 · \(profile.title) · H.264")
            }
        }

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
                defer { lock.withLock { queued = max(0, queued - 1) } }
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
                if let image { latest = image }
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
                    encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                              fps: profile.fps, bitrate: profile.bitrate) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                try encoder.encode(try fittedImage(image), presentationTime: stamp,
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

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError("无法分配\(profile.label)缩放画面（\(status)）")
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog("\(profile.label)\(stage)恢复：\(error.localizedDescription)") }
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

        func close() {
            let open = lock.withLock { () -> PxcConnection? in
                acceptingFrames = false
                defer { connection = nil }
                return connection
            }
            open?.close()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
        }
    }
}
