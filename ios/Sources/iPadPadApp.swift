import SwiftUI
import Network
import CoreMotion

// Wire protocol (10 bytes, matches src/main.rs):
//   [0] type: 0=heartbeat, 1=gyro, 2=button
//   type 1: [1..5] f32 LE dx, [5..9] f32 LE dy
//   type 2: [1] u8 code (Windows VK, or 1=LMB, 2=RMB), [2] u8 down (1/0)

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
    private let motion = CMMotionManager()
    private let port: NWEndpoint.Port = 45678
    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/zh6xk/ipad-pad/releases/latest")!

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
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
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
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
        // A-Z (0x41..0x5A)
        for v: UInt8 in 0x41...0x5A {
            list.append(.init(code: v, name: String(UnicodeScalar(v))))
        }
        // 0-9 (0x30..0x39)
        for v: UInt8 in 0x30...0x39 {
            list.append(.init(code: v, name: String(UnicodeScalar(v))))
        }
        return list
    }()

    static func name(for code: UInt8) -> String {
        all.first(where: { $0.code == code })?.name ?? "\(code)"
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

enum DefaultLayout {
    // PUBG Mobile style layout (codes are Windows VK except 1=LMB, 2=RMB)
    static let pubg: [PadButtonConfig] = [
        .init(id: "fire_l", label: "FIRE",  icon: "flame.fill",          code: 1,    x: 0.08, y: 0.30, size: 78),
        .init(id: "peek_l", label: "Q",     icon: "arrow.turn.up.left",  code: 0x51, x: 0.16, y: 0.44, size: 58),
        .init(id: "peek_r", label: "E",     icon: "arrow.turn.up.right", code: 0x45, x: 0.24, y: 0.44, size: 58),
        .init(id: "bag",    label: "BAG",   icon: "bag.fill",            code: 0x42, x: 0.09, y: 0.88, size: 60),
        .init(id: "heal",   label: "HEAL",  icon: "cross.case.fill",     code: 0x37, x: 0.20, y: 0.88, size: 56),
        .init(id: "nade",   label: "NADE",  icon: "bolt.fill",           code: 0x47, x: 0.70, y: 0.88, size: 56),
        .init(id: "wep1",   label: "W1",    icon: "1.circle.fill",       code: 0x31, x: 0.44, y: 0.89, size: 54),
        .init(id: "wep2",   label: "W2",    icon: "2.circle.fill",       code: 0x32, x: 0.56, y: 0.89, size: 54),
        .init(id: "map",    label: "MAP",   icon: "map.fill",            code: 0x4D, x: 0.92, y: 0.16, size: 56),
        .init(id: "use",    label: "USE",   icon: "hand.tap.fill",       code: 0x46, x: 0.72, y: 0.42, size: 60),
        .init(id: "reload", label: "RELOAD",icon: "arrow.clockwise",     code: 0x52, x: 0.79, y: 0.85, size: 60),
        .init(id: "fire_r", label: "FIRE",  icon: "scope",               code: 1,    x: 0.83, y: 0.65, size: 108),
        .init(id: "ads",    label: "ADS",   icon: "viewfinder",          code: 2,    x: 0.92, y: 0.44, size: 78),
        .init(id: "jump",   label: "JUMP",  icon: "arrow.up",            code: 0x20, x: 0.93, y: 0.73, size: 66),
        .init(id: "crouch", label: "CROUCH",icon: "arrow.down",          code: 0x43, x: 0.88, y: 0.88, size: 60),
        .init(id: "prone",  label: "PRONE", icon: "minus",               code: 0x5A, x: 0.73, y: 0.66, size: 56),
    ]
}

// Left virtual analog stick mapped to WASD + auto-sprint (Shift)
struct AnalogStickView: View {
    let radius: CGFloat = 78
    let knobRadius: CGFloat = 30
    let onKey: (UInt8, Bool) -> Void

    @State private var offset: CGSize = .zero
    @State private var held: Set<UInt8> = []

    private func setKey(_ vk: UInt8, _ want: Bool) {
        if want && !held.contains(vk) {
            held.insert(vk)
            onKey(vk, true)
        } else if !want && held.contains(vk) {
            held.remove(vk)
            onKey(vk, false)
        }
    }

    private func updateKeys(dx: CGFloat, dy: CGFloat) {
        let nx = dx / radius
        let ny = dy / radius
        let dead: CGFloat = 0.25
        setKey(0x57, ny < -dead)  // W
        setKey(0x53, ny > dead)   // S
        setKey(0x41, nx < -dead)  // A
        setKey(0x44, nx > dead)   // D
        setKey(0x10, ny < -0.90)  // Shift auto-sprint when pushed full up
    }

    private func releaseAll() {
        for vk in held { onKey(vk, false) }
        held.removeAll()
        offset = .zero
    }

    private var stickGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { val in
                let dx = val.translation.width
                let dy = val.translation.height
                let dist = hypot(dx, dy)
                let clamped = min(dist, radius)
                let angle = atan2(dy, dx)
                let ox = cos(angle) * clamped
                let oy = sin(angle) * clamped
                offset = CGSize(width: ox, height: oy)
                updateKeys(dx: ox, dy: oy)
            }
            .onEnded { _ in
                releaseAll()
            }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.08))
                .frame(width: radius * 2, height: radius * 2)
                .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 2))

            Circle()
                .fill(Color.white.opacity(0.32))
                .frame(width: knobRadius * 2, height: knobRadius * 2)
                .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 2))
                .offset(offset)
        }
        .contentShape(Circle())
        .gesture(stickGesture)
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
            return isSelected ? Color.orange.opacity(0.55) : Color.white.opacity(0.20)
        }
        return isDown ? Color.yellow.opacity(0.65) : Color.black.opacity(0.45)
    }

    private var strokeColor: Color {
        if editMode {
            return isSelected ? Color.orange : Color.white.opacity(0.6)
        }
        return isDown ? Color.yellow : Color.white.opacity(0.42)
    }

    private var keyBadge: String {
        let n = KeyBindings.name(for: cfg.code)
        if n.starts(with: "LMB") { return "LMB" }
        if n.starts(with: "RMB") { return "RMB" }
        return n
    }

    private var buttonGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if editMode {
                    onSelect()
                    onMove(value.location)
                } else if !isDown {
                    isDown = true
                    onPress(true)
                }
            }
            .onEnded { _ in
                if !editMode && isDown {
                    isDown = false
                    onPress(false)
                }
            }
    }

    var body: some View {
        let iconSize: CGFloat = max(16, cfg.size * 0.36)
        VStack(spacing: 1) {
            Image(systemName: cfg.icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundColor(.white)
            if editMode {
                Text(keyBadge)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.yellow)
            }
        }
        .frame(width: cfg.size, height: cfg.size)
        .background(Circle().fill(fillColor))
        .overlay(Circle().stroke(strokeColor, lineWidth: isSelected ? 3 : 1.5))
        .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
        .gesture(buttonGesture)
    }
}

