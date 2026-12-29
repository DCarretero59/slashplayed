# powermeter

Standalone Mac reader that polls an iPhone's `AppleSmartBattery` IORegistry entry every 5 seconds over
Wi-Fi through lockdown's `com.apple.mobile.diagnostics_relay` service, with no app running on the phone.

## What `idevice` supports

- `scripts/build-idevice.sh` pins `jkcoxson/idevice` `v0.1.68` (`d32c8189c51c2789496b0768039419c3705498c3`)
  and builds macOS with `MAC_FEATURES="usbmuxd remote_pairing rustcrypto"` (and iOS/visionOS with
  `tunnel_tcp_stack debug_proxy cryptexd mobile_image_mounter misagent core_device rustcrypto`). It does
  **not** currently enable `diagnostics_relay`.
- Upstream `idevice` `v0.1.68` includes `diagnostics_relay` in both the Rust crate
  (`idevice::services::diagnostics_relay::DiagnosticsRelayClient::ioregistry`) and the C FFI
  (`diagnostics_relay_client_connect` / `diagnostics_relay_client_ioregistry`).
- This standalone tool uses the Rust crate directly with `features = ["rustcrypto", "usbmuxd", "diagnostics_relay"]`
  so the companion build is untouched until we verify it works on the phone.

## Privacy and allowlist

`AppleSmartBattery` also contains serial numbers (`Serial`, `BatterySerialNumber`) and adapter metadata.
`extract_battery_sample` reads **only** `InstantAmperage`, `Amperage`, `Voltage`, `Temperature`, and
`IsCharging`, and drops every other key unread without cloning, formatting, or saving it. No `tracing`
subscriber is installed, and pairing records are never read, printed, or logged (macOS's `usbmuxd` hands
the existing pair record to `idevice` in memory only for lockdown's TLS handshake).

## Build and unit test (does not connect to any device)

```sh
(cd research/powermeter && rustup run 1.99.0 cargo test)
```

## One command to try it on a Wi-Fi-paired phone

```sh
(cd research/powermeter && rustup run 1.99.0 cargo run --release -- --interval 5)
```

Add `--udid <UDID>` if more than one Wi-Fi-paired iOS device is visible to `usbmuxd`.

## What could stop it working

1. **Wi-Fi pairing.** The phone must already be paired with this Mac over USB and have Wi-Fi syncing
   enabled (Finder's "Show this iPhone when on Wi-Fi" or Xcode Device Hub's "Connect via network") so
   macOS's `usbmuxd` lists it as `Connection::Network` and holds its lockdown pair record.
2. **iOS 27 limits.** iOS 17–27 has been moving services off lockdown onto RSD/CoreDevice tunnels.
   `com.apple.mobile.diagnostics_relay` over Wi-Fi lockdown can fail if the phone is locked, if trust has
   expired, if iOS 27 restricts `IORegistry`/`AppleSmartBattery` to USB or requires the RSD shim
   (`com.apple.mobile.diagnostics_relay.shim.remote`, behind `idevice`'s `rsd` feature), or if iOS puts
   Wi-Fi to sleep when the screen turns off.
