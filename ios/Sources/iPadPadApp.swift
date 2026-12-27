import SwiftUI
import Network
import CoreMotion
import AVFoundation
import CoreMedia
import QuartzCore

// Wire protocol (10 bytes, matches src/main.rs):
//   [0] type: 0=heartbeat, 1=gyro, 2=button
//   type 1: [1..5] f32 LE dx, [5..9] f32 LE dy
//   type 2: [1] u8 code (Windows VK, or 1=LMB, 2=RMB), [2] u8 down (1/0)

// Receives raw H.264 NAL units ([u32 LE len][nal bytes]) over USB port 45679
// and feeds them directly into Apple VideoToolbox via AVSampleBufferDisplayLayer.
final class ScreenReceiver: ObservableObject {
    private static let scaleModeKey = "ipadpad.video.scaleMode"
    @Published var enabled: Bool = true
    @Published var scaleMode: String = UserDefaults.standard.string(forKey: "ipadpad.video.scaleMode") ?? "fit" { // "fit", "stretch", "crop"
        didSet {
            UserDefaults.standard.set(scaleMode, forKey: Self.scaleModeKey)
            applyScaleMode()
        }
    }
    let displayLayer = AVSampleBufferDisplayLayer()

    private var listener: NWListener?
    private var conn: NWConnection?
    private var rxBuf = Data()
    private var rxOffset = 0
    private var sps: Data? = nil
    private var pps: Data? = nil
    private var formatDesc: CMVideoFormatDescription? = nil
    private let queue = DispatchQueue(label: "ipadpad.video", qos: .userInteractive)
    private let port: NWEndpoint.Port = 45679
    private var displayLink: CADisplayLink?

    init() {
        applyScaleMode()
        displayLink = CADisplayLink(target: self, selector: #selector(onVSync))
        if #available(iOS 15.0, *) {
            // Hint ProMotion to stay at 120Hz instead of idling down to 60Hz.
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        }
        displayLink?.add(to: .main, forMode: .common)
    }

    @objc private func onVSync() {}

    deinit {
        displayLink?.invalidate()
    }

    private func applyScaleMode() {
        switch scaleMode {
        case "stretch": displayLayer.videoGravity = .resize
        case "crop":    displayLayer.videoGravity = .resizeAspectFill
        default:        displayLayer.videoGravity = .resizeAspect
        }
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
            DispatchQueue.main.async { self.displayLayer.flushAndRemoveImage() }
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
                DispatchQueue.main.async { self.displayLayer.flushAndRemoveImage() }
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
        case 7: // SPS
            if sps != nal {
                sps = nal
                rebuildFormatDesc()
            }
        case 8: // PPS
            if pps != nal {
                pps = nal
                rebuildFormatDesc()
            }
        case 1, 5: // Non-IDR / IDR slice
            enqueueSlice(nal)
        default:
            break
        }
    }

    private func rebuildFormatDesc() {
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
        if status == noErr {
            formatDesc = desc
        }
    }

    private func enqueueSlice(_ nal: Data) {
        guard let desc = formatDesc else { return }
        var avcc = Data(capacity: 4 + nal.count)
        var beLen = UInt32(nal.count).bigEndian
        withUnsafeBytes(of: &beLen) { avcc.append(contentsOf: $0) }
        avcc.append(nal)

        var blockBuf: CMBlockBuffer?
        let bStatus = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            var tmp: CMBlockBuffer?
            let s1 = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avcc.count,
                flags: 0,
                blockBufferOut: &tmp
            )
            guard s1 == kCMBlockBufferNoErr, let blk = tmp else { return s1 }
            let s2 = CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blk, offsetIntoDestination: 0, dataLength: avcc.count)
            blockBuf = blk
            return s2
        }
        guard bStatus == kCMBlockBufferNoErr, let block = blockBuf else { return }

        var sampleBuf: CMSampleBuffer?
        var sampleSize = avcc.count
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
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        // Enqueue directly on high-priority video queue to avoid main-thread SwiftUI latency.
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sb)
    }
}

struct H264VideoView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    final class ContainerView: UIView {
        var displayLayer: AVSampleBufferDisplayLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            displayLayer?.frame = bounds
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
        layer.frame = uiView.bounds
    }
}

