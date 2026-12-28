import SwiftUI
import Network
import CoreMotion
import AVFoundation
import CoreMedia
import QuartzCore
import VideoToolbox
import UIKit

// Wire protocol (10 bytes, matches src/main.rs):
//   [0] type: 0=heartbeat, 1=gyro, 2=button
//   type 1: [1..5] f32 LE dx, [5..9] f32 LE dy
//   type 2: [1] u8 code (Windows VK, or 1=LMB, 2=RMB), [2] u8 down (1/0)

// Direct hardware H.264 decoder (VTDecompressionSession -> IOSurface CVPixelBuffer -> CALayer on 120Hz CADisplayLink).
// Bypasses AVSampleBufferDisplayLayer's media queue & CMTimebase for zero-freeze, VSync-locked smoothness.
final class ScreenReceiver: ObservableObject {
    private static let scaleModeKey = "ipadpad.video.scaleMode"
    @Published var enabled: Bool = true
    @Published var scaleMode: String = UserDefaults.standard.string(forKey: "ipadpad.video.scaleMode") ?? "fit" {
        didSet {
            UserDefaults.standard.set(scaleMode, forKey: Self.scaleModeKey)
            applyScaleMode()
        }
    }
    let displayLayer = CALayer()

    private var listener: NWListener?
    private var conn: NWConnection?
    private var rxBuf = Data()
    private var rxOffset = 0
    private var avccBuf = Data(capacity: 256 * 1024)
    private var sps: Data? = nil
    private var pps: Data? = nil
    private var formatDesc: CMVideoFormatDescription? = nil
    private var session: VTDecompressionSession? = nil
    private let queue = DispatchQueue(label: "ipadpad.video", qos: .userInteractive)
    private let port: NWEndpoint.Port = 45679

    private var displayLink: CADisplayLink?
    private let frameLock = NSLock()
    private var latestBuffer: CVPixelBuffer? = nil
    private var hasNewFrame = false

    init() {
        displayLayer.isOpaque = true
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.masksToBounds = true
        applyScaleMode()
        displayLink = CADisplayLink(target: self, selector: #selector(onVSync))
        if #available(iOS 15.0, *) {
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        }
        displayLink?.add(to: .main, forMode: .common)
    }

    @objc private func onVSync() {
        frameLock.lock()
        guard hasNewFrame, let pb = latestBuffer else {
            frameLock.unlock()
            return
        }
        hasNewFrame = false
        frameLock.unlock()

        if let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer.contents = surface
            CATransaction.commit()
        }
    }

    deinit {
        displayLink?.invalidate()
        invalidateSession()
    }

    private func invalidateSession() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
    }

    private func applyScaleMode() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch scaleMode {
        case "stretch": displayLayer.contentsGravity = .resize
        case "crop":    displayLayer.contentsGravity = .resizeAspectFill
        default:        displayLayer.contentsGravity = .resizeAspect
        }
        CATransaction.commit()
    }

    fileprivate func handleDecodedBuffer(_ pb: CVPixelBuffer) {
        frameLock.lock()
        latestBuffer = pb
        hasNewFrame = true
        frameLock.unlock()
    }

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        guard let l = try? NWListener(using: params, on: port) else { return }
        l.newConnectionHandler = { [weak self] newConn in
            guard let self else { return }
            self.conn?.cancel()
            self.conn = newConn
            self.rxBuf.removeAll(keepingCapacity: true)
            self.rxOffset = 0
            self.sps = nil
            self.pps = nil
            self.formatDesc = nil
            self.invalidateSession()
            self.frameLock.lock()
            self.latestBuffer = nil
            self.hasNewFrame = false
            self.frameLock.unlock()
            DispatchQueue.main.async {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.displayLayer.contents = nil
                CATransaction.commit()
            }
            newConn.start(queue: self.queue)
            self.receiveNext(on: newConn)
        }
        l.start(queue: queue)
        listener = l
    }

    private func receiveNext(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.rxBuf.append(data)
                self.drainNALs()
            }
            if isComplete || err != nil {
                self.invalidateSession()
                return
            }
            self.receiveNext(on: c)
        }
    }

    private func drainNALs() {
        while rxBuf.count - rxOffset >= 4 {
            let len = rxBuf.withUnsafeBytes { raw -> Int in
                let v = raw.loadUnaligned(fromByteOffset: rxOffset, as: UInt32.self)
                return Int(UInt32(littleEndian: v))
            }
            if len <= 0 || len > 8_000_000 {
                rxBuf.removeAll(keepingCapacity: true)
                rxOffset = 0
                return
            }
            if rxBuf.count - rxOffset < 4 + len { break }
            let start = rxOffset + 4
            let end = start + len
            let nal = rxBuf.subdata(in: start..<end)
            rxOffset = end
            if enabled {
                handleNAL(nal)
            }
        }
        if rxOffset == rxBuf.count {
            rxBuf.removeAll(keepingCapacity: true)
            rxOffset = 0
        } else if rxOffset > 65536 {
            rxBuf.removeSubrange(0..<rxOffset)
            rxOffset = 0
        }
    }

    private func handleNAL(_ nal: Data) {
        guard let first = nal.first else { return }
        let nalType = first & 0x1F
        switch nalType {
        case 7:
            if sps != nal {
                sps = nal
                rebuildFormatAndSession()
            }
        case 8:
            if pps != nal {
                pps = nal
                rebuildFormatAndSession()
            }
        case 1, 5:
            decodeSlice(nal)
        default:
            break
        }
    }

    private func rebuildFormatAndSession() {
        guard let sps, let pps else { return }
        var desc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw -> OSStatus in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let ptrs: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        guard status == noErr, let desc else { return }
        formatDesc = desc
        invalidateSession()

        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, _, _ in
                guard status == noErr, let pb = imageBuffer, let refCon else { return }
                let receiver = Unmanaged<ScreenReceiver>.fromOpaque(refCon).takeUnretainedValue()
                receiver.handleDecodedBuffer(pb)
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?
        let vtStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: pixelAttrs as CFDictionary,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &newSession
        )
        if vtStatus == noErr, let s = newSession {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
        }
    }

    private func decodeSlice(_ nal: Data) {
        guard let desc = formatDesc, let s = session else { return }
        avccBuf.removeAll(keepingCapacity: true)
        var beLen = UInt32(nal.count).bigEndian
        withUnsafeBytes(of: &beLen) { avccBuf.append(contentsOf: $0) }
        avccBuf.append(nal)

        let totalLen = avccBuf.count
        var blockBuf: CMBlockBuffer?
        let bStatus = avccBuf.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            var tmp: CMBlockBuffer?
            let s1 = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: totalLen,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: totalLen,
                flags: 0,
                blockBufferOut: &tmp
            )
            guard s1 == kCMBlockBufferNoErr, let blk = tmp else { return s1 }
            let s2 = CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blk, offsetIntoDestination: 0, dataLength: totalLen)
            blockBuf = blk
            return s2
        }
        guard bStatus == kCMBlockBufferNoErr, let block = blockBuf else { return }

        var sampleBuf: CMSampleBuffer?
        var sampleSize = totalLen
        let sStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        )
        guard sStatus == noErr, let sb = sampleBuf else { return }

        var flagsOut: VTDecodeInfoFlags = []
        VTDecompressionSessionDecodeFrame(
            s,
            sampleBuffer: sb,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: nil,
            infoFlagsOut: &flagsOut
        )
    }
}