struct EditBarView: View {
    @Binding var cfg: PadButtonConfig
    let onSave: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: cfg.icon)
                .foregroundColor(.orange)
            Text(cfg.label)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)

            Picker("Bind", selection: $cfg.code) {
                ForEach(KeyBindings.all) { opt in
                    Text(opt.name).tag(opt.code)
                }
            }
            .pickerStyle(.menu)
            .tint(.yellow)
            .onChange(of: cfg.code) { _ in onSave() }

            HStack(spacing: 6) {
                Text("Size")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.8))
                Slider(value: $cfg.size, in: 44...140)
                    .frame(width: 110)
                    .onChange(of: cfg.size) { _ in onSave() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Capsule().fill(Color.black.opacity(0.85)))
        .overlay(Capsule().stroke(Color.orange.opacity(0.8), lineWidth: 1.5))
    }
}

struct TopBarView: View {
    @ObservedObject var server: PadServer
    @Binding var editMode: Bool
    let onSave: () -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 12) {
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

            Slider(value: $server.sensitivity, in: 2...40)
                .frame(width: 90)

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
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.55)))
    }
}

struct ContentView: View {
    @StateObject private var server = PadServer()
    @State private var buttons: [PadButtonConfig] = Self.loadLayout()
    @State private var editMode = false
    @State private var selectedId: String? = nil
    @State private var lastAimPoint: CGPoint? = nil
    private static let layoutKey = "ipadpad.layout.v2"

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
        GeometryReader { geo in
            ZStack {
                // Swipe anywhere on empty background to move camera (touch aim)
                Color(white: 0.08)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .gesture(touchAimGesture)

                // Analog movement stick (left side)
                AnalogStickView { vk, down in
                    server.sendButton(code: vk, down: down)
                }
                .position(x: geo.size.width * 0.16, y: geo.size.height * 0.68)

                // PUBG Mobile-style action buttons
                ForEach(buttons.indices, id: \.self) { idx in
                    let id = buttons[idx].id
                    TouchButtonView(
                        cfg: buttons[idx],
                        editMode: editMode,
                        isSelected: selectedId == id,
                        geoSize: geo.size,
                        onPress: { down in server.sendButton(code: buttons[idx].code, down: down) },
                        onSelect: { selectedId = id },
                        onMove: { loc in
                            buttons[idx].x = min(0.96, max(0.04, loc.x / geo.size.width))
                            buttons[idx].y = min(0.94, max(0.11, loc.y / geo.size.height))
                        }
                    )
                }

                // Top status & settings bar
                TopBarView(
                    server: server,
                    editMode: $editMode,
                    onSave: { Self.saveLayout(buttons) },
                    onReset: {
                        buttons = DefaultLayout.pubg
                        selectedId = nil
                        Self.saveLayout(buttons)
                    }
                )
                .position(x: geo.size.width / 2, y: 28)

                // Keybind & size bar when editing a button
                if editMode, let sid = selectedId, let idx = buttons.firstIndex(where: { $0.id == sid }) {
                    EditBarView(cfg: $buttons[idx], onSave: { Self.saveLayout(buttons) })
                        .position(x: geo.size.width / 2, y: 76)
                }

                // Update banner when a newer GitHub Release exists
                if let tag = server.updateTag, let url = server.updateURL {
                    HStack(spacing: 10) {
                        Text("Update \(tag) tersedia")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.black)
                        Link("Download", destination: url)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.blue)
                        Button("×") { server.updateTag = nil }
                            .foregroundColor(.black.opacity(0.7))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.yellow))
                    .position(x: geo.size.width / 2, y: editMode ? 124 : 70)
                }
            }
        }
        .statusBarHidden(true)
        .onAppear {
            server.start()
            server.checkForUpdate()
        }
    }

    static func loadLayout() -> [PadButtonConfig] {
        guard let d = UserDefaults.standard.data(forKey: layoutKey),
              let arr = try? JSONDecoder().decode([PadButtonConfig].self, from: d) else {
            return DefaultLayout.pubg
        }
        return arr
    }

    static func saveLayout(_ arr: [PadButtonConfig]) {
        if let d = try? JSONEncoder().encode(arr) {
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
