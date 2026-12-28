#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod backend;

use backend::{AppStatus, SharedState, StreamSettings};
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tauri::State;

#[tauri::command]
fn get_status(state: State<Arc<SharedState>>) -> AppStatus {
    state.snapshot()
}

#[tauri::command]
fn set_streaming(enabled: bool, state: State<Arc<SharedState>>) -> AppStatus {
    state.streaming.store(enabled, Ordering::Relaxed);
    if let Ok(mut s) = state.settings.lock() {
        s.streaming = enabled;
    }
    state.log(if enabled { "Streaming enabled." } else { "Streaming paused." });
    state.snapshot()
}

#[tauri::command]
fn update_settings(new_settings: StreamSettings, state: State<Arc<SharedState>>) -> AppStatus {
    let mut fc_changed = false;
    let mut stream_changed = false;
    if let Ok(mut s) = state.settings.lock() {
        if s.fast_charge != new_settings.fast_charge {
            fc_changed = true;
        }
        if s.fps != new_settings.fps
            || s.bitrate_mbps != new_settings.bitrate_mbps
            || s.preset != new_settings.preset
        {
            stream_changed = true;
        }
        *s = new_settings.clone();
    }
    state.streaming.store(new_settings.streaming, Ordering::Relaxed);
    if fc_changed {
        let count = backend::win::apply_apple_fast_charge(new_settings.fast_charge);
        state.fast_charge_devices.store(count as u32, Ordering::Relaxed);
        state.log(format!("Fast charge {} (devices={count}).", if new_settings.fast_charge { "ON" } else { "OFF" }));
    }
    if stream_changed {
        state.restart_video.store(true, Ordering::Relaxed);
    }
    state.snapshot()
}

#[tauri::command]
fn install_fast_charge(state: State<Arc<SharedState>>) -> AppStatus {
    let ok = backend::win::ensure_fast_charge_filter();
    state.log(if ok {
        "Fast Charge installer launched (check UAC prompt)."
    } else {
        "install_fast_charge_filter.ps1 not found."
    });
    state.snapshot()
}

#[tauri::command]
fn open_url(url: String) {
    if url.starts_with("https://") {
        #[cfg(windows)]
        let _ = std::process::Command::new("cmd").args(["/C", "start", "", &url]).spawn();
    }
}

fn main() {
    let state = SharedState::new();
    backend::start_backend_threads(state.clone());

    tauri::Builder::default()
        .manage(state)
        .invoke_handler(tauri::generate_handler![
            get_status,
            set_streaming,
            update_settings,
            install_fast_charge,
            open_url
        ])
        .run(tauri::generate_context!())
        .expect("failed to run iPadPad desktop UI");
}