struct H264VideoView: UIViewRepresentable {
    let layer: CALayer

    final class ContainerView: UIView {
        var displayLayer: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> ContainerView {
        let v = ContainerView()
        v.backgroundColor = .clear
        v.displayLayer = layer
        v.layer.addSublayer(layer)
        return v
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = uiView.bounds
        CATransaction.commit()
    }
}

final class PadServer: ObservableObject {
    @Published var connected = false
    @Published var gyroEnabled = true
    @Published var sensitivity: Double = 14.0
    @Published var touchSensitivity: Double = 1.6
    @Published var wheelSensitivity: Double = 1.8
    @Published var updateTag: String? = nil
    @Published var updateURL: URL? = nil

    private var listener: NWListener?
    private var conn: NWConnection?
    private let queue = DispatchQueue(label: "ipadpad.net", qos: .userInteractive)
    private let gyroQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "ipadpad.gyro"
        q.qualityOfService = .userInteractive
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let motion = CMMotionManager()
    private let port: NWEndpoint.Port = 45678
    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/zh6xk/ipad-pad/releases/latest")!

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6.0"
    }

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
        }
        guard let l = try? NWListener(using: params, on: port) else { return }
        l.newConnectionHandler = { [weak self] newConn in
            guard let self else { return }
            self.conn?.stateUpdateHandler = nil
            self.conn?.cancel()
            self.conn = newConn
            newConn.stateUpdateHandler = { [weak self, weak newConn] state in
                guard let self, let newConn else { return }
                let isReady = (state == .ready)
                DispatchQueue.main.async {
                    guard self.conn === newConn else { return }
                    if self.connected != isReady {
                        self.connected = isReady
                    }
                }
            }
            newConn.start(queue: self.queue)
        }
        l.start(queue: queue)
        listener = l
        startGyro()
    }

    private func startGyro() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 120.0
        motion.startDeviceMotionUpdates(to: gyroQueue) { [weak self] data, _ in
            guard let self, self.gyroEnabled, self.connected, let r = data?.rotationRate else { return }
            let dx = Float(-r.x * self.sensitivity)
            let dy = Float(r.y * self.sensitivity)
            if abs(dx) < 0.05 && abs(dy) < 0.05 { return }
            self.sendGyro(dx: dx, dy: dy)
        }
    }

    func sendButton(code: UInt8, down: Bool) {
        var bytes = [UInt8](repeating: 0, count: 10)
        bytes[0] = 2
        bytes[1] = code
        bytes[2] = down ? 1 : 0
        send(bytes)
    }

    func sendAimDelta(dx: Float, dy: Float) {
        if abs(dx) < 0.05 && abs(dy) < 0.05 { return }
        // Guard against any sudden multi-touch jump spike.
        guard abs(dx) < 110 && abs(dy) < 110 else { return }
        sendGyro(dx: dx, dy: dy)
    }

    func checkForUpdate() {
        var req = URLRequest(url: Self.latestReleaseAPI)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let html = json["html_url"] as? String,
                  let url = URL(string: html) else { return }
            let clean = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            if clean.compare(self.currentVersion, options: .numeric) == .orderedDescending {
                DispatchQueue.main.async {
                    self.updateTag = tag
                    self.updateURL = url
                }
            }
        }.resume()
    }

    private func sendGyro(dx: Float, dy: Float) {
        var bytes = [UInt8](repeating: 0, count: 10)
        bytes[0] = 1
        var x = dx.bitPattern.littleEndian
        var y = dy.bitPattern.littleEndian
        withUnsafeBytes(of: &x) { bytes.replaceSubrange(1..<5, with: $0) }
        withUnsafeBytes(of: &y) { bytes.replaceSubrange(5..<9, with: $0) }
        send(bytes)
    }

    private func send(_ bytes: [UInt8]) {
        guard let c = conn, connected else { return }
        c.send(content: Data(bytes), completion: .idempotent)
    }
}

