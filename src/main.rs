use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::thread;
use std::time::Duration;

const USBMUX_ADDR: &str = "127.0.0.1:27015";
const IPAD_PORT: u16 = 45678;
const IPAD_VIDEO_PORT: u16 = 45679;

const PKT_LEN: usize = 10;
const PKT_HEARTBEAT: u8 = 0;
const PKT_GYRO: u8 = 1;
const PKT_BUTTON: u8 = 2;

// Action IDs shared with iOS app (ios/Sources/iPadPadApp.swift)
const ACT_FIRE: u8 = 1; // Left mouse button
const ACT_ADS: u8 = 2;  // Right mouse button

// ---------- Windows SendInput FFI ----------
#[cfg(windows)]
mod win {
    use std::ffi::{c_char, c_int, c_void};
    use std::mem::{size_of, transmute, zeroed};
    use std::ptr;

    const APPLE_VID: u16 = 0x05AC;
    const LIBUSB_PATH_MAX: usize = 512;

    #[repr(C, packed)]
    struct UsbDeviceDescriptor {
        b_length: u8,
        b_descriptor_type: u8,
        bcd_usb: u16,
        b_device_class: u8,
        b_device_sub_class: u8,
        b_device_protocol: u8,
        b_max_packet_size0: u8,
        id_vendor: u16,
        id_product: u16,
        bcd_device: u16,
        i_manufacturer: u8,
        i_product: u8,
        i_serial_number: u8,
        b_num_configurations: u8,
    }

    #[repr(C, packed)]
    struct UsbDevice {
        next: *mut UsbDevice,
        prev: *mut UsbDevice,
        filename: [u8; LIBUSB_PATH_MAX],
        bus: *mut UsbBus,
        descriptor: UsbDeviceDescriptor,
        config: *mut c_void,
        dev: *mut c_void,
        devnum: u8,
        num_children: u8,
        children: *mut *mut UsbDevice,
    }

    #[repr(C, packed)]
    struct UsbBus {
        next: *mut UsbBus,
        prev: *mut UsbBus,
        dirname: [u8; LIBUSB_PATH_MAX],
        devices: *mut UsbDevice,
        location: u32,
        root_dev: *mut UsbDevice,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryA(lp_lib_file_name: *const c_char) -> *mut c_void;
        fn GetProcAddress(h_module: *mut c_void, lp_proc_name: *const c_char) -> *mut c_void;
    }

    /// Sends Apple extra-current vendor request (0x40/0x40/0x6400/0x6400) via libusb0.dll.
    pub fn apply_apple_fast_charge(enabled: bool) -> usize {
        let candidates = [
            b"libusb0.dll\0".as_slice(),
            b"E:\\AI\\screenX\\assets\\libusb0\\amd64\\libusb0.dll\0".as_slice(),
        ];
        unsafe {
            let mut hmod: *mut c_void = ptr::null_mut();
            for c in candidates {
                hmod = LoadLibraryA(c.as_ptr() as *const c_char);
                if !hmod.is_null() {
                    break;
                }
            }
            if hmod.is_null() {
                return 0;
            }
            macro_rules! sym {
                ($name:literal, $ty:ty) => {{
                    let p = GetProcAddress(hmod, concat!($name, "\0").as_ptr() as *const c_char);
                    if p.is_null() {
                        return 0;
                    }
                    transmute::<*mut c_void, $ty>(p)
                }};
            }
            let usb_init = sym!("usb_init", unsafe extern "C" fn());
            let usb_find_busses = sym!("usb_find_busses", unsafe extern "C" fn() -> c_int);
            let usb_find_devices = sym!("usb_find_devices", unsafe extern "C" fn() -> c_int);
            let usb_get_busses = sym!("usb_get_busses", unsafe extern "C" fn() -> *mut UsbBus);
            let usb_open = sym!("usb_open", unsafe extern "C" fn(*mut UsbDevice) -> *mut c_void);
            let usb_close = sym!("usb_close", unsafe extern "C" fn(*mut c_void) -> c_int);
            let usb_control_msg = sym!(
                "usb_control_msg",
                unsafe extern "C" fn(*mut c_void, c_int, c_int, c_int, c_int, *mut c_char, c_int, c_int) -> c_int
            );

            usb_init();
            usb_find_busses();
            usb_find_devices();
            let mut count = 0usize;
            let mut bus = usb_get_busses();
            let w_index: c_int = if enabled { 0x6400 } else { 0 };
            while !bus.is_null() {
                let mut dev = ptr::addr_of!((*bus).devices).read_unaligned();
                while !dev.is_null() {
                    let desc = ptr::addr_of!((*dev).descriptor).read_unaligned();
                    if desc.id_vendor == APPLE_VID {
                        let h = usb_open(dev);
                        if !h.is_null() {
                            let rc = usb_control_msg(h, 0x40, 0x40, 0x6400, w_index, ptr::null_mut(), 0, 600);
                            usb_close(h);
                            if rc >= 0 {
                                count += 1;
                            }
                        }
                    }
                    dev = ptr::addr_of!((*dev).next).read_unaligned();
                }
                bus = ptr::addr_of!((*bus).next).read_unaligned();
            }
            count
        }
    }

