use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const USBMUX_ADDR: &str = "127.0.0.1:27015";
const IPAD_PORT: u16 = 45678;
const IPAD_VIDEO_PORT: u16 = 45679;

const PKT_LEN: usize = 10;
const PKT_HEARTBEAT: u8 = 0;
const PKT_GYRO: u8 = 1;
const PKT_BUTTON: u8 = 2;

const ACT_FIRE: u8 = 1;
const ACT_ADS: u8 = 2;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StreamSettings {
    pub streaming: bool,
    pub fps: u32,        // 60, 90, 120
    pub bitrate_mbps: u32, // 15..45
    pub preset: String,  // "p1", "p2", "p3"
    pub fast_charge: bool,
}

impl Default for StreamSettings {
    fn default() -> Self {
        Self {
            streaming: true,
            fps: 120,
            bitrate_mbps: 24,
            preset: "p1".to_string(),
            fast_charge: true,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct AppStatus {
    pub pc_name: String,
    pub input_connected: bool,
    pub video_connected: bool,
    pub streaming: bool,
    pub fast_charge_devices: usize,
    pub settings: StreamSettings,
    pub logs: Vec<String>,
}

pub struct SharedState {
    pub pc_name: String,
    pub input_connected: AtomicBool,
    pub video_connected: AtomicBool,
    pub streaming: AtomicBool,
    pub restart_video: AtomicBool,
    pub fast_charge_devices: AtomicU32,
    pub settings: Mutex<StreamSettings>,
    pub logs: Mutex<VecDeque<String>>,
}

impl SharedState {
    pub fn new() -> Arc<Self> {
        let pc_name = std::env::var("COMPUTERNAME")
            .or_else(|_| std::env::var("HOSTNAME"))
            .unwrap_or_else(|_| "PC".to_string())
            .to_lowercase();
        let state = Arc::new(Self {
            pc_name,
            input_connected: AtomicBool::new(false),
            video_connected: AtomicBool::new(false),
            streaming: AtomicBool::new(true),
            restart_video: AtomicBool::new(false),
            fast_charge_devices: AtomicU32::new(0),
            settings: Mutex::new(StreamSettings::default()),
            logs: Mutex::new(VecDeque::with_capacity(80)),
        });
        state.log("iPadPad desktop engine ready.");
        state
    }

    pub fn log(&self, msg: impl Into<String>) {
        let secs = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs() % 86400)
            .unwrap_or(0);
        let h = secs / 3600;
        let m = (secs % 3600) / 60;
        let s = secs % 60;
        let line = format!("[{h:02}:{m:02}:{s:02}] {}", msg.into());
        if let Ok(mut logs) = self.logs.lock() {
            if logs.len() >= 60 {
                logs.pop_front();
            }
            logs.push_back(line);
        }
    }

    pub fn snapshot(&self) -> AppStatus {
        let settings = self.settings.lock().map(|s| s.clone()).unwrap_or_default();
        let logs = self
            .logs
            .lock()
            .map(|l| l.iter().cloned().collect())
            .unwrap_or_default();
        AppStatus {
            pc_name: self.pc_name.clone(),
            input_connected: self.input_connected.load(Ordering::Relaxed),
            video_connected: self.video_connected.load(Ordering::Relaxed),
            streaming: self.streaming.load(Ordering::Relaxed),
            fast_charge_devices: self.fast_charge_devices.load(Ordering::Relaxed) as usize,
            settings,
            logs,
        }
    }
}

#[cfg(windows)]
pub mod win {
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

    pub fn ensure_fast_charge_filter() -> bool {
        let candidates = [
            std::path::PathBuf::from(r"E:\AI\ipad-pad\install_fast_charge_filter.ps1"),
            std::path::PathBuf::from("install_fast_charge_filter.ps1"),
        ];
        if let Some(script) = candidates.into_iter().find(|p| p.exists()) {
            return std::process::Command::new("powershell")
                .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"])
                .arg(script)
                .spawn()
                .is_ok();
        }
        false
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
        _pad: [u8; 32],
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
pub mod win {
    pub fn apply_apple_fast_charge(_enabled: bool) -> usize { 0 }
    pub fn ensure_fast_charge_filter() -> bool { false }
    pub fn mouse_move(_dx: i32, _dy: i32) {}
    pub fn mouse_button(_action: u8, _down: bool) {}
    pub fn key(_vk: u16, _down: bool) {}
}

fn send_mux_plist(stream: &mut TcpStream, tag: u32, xml: &str) -> io::Result<()> {
    let body = xml.as_bytes();
    let total_len = (16 + body.len()) as u32;
    let mut header = [0u8; 16];
    header[0..4].copy_from_slice(&total_len.to_le_bytes());
    header[4..8].copy_from_slice(&1u32.to_le_bytes());
    header[8..12].copy_from_slice(&8u32.to_le_bytes());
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
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no USB iOS device found"))?;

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
            format!("usbmux connect failed (result={other:?})"),
        )),
    }
}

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

fn find_ffmpeg() -> String {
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

fn extract_h264_nal(acc: &mut Vec<u8>) -> Option<Vec<u8>> {
    let (s_pos, s_len) = find_start_code(acc, 0)?;
    let (e_pos, _) = find_start_code(acc, s_pos + s_len)?;
    let nal = acc[s_pos + s_len..e_pos].to_vec();
    acc.drain(..e_pos);
    if nal.is_empty() { None } else { Some(nal) }
}

fn spawn_h264_ffmpeg(ffmpeg: &str, cfg: &StreamSettings) -> io::Result<std::process::Child> {
    let fps = cfg.fps.clamp(30, 120);
    let gop = (fps / 2).max(15).to_string();
    let bitrate = cfg.bitrate_mbps.clamp(8, 50);
    let maxrate = (bitrate + 10).min(60);
    let bv = format!("{bitrate}M");
    let mr = format!("{maxrate}M");
    let filter = format!("ddagrab=framerate={fps}:draw_mouse=1,hwdownload,format=bgra,format=nv12");
    let preset = match cfg.preset.as_str() {
        "p2" => "p2",
        "p3" => "p3",
        _ => "p1",
    };

    let mut cmd = std::process::Command::new(ffmpeg);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
    }
    cmd.args([
        "-loglevel", "error",
        "-fflags", "nobuffer",
        "-flags", "low_delay",
        "-probesize", "32",
        "-analyzeduration", "0",
        "-filter_threads", "4",
        "-filter_complex", &filter,
        "-c:v", "h264_nvenc",
        "-preset", preset,
        "-tune", "ull",
        "-zerolatency", "1",
        "-delay", "0",
        "-rc-lookahead", "0",
        "-spatial-aq", "0",
        "-temporal-aq", "0",
        "-no-scenecut", "1",
        "-forced-idr", "1",
        "-bf", "0",
        "-g", &gop,
        "-rc", "vbr",
        "-cq", "22",
        "-b:v", &bv,
        "-maxrate", &mr,
        "-bufsize", "1500k",
        "-flush_packets", "1",
        "-f", "h264",
        "-",
    ])
    .stdout(std::process::Stdio::piped())
    .spawn()
}

pub fn start_backend_threads(state: Arc<SharedState>) {
    let input_state = state.clone();
    thread::spawn(move || {
        loop {
            match connect_ipad_over_usb(IPAD_PORT) {
                Ok(mut stream) => {
                    let fc_enabled = input_state.settings.lock().map(|s| s.fast_charge).unwrap_or(true);
                    let fc = if fc_enabled { win::apply_apple_fast_charge(true) } else { 0 };
                    input_state.fast_charge_devices.store(fc as u32, Ordering::Relaxed);
                    input_state.input_connected.store(true, Ordering::Relaxed);
                    input_state.log(format!("USB controller connected (fast_charge={fc})."));

                    let mut buf = [0u8; PKT_LEN];
                    let (mut rem_x, mut rem_y) = (0.0f32, 0.0f32);
                    loop {
                        if stream.read_exact(&mut buf).is_err() {
                            break;
                        }
                        if let Some(pkt) = decode_packet(&buf) {
                            handle_packet(pkt, &mut rem_x, &mut rem_y);
                        }
                    }
                    input_state.input_connected.store(false, Ordering::Relaxed);
                    input_state.log("USB controller disconnected.");
                }
                Err(_) => {
                    input_state.input_connected.store(false, Ordering::Relaxed);
                    thread::sleep(Duration::from_millis(800));
                }
            }
        }
    });

    let video_state = state;
    thread::spawn(move || {
        let ffmpeg = find_ffmpeg();
        loop {
            if !video_state.streaming.load(Ordering::Relaxed) {
                video_state.video_connected.store(false, Ordering::Relaxed);
                thread::sleep(Duration::from_millis(300));
                continue;
            }
            let mut stream = match connect_ipad_over_usb(IPAD_VIDEO_PORT) {
                Ok(s) => s,
                Err(_) => {
                    video_state.video_connected.store(false, Ordering::Relaxed);
                    thread::sleep(Duration::from_millis(800));
                    continue;
                }
            };
            video_state.video_connected.store(true, Ordering::Relaxed);
            let cfg_snap = video_state.settings.lock().map(|s| s.clone()).unwrap_or_default();
            video_state.log(format!("Mirror connected ({} fps, {} Mbps, {}).", cfg_snap.fps, cfg_snap.bitrate_mbps, cfg_snap.preset));

            let mut socket_alive = true;
            while socket_alive && video_state.streaming.load(Ordering::Relaxed) {
                video_state.restart_video.store(false, Ordering::Relaxed);
                let cfg = video_state.settings.lock().map(|s| s.clone()).unwrap_or_default();
                let mut child = match spawn_h264_ffmpeg(&ffmpeg, &cfg) {
                    Ok(c) => c,
                    Err(e) => {
                        video_state.log(format!("ffmpeg error: {e}"));
                        thread::sleep(Duration::from_secs(2));
                        continue;
                    }
                };

                if let Some(mut stdout) = child.stdout.take() {
                    let mut acc = Vec::with_capacity(512 * 1024);
                    let mut tx_buf = Vec::with_capacity(256 * 1024);
                    let mut chunk = [0u8; 32768];
                    loop {
                        if !video_state.streaming.load(Ordering::Relaxed)
                            || video_state.restart_video.load(Ordering::Relaxed)
                        {
                            break;
                        }
                        match stdout.read(&mut chunk) {
                            Ok(0) | Err(_) => break,
                            Ok(n) => {
                                acc.extend_from_slice(&chunk[..n]);
                                tx_buf.clear();
                                while let Some(nal) = extract_h264_nal(&mut acc) {
                                    tx_buf.extend_from_slice(&(nal.len() as u32).to_le_bytes());
                                    tx_buf.extend_from_slice(&nal);
                                }
                                if !tx_buf.is_empty()
                                    && (stream.write_all(&tx_buf).is_err() || stream.flush().is_err())
                                {
                                    socket_alive = false;
                                    break;
                                }
                                if acc.len() > 8 * 1024 * 1024 {
                                    acc.clear();
                                }
                            }
                        }
                    }
                }
                let _ = child.kill();
                let _ = child.wait();
                if socket_alive && video_state.streaming.load(Ordering::Relaxed) {
                    if video_state.restart_video.load(Ordering::Relaxed) {
                        video_state.log("Applying new stream settings...");
                    } else {
                        video_state.log("Capture reset (Alt+Tab/fullscreen) — auto-restarting.");
                    }
                    thread::sleep(Duration::from_millis(120));
                }
            }
            video_state.video_connected.store(false, Ordering::Relaxed);
            video_state.log("Mirror disconnected.");
        }
    });
}