struct KeyOption: Identifiable, Hashable {
    let code: UInt8
    let name: String
    var id: UInt8 { code }
}

enum KeyBindings {
    static let all: [KeyOption] = {
        var list: [KeyOption] = [
            .init(code: 1, name: "LMB (Fire)"),
            .init(code: 2, name: "RMB (ADS)"),
            .init(code: 0x09, name: "Tab"),
            .init(code: 0x20, name: "Space"),
            .init(code: 0x10, name: "Shift"),
            .init(code: 0x11, name: "Ctrl"),
            .init(code: 0x12, name: "Alt"),
            .init(code: 0xC0, name: "` / ~ (Tilde)"),
            .init(code: 0x1B, name: "Esc"),
        ]
        for v: UInt8 in 0x41...0x5A {
            list.append(.init(code: v, name: String(UnicodeScalar(v))))
        }
        for v: UInt8 in 0x30...0x39 {
            list.append(.init(code: v, name: String(UnicodeScalar(v))))
        }
        return list
    }()

    static func shortName(for code: UInt8) -> String {
        let n = all.first(where: { $0.code == code })?.name ?? "\(code)"
        if n.starts(with: "LMB") { return "LMB" }
        if n.starts(with: "RMB") { return "RMB" }
        if n.starts(with: "`") { return "~" }
        return n
    }
}

struct PadButtonConfig: Identifiable, Codable {
    let id: String
    let label: String
    var icon: String
    var code: UInt8
    var x: Double
    var y: Double
    var size: Double
}

struct AnalogConfig: Codable {
    var x: Double = 0.16
    var y: Double = 0.68
    var radius: Double = 78
    var sprintSensitivity: Double = 35
    var lockSize: Double = 30
    var lockDistance: Double = 135
}

// Hold-to-open radial wheel (sends key DOWN on touch, mouse delta while dragging, key UP on release)
struct WheelConfig: Codable {
    var x: Double
    var y: Double
    var size: Double
    var code: UInt8
}

struct PadLayout: Codable {
    var buttons: [PadButtonConfig] = DefaultLayout.pubg
    var analog: AnalogConfig = AnalogConfig()
    var utility: WheelConfig = WheelConfig(x: 0.69, y: 0.88, size: 60, code: 0x47) // 'G' hold (PUBG throwables wheel)
    var heal: WheelConfig = WheelConfig(x: 0.19, y: 0.89, size: 58, code: 0xC0)    // '~' hold (PUBG meds wheel)

    init() {}

    // Backward-compatible decoder so future updates never wipe saved user layouts.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawButtons = try c.decodeIfPresent([PadButtonConfig].self, forKey: .buttons) ?? DefaultLayout.pubg
        // Remove legacy tap-only "heal" button when upgrading to Hold Heal Wheel
        self.buttons = rawButtons.filter { $0.id != "heal" }
        self.analog = try c.decodeIfPresent(AnalogConfig.self, forKey: .analog) ?? AnalogConfig()
        self.utility = try c.decodeIfPresent(WheelConfig.self, forKey: .utility) ?? WheelConfig(x: 0.69, y: 0.88, size: 60, code: 0x47)
        self.heal = try c.decodeIfPresent(WheelConfig.self, forKey: .heal) ?? WheelConfig(x: 0.19, y: 0.89, size: 58, code: 0xC0)
        applyMigrationsAndIcons()
    }

    mutating func applyMigrationsAndIcons() {
        let iconMap = Dictionary(uniqueKeysWithValues: DefaultLayout.pubg.map { ($0.id, $0.icon) })
        for i in buttons.indices {
            if let freshIcon = iconMap[buttons[i].id] {
                buttons[i].icon = freshIcon
            }
            // Fix old default bug: Tas used 'B' (0x42 = fire mode) instead of 'Tab' (0x09)
            if buttons[i].id == "bag" && buttons[i].code == 0x42 {
                buttons[i].code = 0x09
            }
        }
    }

    mutating func resetKeybindsOnly() {
        let defaultCodes = Dictionary(uniqueKeysWithValues: DefaultLayout.pubg.map { ($0.id, $0.code) })
        for i in buttons.indices {
            if let code = defaultCodes[buttons[i].id] {
                buttons[i].code = code
            }
        }
        utility.code = 0x47 // 'G' hold
        heal.code = 0xC0    // '~' hold
    }
}