final class PadServer: ObservableObject {
    @Published var connected = false
    @Published var gyroEnabled = true
    @Published var sensitivity: Double = 14.0
    @Published var touchSensitivity: Double = 1.6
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
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.0"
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
            newConn.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    self?.connected = (state == .ready)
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
        // Run 120Hz gyro off the main thread so it never delays SwiftUI touch buttons.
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

    func tapButton(code: UInt8) {
        sendButton(code: code, down: true)
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.sendButton(code: code, down: false)
        }
    }

    func sendAimDelta(dx: Float, dy: Float) {
        if abs(dx) < 0.05 && abs(dy) < 0.05 { return }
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
            .init(code: 0x20, name: "Space"),
            .init(code: 0x10, name: "Shift"),
            .init(code: 0x11, name: "Ctrl"),
            .init(code: 0x12, name: "Alt"),
            .init(code: 0x09, name: "Tab"),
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
        return n
    }
}

struct PadButtonConfig: Identifiable, Codable {
    let id: String
    let label: String
    let icon: String
    var code: UInt8
    var x: Double   // 0..1 normalized
    var y: Double   // 0..1 normalized
    var size: Double
}

struct AnalogConfig: Codable {
    var x: Double = 0.16
    var y: Double = 0.68
    var radius: Double = 78
    var sprintSensitivity: Double = 35 // 0..100% (higher = sprint triggers sooner)
    var lockSize: Double = 30
    var lockDistance: Double = 135
}

struct UtilityConfig: Codable {
    var x: Double = 0.69
    var y: Double = 0.88
    var size: Double = 60
    var smokeCode: UInt8 = 0x34   // '4'
    var fragCode: UInt8 = 0x47    // 'G'
    var molotovCode: UInt8 = 0x35 // '5'
}

struct PadLayout: Codable {
    var buttons: [PadButtonConfig] = DefaultLayout.pubg
    var analog: AnalogConfig = AnalogConfig()
    var utility: UtilityConfig = UtilityConfig()
}

enum DefaultLayout {
    static let pubg: [PadButtonConfig] = [
        .init(id: "fire_l", label: "Fire L", icon: "flame.fill",            code: 1,    x: 0.08, y: 0.28, size: 78),
        .init(id: "peek_l", label: "Peek L", icon: "arrow.uturn.left",      code: 0x51, x: 0.16, y: 0.41, size: 58),
        .init(id: "peek_r", label: "Peek R", icon: "arrow.uturn.right",     code: 0x45, x: 0.24, y: 0.41, size: 58),
        .init(id: "bag",    label: "Tas",    icon: "bag.fill",              code: 0x42, x: 0.08, y: 0.89, size: 58),
        .init(id: "heal",   label: "Heal",   icon: "cross.case.fill",       code: 0x37, x: 0.19, y: 0.89, size: 56),
        .init(id: "wep1",   label: "Senj 1", icon: "1.circle.fill",         code: 0x31, x: 0.44, y: 0.89, size: 54),
        .init(id: "wep2",   label: "Senj 2", icon: "2.circle.fill",         code: 0x32, x: 0.56, y: 0.89, size: 54),
        .init(id: "map",    label: "Map",    icon: "map.fill",              code: 0x4D, x: 0.92, y: 0.15, size: 54),
        .init(id: "use",    label: "Loot",   icon: "hand.point.up.fill",    code: 0x46, x: 0.72, y: 0.40, size: 58),
        .init(id: "reload", label: "Reload", icon: "arrow.triangle.2.circlepath", code: 0x52, x: 0.79, y: 0.86, size: 58),
        .init(id: "fire_r", label: "Fire R", icon: "scope",                 code: 1,    x: 0.83, y: 0.65, size: 108),
        .init(id: "ads",    label: "Scope",  icon: "viewfinder.circle.fill",code: 2,    x: 0.92, y: 0.43, size: 78),
        .init(id: "jump",   label: "Lompat", icon: "chevron.up.circle.fill",code: 0x20, x: 0.93, y: 0.72, size: 64),
        .init(id: "crouch", label: "Jongkok",icon: "chevron.down.circle.fill",code: 0x43, x: 0.88, y: 0.88, size: 58),
        .init(id: "prone",  label: "Tiarap", icon: "minus.circle.fill",     code: 0x5A, x: 0.73, y: 0.66, size: 54),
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

    // Higher sprintSensitivity (0..100%) => smaller forward push needed to sprint
    private var sprintThreshold: CGFloat {
        let clamped = max(0, min(100, cfg.sprintSensitivity)) / 100.0
        return CGFloat(0.95 - clamped * 0.75) // 100% -> 0.20, 0% -> 0.95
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
        setKey(0x57, ny < -dead || sprintLocked)         // W
        setKey(0x53, !sprintLocked && ny > dead)         // S
        setKey(0x41, nx < -dead)                         // A
        setKey(0x44, nx > dead)                          // D
        let wantSprint = sprintLocked || (ny < -sprintThreshold)
        setKey(0x10, wantSprint)                         // Shift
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
                if editMode {
                    onSave()
                } else {
                    releaseStick()
                }
            }
    }