    const INPUT_MOUSE: u32 = 0;
    const INPUT_KEYBOARD: u32 = 1;
    const MOUSEEVENTF_MOVE: u32 = 0x0001;
    const MOUSEEVENTF_LEFTDOWN: u32 = 0x0002;
    const MOUSEEVENTF_LEFTUP: u32 = 0x0004;
    const MOUSEEVENTF_RIGHTDOWN: u32 = 0x0008;
    const MOUSEEVENTF_RIGHTUP: u32 = 0x0010;
    const KEYEVENTF_KEYUP: u32 = 0x0002;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct MouseInput {
        dx: i32,
        dy: i32,
        mouse_data: u32,
        dw_flags: u32,
        time: u32,
        dw_extra_info: usize,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct KeybdInput {
        w_vk: u16,
        w_scan: u16,
        dw_flags: u32,
        time: u32,
        dw_extra_info: usize,
    }

    #[repr(C)]
    union InputUnion {
        mi: MouseInput,
        ki: KeybdInput,
        _pad: [u8; 32], // ensures sizeof matches Windows INPUT on x64
    }

    #[repr(C)]
    struct Input {
        r#type: u32,
        u: InputUnion,
    }

    #[link(name = "user32")]
    extern "system" {
        fn SendInput(c_inputs: u32, p_inputs: *const Input, cb_size: i32) -> u32;
        fn MapVirtualKeyW(u_code: u32, u_map_type: u32) -> u32;
    }

    #[cfg(windows)]
    pub fn ensure_fast_charge_filter() {
        let mut candidates = vec![std::path::PathBuf::from("install_fast_charge_filter.ps1")];
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                candidates.push(dir.join("install_fast_charge_filter.ps1"));
                if let Some(root) = dir.parent().and_then(|p| p.parent()) {
                    candidates.push(root.join("install_fast_charge_filter.ps1"));
                }
            }
        }
        if let Some(script) = candidates.into_iter().find(|p| p.exists()) {
            let _ = std::process::Command::new("powershell")
                .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"])
                .arg(script)
                .spawn();
        }
    }

    pub fn mouse_move(dx: i32, dy: i32) {
        if dx == 0 && dy == 0 {
            return;
        }
        unsafe {
            let mut input: Input = zeroed();
            input.r#type = INPUT_MOUSE;
            input.u.mi = MouseInput {
                dx,
                dy,
                mouse_data: 0,
                dw_flags: MOUSEEVENTF_MOVE,
                time: 0,
                dw_extra_info: 0,
            };
            SendInput(1, &input, size_of::<Input>() as i32);
        }
    }

    pub fn mouse_button(action: u8, down: bool) {
        let flags = match (action, down) {
            (super::ACT_FIRE, true) => MOUSEEVENTF_LEFTDOWN,
            (super::ACT_FIRE, false) => MOUSEEVENTF_LEFTUP,
            (super::ACT_ADS, true) => MOUSEEVENTF_RIGHTDOWN,
            (super::ACT_ADS, false) => MOUSEEVENTF_RIGHTUP,
            _ => return,
        };
        unsafe {
            let mut input: Input = zeroed();
            input.r#type = INPUT_MOUSE;
            input.u.mi = MouseInput {
                dx: 0,
                dy: 0,
                mouse_data: 0,
                dw_flags: flags,
                time: 0,
                dw_extra_info: 0,
            };
            SendInput(1, &input, size_of::<Input>() as i32);
        }
    }

    pub fn key(vk: u16, down: bool) {
        // Use hardware scan code so games like PUBG register input reliably.
        unsafe {
            let scan = MapVirtualKeyW(vk as u32, 0) as u16;
            let mut flags = 0x0008u32; // KEYEVENTF_SCANCODE
            if !down {
                flags |= KEYEVENTF_KEYUP;
            }
            let _ = std::ptr::null::<c_void>();
            let mut input: Input = zeroed();
            input.r#type = INPUT_KEYBOARD;
            input.u.ki = KeybdInput {
                w_vk: 0,
                w_scan: scan,
                dw_flags: flags,
                time: 0,
                dw_extra_info: 0,
            };
            SendInput(1, &input, size_of::<Input>() as i32);
        }
    }
}