enum DefaultLayout {
    static let pubg: [PadButtonConfig] = [
        .init(id: "fire_l", label: "Fire L", icon: "flame.fill",             code: 1,    x: 0.08, y: 0.28, size: 78),
        .init(id: "peek_l", label: "Peek L", icon: "arrow.turn.up.left",     code: 0x51, x: 0.16, y: 0.41, size: 58),
        .init(id: "peek_r", label: "Peek R", icon: "arrow.turn.up.right",    code: 0x45, x: 0.24, y: 0.41, size: 58),
        .init(id: "bag",    label: "Tas",    icon: "backpack.fill",          code: 0x09, x: 0.08, y: 0.89, size: 58),
        .init(id: "wep1",   label: "Senj 1", icon: "1.square.fill",          code: 0x31, x: 0.44, y: 0.89, size: 54),
        .init(id: "wep2",   label: "Senj 2", icon: "2.square.fill",          code: 0x32, x: 0.56, y: 0.89, size: 54),
        .init(id: "map",    label: "Map",    icon: "map.fill",               code: 0x4D, x: 0.92, y: 0.15, size: 54),
        .init(id: "use",    label: "Loot",   icon: "hand.tap.fill",          code: 0x46, x: 0.72, y: 0.40, size: 58),
        .init(id: "reload", label: "Reload", icon: "arrow.clockwise",        code: 0x52, x: 0.79, y: 0.86, size: 58),
        .init(id: "fire_r", label: "Fire R", icon: "flame.fill",             code: 1,    x: 0.83, y: 0.65, size: 108),
        .init(id: "ads",    label: "Scope",  icon: "scope",                  code: 2,    x: 0.92, y: 0.43, size: 78),
        .init(id: "jump",   label: "Lompat", icon: "arrow.up",               code: 0x20, x: 0.93, y: 0.72, size: 64),
        .init(id: "crouch", label: "Jongkok",icon: "arrow.down",             code: 0x43, x: 0.88, y: 0.88, size: 58),
        .init(id: "prone",  label: "Tiarap", icon: "arrow.down.to.line",     code: 0x5A, x: 0.73, y: 0.66, size: 54),
    ]
}

// Left analog stick with adjustable sprint sensitivity & pull-up Sprint Lock
struct AnalogStickView: View {
    @Binding var cfg: AnalogConfig
    let editMode: Bool
    let isSelected: Bool
    let geoSize: CGSize
    let onKey: (UInt8, Bool) -> Void
    let onSelect: () -> Void
    let onSave: () -> Void

    @State private var offset: CGSize = .zero
    @State private var isDragging = false
    @State private var sprintLocked = false
    @State private var overLock = false
    @State private var held: Set<UInt8> = []

    private var uiScale: CGFloat { geoSize.height < 520 ? 0.68 : 1.0 }
    private var effRadius: CGFloat { CGFloat(cfg.radius) * uiScale }
    private var effLockSize: CGFloat { CGFloat(cfg.lockSize) * uiScale }
    private var effLockDist: CGFloat { CGFloat(cfg.lockDistance) * uiScale }
    private var knobRadius: CGFloat { effRadius * 0.38 }

    private var sprintThreshold: CGFloat {
        let clamped = max(0, min(100, cfg.sprintSensitivity)) / 100.0
        return CGFloat(0.95 - clamped * 0.75)
    }

    private func setKey(_ vk: UInt8, _ want: Bool) {
        if want && !held.contains(vk) {
            held.insert(vk)
            onKey(vk, true)
        } else if !want && held.contains(vk) {
            held.remove(vk)
            onKey(vk, false)
        }
    }

    private func applyDirection(dx: CGFloat, dy: CGFloat) {
        let r = max(1, effRadius)
        let nx = dx / r
        let ny = dy / r
        let dead: CGFloat = 0.20
        setKey(0x57, ny < -dead || sprintLocked)
        setKey(0x53, !sprintLocked && ny > dead)
        setKey(0x41, nx < -dead)
        setKey(0x44, nx > dead)
        setKey(0x10, sprintLocked || (ny < -sprintThreshold))
    }

    private func releaseStick() {
        isDragging = false
        if sprintLocked {
            offset = CGSize(width: 0, height: -effRadius * 0.8)
            setKey(0x57, true)
            setKey(0x10, true)
            setKey(0x41, false)
            setKey(0x44, false)
            setKey(0x53, false)
        } else {
            for vk in held { onKey(vk, false) }
            held.removeAll()
            offset = .zero
        }
        overLock = false
    }

    private var stickGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { val in
                if editMode {
                    onSelect()
                    cfg.x = min(0.92, max(0.08, val.location.x / geoSize.width))
                    cfg.y = min(0.92, max(0.14, val.location.y / geoSize.height))
                    return
                }
                isDragging = true
                let dx = val.translation.width
                let dy = val.translation.height
                let dist = hypot(dx, dy)
                let lockDist = effLockDist
                let inLockZone = (dy < -(lockDist - effLockSize)) && (abs(dx) < effLockSize * 1.45)
                overLock = inLockZone

                if inLockZone {
                    sprintLocked = true
                } else if dy > 25 && sprintLocked {
                    sprintLocked = false
                }

                let clamped = min(dist, effRadius)
                let angle = atan2(dy, dx)
                let ox = cos(angle) * clamped
                let oy = sin(angle) * clamped
                applyDirection(dx: ox, dy: oy)
                offset = CGSize(width: ox, height: oy)
            }
            .onEnded { _ in
                if editMode { onSave() } else { releaseStick() }
            }
    }

    var body: some View {
        let r = effRadius
        let lockR = effLockSize
        let showLock = editMode || isDragging || sprintLocked

        ZStack {
            if showLock {
                ZStack {
                    Circle()
                        .fill((sprintLocked || overLock) ? Color.orange.opacity(0.85) : Color.black.opacity(0.55))
                        .frame(width: lockR * 2, height: lockR * 2)
                        .overlay(
                            Circle().stroke(
                                (sprintLocked || overLock) ? Color.yellow : Color.white.opacity(0.55),
                                lineWidth: editMode && isSelected ? 2.5 : 1.5
                            )
                        )
                    Image(systemName: sprintLocked ? "lock.fill" : "figure.run")
                        .font(.system(size: max(12, lockR * 0.72), weight: .bold))
                        .foregroundColor(.white)
                }
                .offset(y: -effLockDist)
                .onTapGesture {
                    if !editMode && sprintLocked {
                        sprintLocked = false
                        releaseStick()
                    }
                }
            }

            Circle()
                .fill(Color.black.opacity(0.32))
                .frame(width: r * 2, height: r * 2)
                .overlay(
                    Circle().stroke(
                        editMode && isSelected ? Color.orange : Color.white.opacity(0.30),
                        lineWidth: editMode && isSelected ? 3 : 1.8
                    )
                )

            Circle()
                .fill(sprintLocked ? Color.orange.opacity(0.60) : Color.white.opacity(0.28))
                .frame(width: knobRadius * 2, height: knobRadius * 2)
                .overlay(Circle().stroke(Color.white.opacity(0.75), lineWidth: 1.8))
                .offset(offset)
        }
        .transaction { $0.animation = nil }
        .contentShape(Circle().inset(by: -12))
        .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
        .gesture(stickGesture)
    }
}