    var body: some View {
        let r = effRadius
        let lockR = effLockSize
        let showLock = editMode || isDragging || sprintLocked

        ZStack {
            // Sprint Lock indicator above the analog stick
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

            // Analog base & thumb knob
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
        .contentShape(Circle().inset(by: -12))
        .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
        .gesture(stickGesture)
    }
}

// PUBG Mobile-style hold-and-swipe radial Utility picker (Smoke / Frag / Molotov)
struct UtilityWheelView: View {
    @Binding var cfg: UtilityConfig
    let editMode: Bool
    let isSelected: Bool
    let geoSize: CGSize
    let onTrigger: (UInt8) -> Void
    let onSelect: () -> Void
    let onSave: () -> Void

    enum Slot: Int { case none = -1, smoke = 0, frag = 1, molotov = 2 }
    @State private var expanded = false
    @State private var activeSlot: Slot = .none

    private var uiScale: CGFloat { geoSize.height < 520 ? 0.68 : 1.0 }
    private var effSize: CGFloat { CGFloat(cfg.size) * uiScale }

    private func slotOffset(_ slot: Slot) -> CGSize {
        let d: CGFloat = effSize * 1.18
        switch slot {
        case .smoke:   return CGSize(width: -d * 0.82, height: -d * 0.72) // kiri atas
        case .frag:    return CGSize(width: 0,           height: -d * 1.05) // tengah atas
        case .molotov: return CGSize(width:  d * 0.82, height: -d * 0.72) // kanan atas
        case .none:    return .zero
        }
    }

    private func slotCode(_ slot: Slot) -> UInt8 {
        switch slot {
        case .smoke:   return cfg.smokeCode
        case .frag:    return cfg.fragCode
        case .molotov: return cfg.molotovCode
        case .none:    return 0
        }
    }

    private func detectSlot(_ t: CGSize) -> Slot {
        let dist = hypot(t.width, t.height)
        guard dist > 22 && t.height < -8 else { return .none }
        let angle = atan2(-t.height, t.width) * 180.0 / .pi // 0=right, 90=up, 180=left
        if angle > 118 { return .smoke }
        if angle < 62 { return .molotov }
        return .frag
    }

    private var wheelGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { val in
                if editMode {
                    onSelect()
                    cfg.x = min(0.95, max(0.05, val.location.x / geoSize.width))
                    cfg.y = min(0.94, max(0.14, val.location.y / geoSize.height))
                    return
                }
                expanded = true
                activeSlot = detectSlot(val.translation)
            }
            .onEnded { _ in
                if editMode {
                    onSave()
                } else {
                    if activeSlot != .none {
                        onTrigger(slotCode(activeSlot))
                    }
                    expanded = false
                    activeSlot = .none
                }
            }
    }