#[cfg(not(windows))]
mod win {
    pub fn apply_apple_fast_charge(_enabled: bool) -> usize { 0 }
    pub fn ensure_fast_charge_filter() {}
    pub fn mouse_move(_dx: i32, _dy: i32) {}
    pub fn mouse_button(_action: u8, _down: bool) {}
    pub fn key(_vk: u16, _down: bool) {}
}

// ---------- Apple usbmuxd (plist protocol over 127.0.0.1:27015) ----------
fn send_mux_plist(stream: &mut TcpStream, tag: u32, xml: &str) -> io::Result<()> {
    let body = xml.as_bytes();
    let total_len = (16 + body.len()) as u32;
    let mut header = [0u8; 16];
    header[0..4].copy_from_slice(&total_len.to_le_bytes());
    header[4..8].copy_from_slice(&1u32.to_le_bytes()); // protocol version = plist
    header[8..12].copy_from_slice(&8u32.to_le_bytes()); // message type = plist
    header[12..16].copy_from_slice(&tag.to_le_bytes());
    stream.write_all(&header)?;
    stream.write_all(body)?;
    stream.flush()
}

fn read_mux_plist(stream: &mut TcpStream) -> io::Result<String> {
    let mut header = [0u8; 16];
    stream.read_exact(&mut header)?;
    let total_len = u32::from_le_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if total_len < 16 || total_len > 1024 * 1024 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "bad usbmux frame length"));
    }
    let mut body = vec![0u8; total_len - 16];
    stream.read_exact(&mut body)?;
    Ok(String::from_utf8_lossy(&body).into_owned())
}

fn parse_first_usb_device_id(plist: &str) -> Option<u32> {
    // DeviceID sits outside the nested Properties <dict> containing ConnectionType.
    let key = "<key>DeviceID</key>";
    let mut rest = plist;
    while let Some(pos) = rest.find(key) {
        let after = &rest[pos + key.len()..];
        let next_entry = after.find(key).unwrap_or(after.len());
        let entry = &after[..next_entry];
        if entry.contains("<string>USB</string>") {
            if let (Some(s), Some(e)) = (entry.find("<integer>"), entry.find("</integer>")) {
                if let Ok(id) = entry[s + "<integer>".len()..e].trim().parse::<u32>() {
                    return Some(id);
                }
            }
        }
        rest = &after[next_entry..];
    }
    None
}

fn parse_mux_result_number(plist: &str) -> Option<u32> {
    let pos = plist.find("<key>Number</key>")?;
    let after = &plist[pos + "<key>Number</key>".len()..];
    let s = after.find("<integer>")?;
    let e = after.find("</integer>")?;
    after[s + "<integer>".len()..e].trim().parse::<u32>().ok()
}