// Generic PUBG PC Hold-to-Open Wheel (Utility / Grenades AND Obat / Meds):
// Touch DOWN -> holds key to open PUBG's own radial wheel.
// Drag finger -> sends smooth mouse delta so cursor rotates around PUBG's wheel center.
// Release -> releases key to select/equip the highlighted item.
struct HoldWheelButtonView: View {
    @Binding var cfg: WheelConfig
    let icon: String
    let label: String
    let accent: Color
    let wheelSensitivity: Double
    let editMode: Bool
    let isSelected: Bool
    let geoSize: CGSize
    let onKey: (UInt8, Bool) -> Void
    let onMouseDelta: (Float, Float) -> Void
    let onSelect: () -> Void
    let onSave: () -> Void

    @State private var isHolding = false
    @State private var lastTranslation: CGSize = .zero

    private var uiScale: CGFloat { geoSize.height < 520 ? 0.68 : 1.0 }
    private var effSize: CGFloat { CGFloat(cfg.size) * uiScale }

    private var holdGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { val in
                if editMode {
                    onSelect()
                    cfg.x = min(0.95, max(0.05, val.location.x / geoSize.width))
                    cfg.y = min(0.94, max(0.14, val.location.y / geoSize.height))
                    return
                }
                if !isHolding {
                    onKey(cfg.code, true)
                    isHolding = true
                    lastTranslation = val.translation
                    return
                }
                let dx = Float((val.translation.width - lastTranslation.width) * wheelSensitivity)
                let dy = Float((val.translation.height - lastTranslation.height) * wheelSensitivity)
                lastTranslation = val.translation
                onMouseDelta(dx, dy)
            }
            .onEnded { _ in
                if editMode {
                    onSave()
                } else if isHolding {
                    onKey(cfg.code, false)
                    isHolding = false
                    lastTranslation = .zero
                }
            }
    }

    var body: some View {
        let s = effSize
        VStack(spacing: 1) {
            Image(systemName: icon)
                .font(.system(size: max(14, s * 0.40), weight: .semibold))
                .foregroundColor(.white)
            Text(editMode ? KeyBindings.shortName(for: cfg.code) : label)
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(editMode ? .yellow : .white.opacity(0.85))
        }
        .frame(width: s, height: s)
        .background(Circle().fill(isHolding ? accent.opacity(0.75) : Color.black.opacity(0.45)))
        .overlay(
            Circle().stroke(
                editMode && isSelected ? Color.orange : (isHolding ? Color.white : Color.white.opacity(0.45)),
                lineWidth: isSelected ? 3 : (isHolding ? 2.4 : 1.5)
            )
        )
        .transaction { $0.animation = nil }
        .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
        .gesture(holdGesture)
    }
}

// Direct UIKit touch handler: fires touchesBegan on the exact hardware touch-down frame
// (zero SwiftUI gesture arbitration / delay, full multi-touch alongside analog & aim).
struct RawTouchButtonOverlay: UIViewRepresentable {
    let onTouch: (Bool) -> Void

    final class TouchView: UIView {
        var onTouch: ((Bool) -> Void)?
        private var activeTouches = Set<UITouch>()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            isExclusiveTouch = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { fatalError() }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            let wasEmpty = activeTouches.isEmpty
            activeTouches.formUnion(touches)
            if wasEmpty && !activeTouches.isEmpty {
                onTouch?(true)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.subtract(touches)
            if activeTouches.isEmpty {
                onTouch?(false)
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.subtract(touches)
            if activeTouches.isEmpty {
                onTouch?(false)
            }
        }
    }

    func makeUIView(context: Context) -> TouchView {
        let v = TouchView()
        v.onTouch = onTouch
        return v
    }

    func updateUIView(_ uiView: TouchView, context: Context) {
        uiView.onTouch = onTouch
    }
}

struct TouchButtonView: View {
    let cfg: PadButtonConfig
    let editMode: Bool
    let isSelected: Bool
    var isActive: Bool = false
    let geoSize: CGSize
    let onPress: (Bool) -> Void
    let onSelect: () -> Void
    let onMove: (CGPoint) -> Void

    @State private var isDown = false

    private var fillColor: Color {
        if editMode {
            return isSelected ? Color.orange.opacity(0.55) : Color.white.opacity(0.18)
        }
        if isDown { return Color.yellow.opacity(0.68) }
        return isActive ? Color.orange.opacity(0.45) : Color.black.opacity(0.42)
    }

    private var strokeColor: Color {
        if editMode {
            return isSelected ? Color.orange : Color.white.opacity(0.55)
        }
        if isDown { return Color.yellow }
        return isActive ? Color.yellow : Color.white.opacity(0.42)
    }

