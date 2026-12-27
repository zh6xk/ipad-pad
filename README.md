# ipad-pad

Controller PUBG untuk iPad lewat **kabel USB (`usbmuxd` -> Rust -> `SendInput`)** dengan gyro 120 Hz & tombol UI yang bisa digeser.

## Cara pakai
1. Push folder ini ke repo GitHub → jalankan workflow **Build iOS IPA** → download `iPadPad-unsigned.ipa`.
2. Sideload `.ipa` ke iPad (AltStore / SideStore / Sideloadly).
3. Colok iPad ke PC lewat USB, buka app **iPadPad** di iPad.
4. Di PC jalankan:
   ```powershell
   cargo run --release
   ```
5. Tap **Edit** di iPad untuk geser posisi tombol (tersimpan otomatis).