    private func slotBubble(_ slot: Slot, icon: String, label: String, color: Color) -> some View {
        let active = activeSlot == slot
        let s: CGFloat = effSize * 0.84
        return VStack(spacing: 1) {
            Image(systemName: icon)
                .font(.system(size: s * 0.40, weight: .bold))
                .foregroundColor(.white)
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.white.opacity(0.9))
        }
        .frame(width: s, height: s)
        .background(Circle().fill(active ? color.opacity(0.92) : Color.black.opacity(0.75)))
        .overlay(Circle().stroke(active ? Color.white : color.opacity(0.7), lineWidth: active ? 2.5 : 1.5))
        .scaleEffect(active ? 1.16 : 1.0)
        .offset(slotOffset(slot))
    }

    var body: some View {
        let s = effSize
        ZStack {
            if expanded && !editMode {
                slotBubble(.smoke,   icon: "smoke.fill",     label: "SMOKE", color: .gray)
                slotBubble(.frag,    icon: "flame.circle.fill", label: "FRAG", color: .orange)
                slotBubble(.molotov, icon: "flame.fill",     label: "MOLO",  color: .red)
            }

            VStack(spacing: 1) {
                Image(systemName: "circle.grid.cross.fill")
                    .font(.system(size: s * 0.38, weight: .semibold))
                    .foregroundColor(.white)
                Text(editMode ? "UTIL" : "HOLD")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(editMode ? .yellow : .white.opacity(0.7))
            }
            .frame(width: s, height: s)
            .background(Circle().fill(expanded ? Color.orange.opacity(0.6) : Color.black.opacity(0.45)))
            .overlay(Circle().stroke(editMode && isSelected ? Color.orange : Color.white.opacity(0.45), lineWidth: isSelected ? 3 : 1.5))
        }
        .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
        .gesture(wheelGesture)
    }
}

struct TouchButtonView: View {
    let cfg: PadButtonConfig
    let editMode: Bool
    let isSelected: Bool
    let geoSize: CGSize
    let onPress: (Bool) -> Void
    let onSelect: () -> Void
    let onMove: (CGPoint) -> Void

    @State private var isDown = false

    private var fillColor: Color {
        if editMode {
            return isSelected ? Color.orange.opacity(0.55) : Color.white.opacity(0.18)
        }
        return isDown ? Color.yellow.opacity(0.68) : Color.black.opacity(0.42)
    }

    private var strokeColor: Color {
        if editMode {
            return isSelected ? Color.orange : Color.white.opacity(0.55)
        }
        return isDown ? Color.yellow : Color.white.opacity(0.38)
    }

    private var buttonGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if editMode {
                    onSelect()
                    onMove(value.location)
                } else if !isDown {
                    // Send USB packet immediately before scheduling UI highlight redraw.
                    onPress(true)
                    isDown = true
                }
            }
            .onEnded { _ in
                if !editMode && isDown {
                    onPress(false)
                    isDown = false
                }
            }
    }

    var body: some View {
        let uiScale: CGFloat = geoSize.height < 520 ? 0.68 : 1.0
        let effSize: CGFloat = CGFloat(cfg.size) * uiScale
        let iconSize: CGFloat = max(14, effSize * 0.37)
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
        .transaction { $0.animation = nil }
        .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
        .gesture(buttonGesture)
    }
}