    private var editDragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                onSelect()
                onMove(value.location)
            }
    }

    var body: some View {
        let uiScale: CGFloat = geoSize.height < 520 ? 0.68 : 1.0
        let effSize: CGFloat = CGFloat(cfg.size) * uiScale
        let iconSize: CGFloat = max(14, effSize * 0.40)
        ZStack {
            VStack(spacing: 1) {
                Image(systemName: cfg.icon)
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundColor(.white)
                if editMode {
                    Text(KeyBindings.shortName(for: cfg.code))
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.yellow)
                }
            }
            .frame(width: effSize, height: effSize)
            .background(Circle().fill(fillColor))
            .overlay(Circle().stroke(strokeColor, lineWidth: isSelected ? 3 : 1.4))
            .allowsHitTesting(false)

            if !editMode {
                RawTouchButtonOverlay { down in
                    onPress(down)
                    isDown = down
                }
                .frame(width: effSize, height: effSize)
                .clipShape(Circle())
            }
        }
        .contentShape(Circle())
        .transaction { $0.animation = nil }
        .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
        .gesture(editMode ? editDragGesture : nil)
    }
}

struct EditBarView: View {
    @Binding var layout: PadLayout
    let selectedId: String
    let onSave: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if selectedId == "ANALOG" {
                Text("Analog").font(.system(size: 12, weight: .bold)).foregroundColor(.orange)
                Text("Size").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                Slider(value: $layout.analog.radius, in: 50...130).frame(width: 80)
                    .onChange(of: layout.analog.radius) { _ in onSave() }
                Text("Lock").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                Slider(value: $layout.analog.lockSize, in: 20...52).frame(width: 70)
                    .onChange(of: layout.analog.lockSize) { _ in onSave() }
                Text("Dist").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                Slider(value: $layout.analog.lockDistance, in: 85...220).frame(width: 80)
                    .onChange(of: layout.analog.lockDistance) { _ in onSave() }
                Text("Sprint \(Int(layout.analog.sprintSensitivity))%")
                    .font(.system(size: 11)).foregroundColor(.yellow)
                Slider(value: $layout.analog.sprintSensitivity, in: 0...100).frame(width: 80)
                    .onChange(of: layout.analog.sprintSensitivity) { _ in onSave() }
            } else if selectedId == "UTILITY" {
                Text("Utility (Hold)").font(.system(size: 12, weight: .bold)).foregroundColor(.orange)
                Picker("Bind", selection: $layout.utility.code) {
                    ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                }.pickerStyle(.menu).tint(.yellow).onChange(of: layout.utility.code) { _ in onSave() }
                Text("Size").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                Slider(value: $layout.utility.size, in: 44...100).frame(width: 100)
                    .onChange(of: layout.utility.size) { _ in onSave() }
            } else if selectedId == "HEAL" {
                Text("Obat (Hold)").font(.system(size: 12, weight: .bold)).foregroundColor(.green)
                Picker("Bind", selection: $layout.heal.code) {
                    ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                }.pickerStyle(.menu).tint(.yellow).onChange(of: layout.heal.code) { _ in onSave() }
                Text("Size").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                Slider(value: $layout.heal.size, in: 44...100).frame(width: 100)
                    .onChange(of: layout.heal.size) { _ in onSave() }
            } else if let idx = layout.buttons.firstIndex(where: { $0.id == selectedId }) {
                Image(systemName: layout.buttons[idx].icon).foregroundColor(.orange)
                Text(layout.buttons[idx].label)
                    .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                Picker("Bind", selection: $layout.buttons[idx].code) {
                    ForEach(KeyBindings.all) { opt in
                        Text(opt.name).tag(opt.code)
                    }
                }
                .pickerStyle(.menu).tint(.yellow)
                .onChange(of: layout.buttons[idx].code) { _ in onSave() }
                Text("Size").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                Slider(value: $layout.buttons[idx].size, in: 42...140).frame(width: 100)
                    .onChange(of: layout.buttons[idx].size) { _ in onSave() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Capsule().fill(Color.black.opacity(0.86)))
        .overlay(Capsule().stroke(Color.orange.opacity(0.8), lineWidth: 1.5))
    }
}

struct SettingsSheetView: View {
    @ObservedObject var server: PadServer
    @ObservedObject var video: ScreenReceiver
    @Binding var layout: PadLayout
    let onSave: () -> Void
    let onReset: () -> Void
    @State private var backupNote: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section("Layar PC") {
                    Toggle("Tampilkan Layar PC (Mirror)", isOn: $video.enabled)
                    Picker("Mode Layar", selection: $video.scaleMode) {
                        Text("Fit (Utuh, Tanpa Terpotong)").tag("fit")
                        Text("Stretch (Full Layar)").tag("stretch")
                        Text("Crop (Fill)").tag("crop")
                    }
                    .pickerStyle(.menu)
                }

                Section("Gyro, Aim & Wheel") {
                    Toggle("Aktifkan Gyro", isOn: $server.gyroEnabled)
                    VStack(alignment: .leading) {
                        Text("Sensitivitas Gyro: \(Int(server.sensitivity))")
                        Slider(value: $server.sensitivity, in: 2...40)
                    }
                    VStack(alignment: .leading) {
                        Text("Sensitivitas Geser Layar: \(String(format: "%.1f", server.touchSensitivity))")
                        Slider(value: $server.touchSensitivity, in: 0.4...4.0)
                    }
                    VStack(alignment: .leading) {
                        Text("Sensitivitas Putar Wheel (Utility/Obat): \(String(format: "%.1f", server.wheelSensitivity))")
                        Slider(value: $server.wheelSensitivity, in: 0.6...4.0)
                    }
                }

