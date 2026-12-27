import SwiftUI
import Network
import CoreMotion

// Wire protocol (10 bytes, matches src/main.rs):
//   [0] type: 0=heartbeat, 1=gyro, 2=button
//   type 1: [1..5] f32 LE dx, [5..9] f32 LE dy
//   type 2: [1] u8 code (VK or 1=LMB / 2=RMB), [2] u8 down (1/0)

final class PadServer: ObservableObject {
    @Published var connected = false
    @Published var gyroEnabled = true
    @Published var sensitivity: Double = 14.0

    private var listener: NWListener?
    private var conn: NWConnection?
    private let queue = DispatchQueue(label: "ipadpad.net", qos: .userInteractive)
    private let motion = CMMotionManager()
    private let port: NWEndpoint.Port = 45678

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
            // Landscape right/left natural mapping -> mouse delta
            let dx = Float(-r.x * self.sensitivity)
            let dy = Float(-r.y * self.sensitivity)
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

struct PadButtonConfig: Identifiable, Codable {
    let id: String
    let label: String
    let code: UInt8
    var x: Double   // 0..1 normalized
    var y: Double   // 0..1 normalized
    var size: Double
}

enum DefaultLayout {
    // Windows Virtual-Key codes (except 1=Fire LMB, 2=ADS RMB)
    static let pubg: [PadButtonConfig] = [
        .init(id: "w",      label: "W",     code: 0x57, x: 0.14, y: 0.56, size: 78),
        .init(id: "a",      label: "A",     code: 0x41, x: 0.07, y: 0.72, size: 78),
        .init(id: "s",      label: "S",     code: 0x53, x: 0.14, y: 0.86, size: 78),
        .init(id: "d",      label: "D",     code: 0x44, x: 0.21, y: 0.72, size: 78),
        .init(id: "shift",  label: "RUN",   code: 0x10, x: 0.07, y: 0.44, size: 68),
        .init(id: "q",      label: "Q",     code: 0x51, x: 0.16, y: 0.34, size: 68),
        .init(id: "e",      label: "E",     code: 0x45, x: 0.25, y: 0.34, size: 68),
        .init(id: "fire",   label: "FIRE",  code: 1,    x: 0.84, y: 0.68, size: 112),
        .init(id: "ads",    label: "ADS",   code: 2,    x: 0.91, y: 0.40, size: 84),
        .init(id: "jump",   label: "JUMP",  code: 0x20, x: 0.73, y: 0.82, size: 78),
        .init(id: "crouch", label: "C",     code: 0x43, x: 0.74, y: 0.60, size: 68),
        .init(id: "prone",  label: "Z",     code: 0x5A, x: 0.66, y: 0.72, size: 64),
        .init(id: "reload", label: "R",     code: 0x52, x: 0.82, y: 0.25, size: 66),
        .init(id: "use",    label: "F",     code: 0x46, x: 0.72, y: 0.42, size: 66),
    ]
}

struct TouchButtonView: View {
    let cfg: PadButtonConfig
    let editMode: Bool
    let onPress: (Bool) -> Void
    let onMove: (CGPoint, CGSize) -> Void
    let geoSize: CGSize
    @State private var isDown = false

    private var fillColor: Color {
        if editMode { return Color.orange.opacity(0.45) }
        if isDown { return Color.green.opacity(0.75) }
        return Color.white.opacity(0.18)
    }

    private var strokeColor: Color {
        editMode ? Color.orange : Color.white.opacity(0.45)
    }

    private var buttonGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if editMode {
                    onMove(value.location, geoSize)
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
        let fontSize: CGFloat = max(14, cfg.size * 0.24)
        Text(cfg.label)
            .font(.system(size: fontSize, weight: .bold, design: .rounded))
            .foregroundColor(.white)
            .frame(width: cfg.size, height: cfg.size)
            .background(Circle().fill(fillColor))
            .overlay(Circle().stroke(strokeColor, lineWidth: 2))
            .position(x: cfg.x * geoSize.width, y: cfg.y * geoSize.height)
            .gesture(buttonGesture)
    }
}

struct ContentView: View {
    @StateObject private var server = PadServer()
    @State private var buttons: [PadButtonConfig] = Self.loadLayout()
    @State private var editMode = false
    private static let layoutKey = "ipadpad.layout.v1"

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                // Top status & controls bar
                HStack(spacing: 14) {
                    Circle()
                        .fill(server.connected ? Color.green : Color.red)
                        .frame(width: 12, height: 12)
                    Text(server.connected ? "USB Connected" : "Waiting PC...")
                        .foregroundColor(.white.opacity(0.9))
                        .font(.system(size: 13, weight: .semibold))

                    Toggle("Gyro", isOn: $server.gyroEnabled)
                        .labelsHidden()
                    Text("Gyro \(server.gyroEnabled ? "ON" : "OFF")")
                        .foregroundColor(.white.opacity(0.85))
                        .font(.system(size: 12))

                    Slider(value: $server.sensitivity, in: 2...40)
                        .frame(width: 110)

                    Button(editMode ? "Done" : "Edit") {
                        editMode.toggle()
                        if !editMode { Self.saveLayout(buttons) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(editMode ? .orange : .blue)

                    if editMode {
                        Button("Reset") {
                            buttons = DefaultLayout.pubg
                            Self.saveLayout(buttons)
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.white.opacity(0.12)))
                .position(x: geo.size.width / 2, y: 34)

                // Custom touch buttons
                ForEach(buttons.indices, id: \.self) { idx in
                    TouchButtonView(
                        cfg: buttons[idx],
                        editMode: editMode,
                        onPress: { down in server.sendButton(code: buttons[idx].code, down: down) },
                        onMove: { loc, size in
                            buttons[idx].x = min(0.97, max(0.03, loc.x / size.width))
                            buttons[idx].y = min(0.95, max(0.10, loc.y / size.height))
                        },
                        geoSize: geo.size
                    )
                }
            }
        }
        .statusBarHidden(true)
        .onAppear { server.start() }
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
