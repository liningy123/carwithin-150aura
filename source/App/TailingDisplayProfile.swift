import Foundation
import CoreGraphics

enum ZeehoFrameRate: Int, CaseIterable, Sendable {
    case fps25 = 25
    case fps30 = 30
    case fps60 = 60

    var title: String { self == .fps60 ? "60 FPS（实验）" : "\(rawValue) FPS" }
    var sourceFPS: Int { max(30, rawValue) }
    var bitrate: Int { 2_500_000 * rawValue / 25 }
}

enum ZeehoVideoMode: Int, CaseIterable, Sendable {
    case transcode = 0, relay = 1
    var title: String { self == .relay ? "H.264 直传（实验）" : "兼容转码" }
    func effective(for rate: ZeehoFrameRate) -> Self {
        // A compressed P-frame cannot be discarded to turn a 30 FPS source into 25 FPS.
        rate == .fps25 ? .transcode : self
    }
}

enum ZeehoCanvas: Int, CaseIterable, Sendable {
    case wide = 0, compatible = 1
    var title: String { self == .wide ? "全宽 1600×770" : "兼容 800×480" }
    var size: InstrumentFrameSize {
        self == .wide ? InstrumentFrameSize(width: 1600, height: 770) : InstrumentFrameSize(width: 800, height: 480)
    }
}

/// A bounded compressed-frame FIFO. On overflow, discard the dependent GOP and wait for IDR.
/// The owner supplies synchronization and SPS/PPS with every keyframe.
struct ZeehoRelayBuffer {
    private var frames: [Data] = []
    private var bytes = 0
    private(set) var waitingForKeyframe = true
    private(set) var discardedGroups = 0
    let maximumFrames: Int
    let maximumBytes: Int

    init(maximumFrames: Int = 30, maximumBytes: Int = 8 * 1024 * 1024) {
        precondition(maximumFrames > 0 && maximumBytes > 0)
        self.maximumFrames = maximumFrames
        self.maximumBytes = maximumBytes
    }

    mutating func reset() {
        frames.removeAll(keepingCapacity: true)
        bytes = 0
        waitingForKeyframe = true
    }

    /// True means that a new keyframe is required. Never retain a dependent tail after overflow.
    mutating func append(_ data: Data, keyframe: Bool) -> Bool {
        if data.count > maximumBytes {
            reset(); discardedGroups += 1
            return true
        }
        if frames.count >= maximumFrames || bytes + data.count > maximumBytes {
            reset(); discardedGroups += 1
        }
        guard !waitingForKeyframe || keyframe else { return true }
        waitingForKeyframe = false
        frames.append(data); bytes += data.count
        return false
    }

    mutating func pop() -> Data? {
        guard !frames.isEmpty else { return nil }
        let result = frames.removeFirst()
        bytes -= result.count
        return result
    }
}

struct InstrumentFrameSize: Equatable, Sendable, CustomStringConvertible {
    let width: Int
    let height: Int

    var description: String { "\(width)×\(height)" }

    func fittedRect(for source: CGSize) -> CGRect {
        let canvasWidth = CGFloat(width), canvasHeight = CGFloat(height)
        let scale = min(canvasWidth / source.width, canvasHeight / source.height)
        let w = source.width * scale, h = source.height * scale
        return CGRect(x: (canvasWidth - w) / 2, y: (canvasHeight - h) / 2, width: w, height: h)
    }
}

/// 仪表屏幕的圆角形状（春风 150AURA 这类四角大圆角的屏幕）。
///
/// 直接把 CarPlay 满屏铺满 1024×512，四个角会压在仪表的圆角上：状态栏时间、左侧 Dock
/// 第一格、右下角都会被切掉一截。这里按圆角半径算出"内接安全区"，把画面缩进安全区再
/// 送出，画面自身的四角也按同心圆弧切掉，于是圆角屏上看到的就是 1.0.86 那种带黑边、
/// 四角圆润的效果。
struct InstrumentScreenShape: Equatable, Sendable {
    /// 屏幕圆角半径，单位是编码画布像素（1024 宽画布下的绝对像素）。
    var cornerRadius: CGFloat
    /// 圆角之外再留的余量，避免贴着圆弧。
    var margin: CGFloat