struct EditBarView: View {
    @Binding var layout: PadLayout
    let selectedId: String
    let onSave: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if selectedId == "ANALOG" {
                Text("Analog")
                    .font(.system(size: 12, weight: .bold)).foregroundColor(.orange)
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
                Text("Utility").font(.system(size: 12, weight: .bold)).foregroundColor(.orange)
                Text("Size").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                Slider(value: $layout.utility.size, in: 44...100).frame(width: 100)
                    .onChange(of: layout.utility.size) { _ in onSave() }
                Text("Atur keybind di ⚙ Settings")
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.7))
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section("Layar PC") {
                    Toggle("Tampilkan Layar PC (Mirror)", isOn: $video.enabled)
                    Picker("Mode Layar", selection: $video.scaleMode) {
                        Text("Fit (Utuh, Tanpa Terpotong)").tag("fit")
                        Text("Stretch (Full Layar iPad)").tag("stretch")
                        Text("Crop (Fill)").tag("crop")
                    }
                    .pickerStyle(.menu)
                }

                Section("Gyro & Aim") {
                    Toggle("Aktifkan Gyro", isOn: $server.gyroEnabled)
                    VStack(alignment: .leading) {
                        Text("Sensitivitas Gyro: \(Int(server.sensitivity))")
                        Slider(value: $server.sensitivity, in: 2...40)
                    }
                    VStack(alignment: .leading) {
                        Text("Sensitivitas Geser Layar: \(String(format: "%.1f", server.touchSensitivity))")
                        Slider(value: $server.touchSensitivity, in: 0.4...4.0)
                    }
                }

                Section("Analog & Sprint Lock") {
                    VStack(alignment: .leading) {
                        Text("Sprint Sensitivity: \(Int(layout.analog.sprintSensitivity))%")
                        Slider(value: $layout.analog.sprintSensitivity, in: 0...100)
                            .onChange(of: layout.analog.sprintSensitivity) { _ in onSave() }
                    }
                    VStack(alignment: .leading) {
                        Text("Ukuran Analog: \(Int(layout.analog.radius))")
                        Slider(value: $layout.analog.radius, in: 50...130)
                            .onChange(of: layout.analog.radius) { _ in onSave() }
                    }
                    VStack(alignment: .leading) {
                        Text("Ukuran Sprint Lock: \(Int(layout.analog.lockSize))")
                        Slider(value: $layout.analog.lockSize, in: 20...52)
                            .onChange(of: layout.analog.lockSize) { _ in onSave() }
                    }
                    VStack(alignment: .leading) {
                        Text("Jarak Sprint Lock: \(Int(layout.analog.lockDistance))")
                        Slider(value: $layout.analog.lockDistance, in: 85...220)
                            .onChange(of: layout.analog.lockDistance) { _ in onSave() }
                    }
                }

                Section("Utility Swipe (Kiri Atas / Atas / Kanan Atas)") {
                    Picker("Smoke (Kiri Atas)", selection: $layout.utility.smokeCode) {
                        ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                    }.onChange(of: layout.utility.smokeCode) { _ in onSave() }
                    Picker("Frag (Tengah Atas)", selection: $layout.utility.fragCode) {
                        ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                    }.onChange(of: layout.utility.fragCode) { _ in onSave() }
                    Picker("Molotov (Kanan Atas)", selection: $layout.utility.molotovCode) {
                        ForEach(KeyBindings.all) { Text($0.name).tag($0.code) }
                    }.onChange(of: layout.utility.molotovCode) { _ in onSave() }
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
                }

                Section {
                    Button("Reset Semua Layout", role: .destructive) {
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
    @State private var lastAimPoint: CGPoint? = nil
    private static let layoutKey = "ipadpad.layout.v3"

    private var touchAimGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !editMode else { return }
                if let prev = lastAimPoint {
                    let dx = Float((value.location.x - prev.x) * server.touchSensitivity)
                    let dy = Float((value.location.y - prev.y) * server.touchSensitivity)
                    server.sendAimDelta(dx: dx, dy: dy)
                }
                lastAimPoint = value.location
            }
            .onEnded { _ in
                lastAimPoint = nil
            }
    }

    var body: some View {
        ZStack {
            Color(white: 0.08).ignoresSafeArea()

            // Keep mirror layer outside safe-area-inset GeometryReader so iPhone gets true edge-to-edge full screen.
            if video.enabled {
                H264VideoView(layer: video.displayLayer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .ignoresSafeArea()
            }

            GeometryReader { geo in
                ZStack {
                    // Transparent aim swipe layer behind buttons & analog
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

                UtilityWheelView(
                    cfg: $layout.utility,
                    editMode: editMode,
                    isSelected: selectedId == "UTILITY",
                    geoSize: geo.size,
                    onTrigger: { code in server.tapButton(code: code) },
                    onSelect: { selectedId = "UTILITY" },
                    onSave: { Self.saveLayout(layout) }
                )

                ForEach(layout.buttons.indices, id: \.self) { idx in
                    let id = layout.buttons[idx].id
                    TouchButtonView(
                        cfg: layout.buttons[idx],
                        editMode: editMode,
                        isSelected: selectedId == id,
                        geoSize: geo.size,
                        onPress: { down in server.sendButton(code: layout.buttons[idx].code, down: down) },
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
        guard let d = UserDefaults.standard.data(forKey: layoutKey),
              let l = try? JSONDecoder().decode(PadLayout.self, from: d) else {
            return PadLayout()
        }
        return l
    }

    static func saveLayout(_ l: PadLayout) {
        if let d = try? JSONEncoder().encode(l) {
            UserDefaults.standard.set(d, forKey: layoutKey)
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