fn connect_ipad_over_usb(port: u16) -> io::Result<TcpStream> {
    // 1. Discover first USB-connected iOS/iPadOS device
    let mut list_sock = TcpStream::connect(USBMUX_ADDR)?;
    let list_req = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>MessageType</key><string>ListDevices</string>
<key>ClientVersionString</key><string>ipad-pad</string>
<key>ProgName</key><string>ipad-pad</string>
</dict></plist>"#;
    send_mux_plist(&mut list_sock, 1, list_req)?;
    let list_resp = read_mux_plist(&mut list_sock)?;
    let dev_id = parse_first_usb_device_id(&list_resp)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no USB iPad found"))?;

    // 2. Open tunnel socket to device port (network byte order as integer)
    let mut tunnel = TcpStream::connect(USBMUX_ADDR)?;
    tunnel.set_nodelay(true)?;
    let port_be = u16::to_be(port);
    let conn_req = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>MessageType</key><string>Connect</string>
<key>ClientVersionString</key><string>ipad-pad</string>
<key>ProgName</key><string>ipad-pad</string>
<key>DeviceID</key><integer>{dev_id}</integer>
<key>PortNumber</key><integer>{port_be}</integer>
</dict></plist>"#
    );
    send_mux_plist(&mut tunnel, 2, &conn_req)?;
    let conn_resp = read_mux_plist(&mut tunnel)?;
    match parse_mux_result_number(&conn_resp) {
        Some(0) => Ok(tunnel),
        other => Err(io::Error::new(
            io::ErrorKind::ConnectionRefused,
            format!("usbmux connect failed (result={other:?}) - is iPadPad open on iPad?"),
        )),
    }
}

// ---------- Wire Protocol ----------
#[derive(Debug, PartialEq)]
enum Packet {
    Heartbeat,
    Gyro { dx: f32, dy: f32 },
    Button { code: u8, down: bool },
}

fn decode_packet(buf: &[u8; PKT_LEN]) -> Option<Packet> {
    match buf[0] {
        PKT_HEARTBEAT => Some(Packet::Heartbeat),
        PKT_GYRO => {
            let dx = f32::from_le_bytes([buf[1], buf[2], buf[3], buf[4]]);
            let dy = f32::from_le_bytes([buf[5], buf[6], buf[7], buf[8]]);
            if !dx.is_finite() || !dy.is_finite() {
                return None;
            }
            Some(Packet::Gyro { dx, dy })
        }
        PKT_BUTTON => Some(Packet::Button {
            code: buf[1],
            down: buf[2] != 0,
        }),
        _ => None,
    }
}

fn handle_packet(pkt: Packet, rem_x: &mut f32, rem_y: &mut f32) {
    match pkt {
        Packet::Heartbeat => {}
        Packet::Gyro { dx, dy } => {
            // Preserve sub-pixel fractional motion across frames for smooth aim.
            *rem_x += dx;
            *rem_y += dy;
            let ix = rem_x.trunc() as i32;
            let iy = rem_y.trunc() as i32;
            *rem_x -= ix as f32;
            *rem_y -= iy as f32;
            win::mouse_move(ix, iy);
        }
        Packet::Button { code, down } => {
            if code == ACT_FIRE || code == ACT_ADS {
                win::mouse_button(code, down);
            } else {
                win::key(code as u16, down);
            }
        }
    }
}

// ---------- Low-latency PC -> iPad Screen Stream (DXGI ddagrab + NVENC H.264 over USB port 45679) ----------
fn find_ffmpeg() -> String {
    // Prefer system ffmpeg (has ddagrab + h264_nvenc) before bundled fallback.
    if std::process::Command::new("ffmpeg")
        .arg("-version")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .is_ok()
    {
        return "ffmpeg".to_string();
    }
    let fallback = r"E:\AI\screenX\third_party\ffmpeg-cli\ffmpeg.exe";
    if std::path::Path::new(fallback).exists() {
        return fallback.to_string();
    }
    "ffmpeg".to_string()
}

/// Finds the start offset and start-code length (3 or 4) of an Annex-B start code at or after `from`.
fn find_start_code(buf: &[u8], from: usize) -> Option<(usize, usize)> {
    let mut i = from;
    while i + 3 < buf.len() {
        if buf[i] == 0 && buf[i + 1] == 0 {
            if buf[i + 2] == 1 {
                return Some((i, 3));
            }
            if i + 4 <= buf.len() && buf[i + 2] == 0 && buf[i + 3] == 1 {
                return Some((i, 4));
            }
        }
        i += 1;
    }
    None
}

/// Pops one complete Annex-B NAL slice range `(start, end)` from `acc[cursor..]` without shifting memory.
fn next_h264_nal(acc: &[u8], cursor: &mut usize) -> Option<(usize, usize)> {
    let (s_pos, s_len) = find_start_code(acc, *cursor)?;
    let (e_pos, _) = find_start_code(acc, s_pos + s_len)?;
    *cursor = e_pos;
    let start = s_pos + s_len;
    if start >= e_pos { None } else { Some((start, e_pos)) }
}

