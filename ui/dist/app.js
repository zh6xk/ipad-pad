const invoke = window.__TAURI__?.core?.invoke;

const el = (id) => document.getElementById(id);

let draftSettings = {
  streaming: true,
  fps: 120,
  bitrate_mbps: 24,
  preset: "p1",
  fast_charge: true,
};
let settingsDirty = false;

function renderStatus(s) {
  if (!s) return;
  el("pcName").textContent = s.pc_name || "PC";
  const connected = s.input_connected || s.video_connected;

  el("statusDot").classList.toggle("live", connected);
  el("targetSlot").classList.toggle("connected", s.video_connected);
  el("targetLabel").classList.toggle("muted", !connected);

  if (s.video_connected) {
    el("statusText").textContent = "Streaming live over USB";
    el("heroTitle").textContent = "Connected & ready";
    el("heroSub").textContent = `Mirroring native screen at ${s.settings.fps} fps · ${s.settings.bitrate_mbps} Mbps (${s.settings.preset}).`;
    el("liveMeta").textContent = `${s.settings.fps} fps`;
  } else if (s.input_connected) {
    el("statusText").textContent = "USB controller connected";
    el("heroTitle").textContent = s.streaming ? "Starting screen mirror…" : "Streaming paused";
    el("heroSub").textContent = s.streaming
      ? "Controller & gyro active. Waiting for video tunnel."
      : "Controller & gyro active. Flip Streaming ON to mirror.";
  } else {
    el("statusText").textContent = "Ready for your iPad / iPhone";
    el("heroTitle").textContent = "Ready when you are";
    el("heroSub").textContent = "Open iPadPad on your iPad or iPhone while connected over USB.";
  }

  if (!settingsDirty) {
    el("toggleStreaming").checked = !!s.streaming;
    draftSettings = { ...s.settings };
    syncSettingsUI();
  }
  el("fcHint").textContent = `Active fast-charge devices: ${s.fast_charge_devices}`;
  el("logBox").textContent = (s.logs || []).slice(-12).join("\n") || "No events yet.";
}

function syncSettingsUI() {
  document.querySelectorAll("#fpsGroup button").forEach((b) => {
    b.classList.toggle("active", Number(b.dataset.fps) === Number(draftSettings.fps));
  });
  document.querySelectorAll("#presetGroup button").forEach((b) => {
    b.classList.toggle("active", b.dataset.preset === draftSettings.preset);
  });
  el("bitrateRange").value = draftSettings.bitrate_mbps;
  el("bitrateVal").textContent = `${draftSettings.bitrate_mbps} Mbps`;
  el("toggleFC").checked = !!draftSettings.fast_charge;
}

async function poll() {
  if (!invoke) return;
  try {
    const status = await invoke("get_status");
    renderStatus(status);
  } catch (e) {
    el("statusText").textContent = `Backend error: ${e}`;
  }
}

el("toggleStreaming").addEventListener("change", async (e) => {
  if (!invoke) return;
  const status = await invoke("set_streaming", { enabled: e.target.checked });
  renderStatus(status);
});

function openModal(id) {
  if (id === "settingsModal") {
    settingsDirty = false;
    syncSettingsUI();
  }
  el(id).classList.remove("hidden");
}

function closeModal(id) {
  settingsDirty = false;
  el(id).classList.add("hidden");
}

el("btnSettings").addEventListener("click", () => openModal("settingsModal"));
el("btnSettingsTop").addEventListener("click", () => openModal("settingsModal"));
el("btnHelp").addEventListener("click", () => openModal("helpModal"));
el("btnTroubleshoot").addEventListener("click", () => openModal("helpModal"));

document.querySelectorAll("[data-close]").forEach((b) => {
  b.addEventListener("click", () => closeModal(b.dataset.close));
});

document.querySelectorAll("#fpsGroup button").forEach((b) => {
  b.addEventListener("click", () => {
    draftSettings.fps = Number(b.dataset.fps);
    settingsDirty = true;
    syncSettingsUI();
  });
});

document.querySelectorAll("#presetGroup button").forEach((b) => {
  b.addEventListener("click", () => {
    draftSettings.preset = b.dataset.preset;
    settingsDirty = true;
    syncSettingsUI();
  });
});

el("bitrateRange").addEventListener("input", (e) => {
  draftSettings.bitrate_mbps = Number(e.target.value);
  el("bitrateVal").textContent = `${draftSettings.bitrate_mbps} Mbps`;
  settingsDirty = true;
});

el("toggleFC").addEventListener("change", (e) => {
  draftSettings.fast_charge = e.target.checked;
  settingsDirty = true;
});

el("btnApply").addEventListener("click", async () => {
  if (!invoke) return;
  draftSettings.streaming = el("toggleStreaming").checked;
  const status = await invoke("update_settings", { newSettings: draftSettings });
  settingsDirty = false;
  renderStatus(status);
  closeModal("settingsModal");
});

el("btnInstallFC").addEventListener("click", async () => {
  if (!invoke) return;
  const status = await invoke("install_fast_charge");
  renderStatus(status);
});

el("btnGitHub").addEventListener("click", () => {
  if (!invoke) return;
  invoke("open_url", { url: "https://github.com/zh6xk/ipad-pad" });
});

poll();
setInterval(poll, 1000);