                Section("Wheel Hold (PUBG PC)") {
                    Picker("Tombol Utility Wheel (Tahan)", selection: $layout.utility.code) {
                        ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                    }.onChange(of: layout.utility.code) { _ in onSave() }
                    Picker("Tombol Obat Wheel (Tahan)", selection: $layout.heal.code) {
                        ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                    }.onChange(of: layout.heal.code) { _ in onSave() }
                }

                Section("Simpan & Cadangkan Layout") {
                    Text("Layout otomatis tersimpan di penyimpanan perangkat & file dokumen.")
                        .font(.footnote).foregroundColor(.secondary)
                    Button("Salin Backup Layout (Copy JSON)") {
                        if let d = try? JSONEncoder().encode(layout),
                           let str = String(data: d, encoding: .utf8) {
                            UIPasteboard.general.string = str
                            backupNote = "Backup disalin ke clipboard."
                        }
                    }
                    Button("Pulihkan Layout dari Clipboard (Paste JSON)") {
                        if let str = UIPasteboard.general.string,
                           let d = str.data(using: .utf8),
                           let restored = try? JSONDecoder().decode(PadLayout.self, from: d) {
                            layout = restored
                            onSave()
                            backupNote = "Layout berhasil dipulihkan!"
                        } else {
                            backupNote = "Clipboard tidak berisi backup layout valid."
                        }
                    }
                    if let note = backupNote {
                        Text(note).font(.caption).foregroundColor(.orange)
                    }
                }

                Section("Keybind Semua Tombol") {
                    ForEach(layout.buttons.indices, id: \.self) { idx in
                        HStack {
                            Image(systemName: layout.buttons[idx].icon).frame(width: 24)
                            Text(layout.buttons[idx].label)
                            Spacer()
                            Picker("", selection: $layout.buttons[idx].code) {
                                ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                            }
                            .pickerStyle(.menu)
                            .onChange(of: layout.buttons[idx].code) { _ in onSave() }
                        }
                    }
                    Button("Reset Keybind ke Default PUBG PC (Posisi Tetap)") {
                        layout.resetKeybindsOnly()
                        onSave()
                        backupNote = "Keybind dikembalikan ke default (Tas=Tab, Utility=G, Obat=~)."
                    }
                }

                Section {
                    Button("Reset Semua Layout & Posisi", role: .destructive) {
                        onReset()
                    }
                }
            }
            .navigationTitle("Pengaturan iPadPad v\(server.currentVersion)")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Selesai") { dismiss() }
                }
            }
        }
    }
}

struct TopBarView: View {
    @ObservedObject var server: PadServer
    @Binding var editMode: Bool
    @Binding var showSettings: Bool
    let onSave: () -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(server.connected ? Color.green : Color.red)
                .frame(width: 10, height: 10)
            Text(server.connected ? "USB" : "Waiting...")
                .foregroundColor(.white.opacity(0.9))
                .font(.system(size: 12, weight: .semibold))

            Toggle("Gyro", isOn: $server.gyroEnabled)
                .labelsHidden()
            Text("Gyro")
                .foregroundColor(.white.opacity(0.85))
                .font(.system(size: 12))

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .controlSize(.small)

            Button(editMode ? "Done" : "Edit") {
                editMode.toggle()
                if !editMode { onSave() }
            }
            .buttonStyle(.borderedProminent)
            .tint(editMode ? .orange : .blue)
            .controlSize(.small)

            if editMode {
                Button("Reset", action: onReset)
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.black.opacity(0.55)))
    }
}

struct ContentView: View {
    @StateObject private var server = PadServer()
    @StateObject private var video = ScreenReceiver()
    @State private var layout: PadLayout = Self.loadLayout()
    @State private var editMode = false
    @State private var showSettings = false
    @State private var selectedId: String? = nil
    @State private var activeWeaponId: String? = nil
    @State private var heldWeaponKey: [String: UInt8] = [:]
    @State private var lastAimTranslation: CGSize? = nil
    private static let layoutKey = "ipadpad.layout.v3"