fn spawn_h264_ffmpeg(ffmpeg: &str) -> std::io::Result<std::process::Child> {
    // Ultra-low-latency hardware path: DXGI Desktop Duplication (ddagrab) -> NVENC H.264 (zero-delay, no B-frames, native res).
    let mut cmd = std::process::Command::new(ffmpeg);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // HIGH_PRIORITY_CLASS (0x80) prevents fullscreen games from starving capture/encode pacing.
        cmd.creation_flags(0x00000080);
    }
    cmd.args([
            "-loglevel", "error",
            "-fflags", "nobuffer",
            "-flags", "low_delay",
            "-probesize", "32",
            "-analyzeduration", "0",
            "-filter_threads", "4",
            // Oversample at 120Hz then lock strictly to 60fps -> laser-even 16.6667ms frame pacing (fixes ddagrab=60 jitter).
            "-filter_complex", "ddagrab=framerate=120:draw_mouse=1,hwdownload,format=bgra,format=nv12,fps=60",
            "-c:v", "h264_nvenc",
            "-preset", "p1",
            "-tune", "ull",
            "-zerolatency", "1",
            "-delay", "0",
            "-rc-lookahead", "0",
            "-spatial-aq", "0",
            "-temporal-aq", "0",
            "-no-scenecut", "1",
            "-forced-idr", "1",
            "-bf", "0",
            "-g", "30",
            "-rc", "cbr",
            "-b:v", "45M",
            "-maxrate", "45M",
            "-bufsize", "1500k",
            "-flush_packets", "1",
            "-f", "h264",
            "-",
        ])
        .stdout(std::process::Stdio::piped())
        .spawn()
}

fn stream_screen_to_ipad() {
    let ffmpeg = find_ffmpeg();
    loop {
        let mut stream = match connect_ipad_over_usb(IPAD_VIDEO_PORT) {
            Ok(s) => s,
            Err(_) => {
                thread::sleep(Duration::from_millis(800));
                continue;
            }
        };
        println!("[VIDEO] DXGI+NVENC H.264 mirror connected (port {IPAD_VIDEO_PORT}, 120->60fps locked 45Mbps CBR).");

        // Keep TCP socket open across DXGI_ERROR_ACCESS_LOST (887a0026) restarts (Alt+Tab / fullscreen / UAC).
        let mut socket_alive = true;
        while socket_alive {
            let mut child = match spawn_h264_ffmpeg(&ffmpeg) {
                Ok(c) => c,
                Err(e) => {
                    eprintln!("[VIDEO] ffmpeg gagal dijalankan: {e}");
                    thread::sleep(Duration::from_secs(2));
                    continue;
                }
            };

            if let Some(mut stdout) = child.stdout.take() {
                let mut acc = Vec::with_capacity(512 * 1024);
                let mut cursor = 0usize;
                let mut tx_buf = Vec::with_capacity(256 * 1024);
                let mut chunk = [0u8; 65536];
                loop {
                    match stdout.read(&mut chunk) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            acc.extend_from_slice(&chunk[..n]);
                            tx_buf.clear();
                            while let Some((start, end)) = next_h264_nal(&acc, &mut cursor) {
                                // Coalesce [len][nal] into one TCP write to halve packet overhead at 120fps.
                                let nal = &acc[start..end];
                                tx_buf.extend_from_slice(&(nal.len() as u32).to_le_bytes());
                                tx_buf.extend_from_slice(nal);
                            }
                            if cursor == acc.len() {
                                acc.clear();
                                cursor = 0;
                            } else if cursor > 256 * 1024 {
                                acc.drain(..cursor);
                                cursor = 0;
                            }
                            if !tx_buf.is_empty()
                                && (stream.write_all(&tx_buf).is_err() || stream.flush().is_err())
                            {
                                socket_alive = false;
                                break;
                            }
                            if acc.len() > 8 * 1024 * 1024 {
                                acc.clear();
                                cursor = 0;
                            }
                        }
                    }
                }
            }
            let _ = child.kill();
            let _ = child.wait();
            if socket_alive {
                // Likely DXGI_ERROR_ACCESS_LOST (0x887A0026): respawn capture without dropping iPad mirror.
                println!("[VIDEO] Capture terputus sementara (mis. Alt+Tab / fullscreen), restart otomatis...");
                thread::sleep(Duration::from_millis(150));
            }
        }
        println!("[VIDEO] Screen mirror disconnected.");
    }
}