    static let full = InstrumentScreenShape(cornerRadius: 0, margin: 0)

    init(cornerRadius: CGFloat, margin: CGFloat = 4) {
        self.cornerRadius = cornerRadius
        self.margin = margin
    }

    var isAdaptive: Bool { cornerRadius >= 8 }

    /// 圆角矩形的内接矩形：圆弧到直边的最大内缩是 r - r/√2，再额外留 margin。
    /// CarPlay 的 H.264 流宽高按 16 对齐，这里向下取 16 的倍数并居中，
    /// 保证 CarPlay 出流尺寸和仪表输出端的安全区完全一致，送画面时只做逐行拷贝。
    func contentRect(in bounds: CGRect) -> CGRect {
        guard isAdaptive else { return bounds }
        let radius = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        let inset = margin + radius * (1 - 1 / CGFloat(2).squareRoot())
        let width = ((bounds.width - inset * 2) / 16).rounded(.down) * 16
        let height = ((bounds.height - inset * 2) / 16).rounded(.down) * 16
        guard width >= 320, height >= 320 else { return bounds }
        return CGRect(x: bounds.minX + ((bounds.width - width) / 2).rounded(),
                      y: bounds.minY + ((bounds.height - height) / 2).rounded(),
                      width: width, height: height)
    }

    /// 画面自己的圆角：与屏幕圆角同心，画面边缘因此完全落在屏幕可视区内。
    func contentRadius(for content: CGRect, in bounds: CGRect) -> CGFloat {
        guard isAdaptive else { return 0 }
        let radius = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        let margin = min(content.minX - bounds.minX, content.minY - bounds.minY)
        return max(0, radius - margin)
    }
}

enum TailingDisplayProfile: Equatable, Sendable {
    case tailing43
    case zeeho62
    case zeehoSEPlus
    case zeehoAE2

    var isZeeho: Bool { self != .tailing43 }

    /// CarPlay starts producing frames before the instrument reports its media dimensions.
    var preferredSize: InstrumentFrameSize {
        switch self {
        case .tailing43: return InstrumentFrameSize(width: 480, height: 272)
        case .zeeho62, .zeehoAE2: return InstrumentFrameSize(width: 1024, height: 480)
        case .zeehoSEPlus: return InstrumentFrameSize(width: 800, height: 480)
        }
    }

    func outputSize(for reported: InstrumentFrameSize) -> InstrumentFrameSize? {
        switch self {
        case .tailing43:
            return reported == preferredSize ? preferredSize : nil
        case .zeeho62:
            guard reported.width == 1024 else { return nil }
            if reported.height == 480 || reported.height == 488 { return preferredSize }
            // 春风 150AURA：仪表上报 1024×515，按 16 对齐后实际编码 1024×512。
            if reported.height == 512 || reported.height == 515 || reported.height == 516 {
                return InstrumentFrameSize(width: 1024, height: 512)
            }
            return nil
        case .zeehoAE2:
            guard (240...1920).contains(reported.width), (240...1080).contains(reported.height) else { return nil }
            return InstrumentFrameSize(width: reported.width & ~1, height: reported.height & ~1)
        case .zeehoSEPlus:
            // Use the PXC media dimensions verbatim. Bound pixel-buffer allocations and
            // require even dimensions for the encoder's 4:2:0 chroma format.
            guard (2...1920).contains(reported.width), (2...1080).contains(reported.height),
                  reported.width >= reported.height, reported.width.isMultiple(of: 2),
                  reported.height.isMultiple(of: 2) else { return nil }
            return reported
        }
    }
}