    private static var layoutFileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ipadpad-layout.json")
    }

    // Use translation relative to drag start + spike guard so multi-touch never snaps camera 180°.
    private var touchAimGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !editMode else { return }
                if let prev = lastAimTranslation {
                    let rawDx = value.translation.width - prev.width
                    let rawDy = value.translation.height - prev.height
                    if abs(rawDx) < 90 && abs(rawDy) < 90 {
                        let dx = Float(rawDx * server.touchSensitivity)
                        let dy = Float(rawDy * server.touchSensitivity)
                        server.sendAimDelta(dx: dx, dy: dy)
                    }
                }
                lastAimTranslation = value.translation
            }
            .onEnded { _ in
                lastAimTranslation = nil
            }
    }

    var body: some View {
        ZStack {
            Color(white: 0.08).ignoresSafeArea()

            if video.enabled {
                H264VideoView(layer: video.displayLayer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .ignoresSafeArea()
            }

            GeometryReader { geo in
                ZStack {
                    Color.clear
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .gesture(touchAimGesture)

                    AnalogStickView(
                        cfg: $layout.analog,
                        editMode: editMode,
                        isSelected: selectedId == "ANALOG",
                        geoSize: geo.size,
                        onKey: { vk, down in server.sendButton(code: vk, down: down) },
                        onSelect: { selectedId = "ANALOG" },
                        onSave: { Self.saveLayout(layout) }
                    )

                    // Hold-to-open Utility/Throwable wheel (default G hold + drag rotates mouse)
                    HoldWheelButtonView(
                        cfg: $layout.utility,
                        icon: "flame.circle.fill",
                        label: "UTIL",
                        accent: .orange,
                        wheelSensitivity: server.wheelSensitivity,
                        editMode: editMode,
                        isSelected: selectedId == "UTILITY",
                        geoSize: geo.size,
                        onKey: { code, down in server.sendButton(code: code, down: down) },
                        onMouseDelta: { dx, dy in server.sendAimDelta(dx: dx, dy: dy) },
                        onSelect: { selectedId = "UTILITY" },
                        onSave: { Self.saveLayout(layout) }
                    )

                    // Hold-to-open Heal/Meds wheel (default ~ hold + drag rotates mouse)
                    HoldWheelButtonView(
                        cfg: $layout.heal,
                        icon: "cross.case.fill",
                        label: "OBAT",
                        accent: .green,
                        wheelSensitivity: server.wheelSensitivity,
                        editMode: editMode,
                        isSelected: selectedId == "HEAL",
                        geoSize: geo.size,
                        onKey: { code, down in server.sendButton(code: code, down: down) },
                        onMouseDelta: { dx, dy in server.sendAimDelta(dx: dx, dy: dy) },
                        onSelect: { selectedId = "HEAL" },
                        onSave: { Self.saveLayout(layout) }
                    )

                    ForEach(layout.buttons.indices, id: \.self) { idx in
                        let id = layout.buttons[idx].id
                        let isWeaponSlot = (id == "wep1" || id == "wep2")
                        TouchButtonView(
                            cfg: layout.buttons[idx],
                            editMode: editMode,
                            isSelected: selectedId == id,
                            isActive: isWeaponSlot && activeWeaponId == id,
                            geoSize: geo.size,
                            onPress: { down in
                                let defaultCode = layout.buttons[idx].code
                                if isWeaponSlot {
                                    if down {
                                        // Tap active weapon slot again -> send 'X' (0x58) to holster/unarmed; otherwise draw slot.
                                        let codeToSend: UInt8
                                        if activeWeaponId == id {
                                            codeToSend = 0x58 // 'X' = holster/hands in PUBG PC
                                            activeWeaponId = nil
                                        } else {
                                            codeToSend = defaultCode
                                            activeWeaponId = id
                                        }
                                        heldWeaponKey[id] = codeToSend
                                        server.sendButton(code: codeToSend, down: true)
                                    } else {
                                        let upCode = heldWeaponKey.removeValue(forKey: id) ?? defaultCode
                                        server.sendButton(code: upCode, down: false)
                                    }
                                } else {
                                    server.sendButton(code: defaultCode, down: down)
                                }
                            },
                            onSelect: { selectedId = id },
                            onMove: { loc in
                                layout.buttons[idx].x = min(0.96, max(0.04, loc.x / geo.size.width))
                                layout.buttons[idx].y = min(0.94, max(0.11, loc.y / geo.size.height))
                            }
                        )
                    }

                    TopBarView(
                        server: server,
                        editMode: $editMode,
                        showSettings: $showSettings,
                        onSave: { Self.saveLayout(layout) },
                        onReset: {
                            layout = PadLayout()
                            selectedId = nil
                            Self.saveLayout(layout)
                        }
                    )
                    .position(x: geo.size.width / 2, y: 28)

                    if editMode, let sid = selectedId {
                        ScrollView(.horizontal, showsIndicators: false) {
                            EditBarView(layout: $layout, selectedId: sid, onSave: { Self.saveLayout(layout) })
                        }
                        .frame(maxWidth: geo.size.width - 24)
                        .position(x: geo.size.width / 2, y: 74)
                    }

                    if let tag = server.updateTag, let url = server.updateURL {
                        HStack(spacing: 10) {
                            Text("Update \(tag) tersedia")
                                .font(.system(size: 12, weight: .semibold)).foregroundColor(.black)
                            Link("Download", destination: url)
                                .font(.system(size: 12, weight: .bold)).foregroundColor(.blue)
                            Button("×") { server.updateTag = nil }
                                .foregroundColor(.black.opacity(0.7))
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.yellow))
                        .position(x: geo.size.width / 2, y: editMode ? 122 : 70)
                    }
                }
            }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showSettings) {
            SettingsSheetView(
                server: server,
                video: video,
                layout: $layout,
                onSave: { Self.saveLayout(layout) },
                onReset: {
                    layout = PadLayout()
                    selectedId = nil
                    Self.saveLayout(layout)
                }
            )
        }
        .onAppear {
            server.start()
            video.start()
            server.checkForUpdate()
        }
    }

    static func loadLayout() -> PadLayout {
        if let d = UserDefaults.standard.data(forKey: layoutKey),
           let l = try? JSONDecoder().decode(PadLayout.self, from: d) {
            return l
        }
        if let url = layoutFileURL,
           let d = try? Data(contentsOf: url),
           let l = try? JSONDecoder().decode(PadLayout.self, from: d) {
            UserDefaults.standard.set(d, forKey: layoutKey)
            return l
        }
        return PadLayout()
    }

    static func saveLayout(_ l: PadLayout) {
        if let d = try? JSONEncoder().encode(l) {
            UserDefaults.standard.set(d, forKey: layoutKey)
            if let url = layoutFileURL {
                try? d.write(to: url, options: .atomic)
            }
        }
    }
}

@main
struct iPadPadApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