fn main() {
    println!("ipad-pad receiver (USB via usbmuxd -> SendInput, port {IPAD_PORT}, video {IPAD_VIDEO_PORT})");
    thread::spawn(stream_screen_to_ipad);
    let mut tried_filter_install = false;
    let mut fast_charge_applied = 0usize;
    loop {
        match connect_ipad_over_usb(IPAD_PORT) {
            Ok(mut stream) => {
                if fast_charge_applied == 0 {
                    fast_charge_applied = win::apply_apple_fast_charge(true);
                    if fast_charge_applied == 0 && !tried_filter_install {
                        tried_filter_install = true;
                        println!("[FAST CHARGE] Filter libusb0 belum aktif - memicu installer otomatis (UAC)...");
                        win::ensure_fast_charge_filter();
                    }
                }
                println!("[CONNECTED] iPad USB stream active (TCP_NODELAY, fast_charge_devices={fast_charge_applied}).");
                let mut buf = [0u8; PKT_LEN];
                let (mut rem_x, mut rem_y) = (0.0f32, 0.0f32);
                loop {
                    if let Err(e) = stream.read_exact(&mut buf) {
                        println!("[DISCONNECTED] {e}");
                        break;
                    }
                    if let Some(pkt) = decode_packet(&buf) {
                        handle_packet(pkt, &mut rem_x, &mut rem_y);
                    }
                }
                thread::sleep(Duration::from_millis(800));
            }
            Err(e) => {
                eprintln!("[WAITING] {e}");
                thread::sleep(Duration::from_millis(800));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_decode_gyro_and_button() {
        let mut raw = [0u8; PKT_LEN];
        raw[0] = PKT_GYRO;
        raw[1..5].copy_from_slice(&2.5f32.to_le_bytes());
        raw[5..9].copy_from_slice(&(-1.25f32).to_le_bytes());
        assert_eq!(decode_packet(&raw), Some(Packet::Gyro { dx: 2.5, dy: -1.25 }));

        let btn = [PKT_BUTTON, 0x57, 1, 0, 0, 0, 0, 0, 0, 0]; // 'W' down
        assert_eq!(decode_packet(&btn), Some(Packet::Button { code: 0x57, down: true }));
    }

    #[test]
    fn test_parse_usbmux_plist() {
        let sample = r#"<plist><dict><key>DeviceList</key><array><dict>
            <key>DeviceID</key><integer>7</integer>
            <key>Properties</key><dict><key>ConnectionType</key><string>USB</string></dict>
        </dict></array></dict></plist>"#;
        assert_eq!(parse_first_usb_device_id(sample), Some(7));

        let ok = "<plist><dict><key>MessageType</key><string>Result</string><key>Number</key><integer>0</integer></dict></plist>";
        assert_eq!(parse_mux_result_number(ok), Some(0));
    }

    #[test]
    fn test_port_be() {
        assert_eq!(u16::to_be(45678), 28338);
    }

    #[test]
    fn test_extract_h264_nal() {
        let buf = vec![0x00, 0x00, 0x00, 0x01, 0x67, 0xAA, 0xBB, 0x00, 0x00, 0x01, 0x68, 0xCC, 0x00, 0x00, 0x00, 0x01, 0x65];
        let mut cursor = 0;
        let (s1, e1) = next_h264_nal(&buf, &mut cursor).unwrap();
        assert_eq!(&buf[s1..e1], &[0x67, 0xAA, 0xBB]);
        let (s2, e2) = next_h264_nal(&buf, &mut cursor).unwrap();
        assert_eq!(&buf[s2..e2], &[0x68, 0xCC]);
        assert_eq!(next_h264_nal(&buf, &mut cursor), None);
        assert_eq!(&buf[cursor..], &[0x00, 0x00, 0x00, 0x01, 0x65]);
    }
}
