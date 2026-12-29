//! Standalone Wi-Fi battery power reader over lockdown's diagnostics relay.
//!
//! Connects through macOS's usbmuxd to a Wi-Fi-paired iOS device, queries IORegistry entry
//! `AppleSmartBattery` every 5 seconds, and prints ONLY a timestamp and the five allowlisted
//! fields (`InstantAmperage`, `Amperage`, `Voltage`, `Temperature`, `IsCharging`).
//!
//! Security rules:
//! - No tracing subscriber is ever installed (idevice's debug logs can carry muxer/pairing data).
//! - Pairing records are never read, printed, or logged by this program (usbmuxd hands them to
//!   idevice in memory only for the lockdown TLS handshake).
//! - All non-allowlisted IORegistry keys (serial numbers, adapter metadata) are dropped unread.

use std::env;
use std::process::ExitCode;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use idevice::IdeviceService;
use idevice::services::diagnostics_relay::DiagnosticsRelayClient;
use idevice::usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection};
use sp_powermeter::{extract_battery_sample, format_sample_line};

struct Args {
    interval_secs: u64,
    count: Option<u64>,
    udid: Option<String>,
    allow_usb: bool,
}

fn parse_args() -> Result<Args, String> {
    let mut args = Args {
        interval_secs: 5,
        count: None,
        udid: None,
        allow_usb: false,
    };
    let mut it = env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--interval" => {
                let v = it.next().ok_or("--interval requires seconds")?;
                args.interval_secs = v.parse::<u64>().map_err(|_| "invalid --interval")?;
                if args.interval_secs == 0 {
                    return Err("--interval must be >= 1".into());
                }
            }
            "--count" => {
                let v = it.next().ok_or("--count requires a number")?;
                args.count = Some(v.parse::<u64>().map_err(|_| "invalid --count")?);
            }
            "--udid" => {
                args.udid = Some(it.next().ok_or("--udid requires a device UDID")?);
            }
            "--allow-usb" => {
                args.allow_usb = true;
            }
            "-h" | "--help" => {
                return Err(
                    "usage: sp-powermeter [--interval 5] [--count N] [--udid UDID] [--allow-usb]"
                        .into(),
                );
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(args)
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let args = match parse_args() {
        Ok(a) => a,
        Err(msg) => {
            eprintln!("{msg}");
            return ExitCode::from(2);
        }
    };

    let mut mux = match UsbmuxdConnection::default().await {
        Ok(m) => m,
        Err(e) => {
            eprintln!("powermeter: could not connect to usbmuxd: {e}");
            return ExitCode::FAILURE;
        }
    };

    let devices = match mux.get_devices().await {
        Ok(d) => d,
        Err(e) => {
            eprintln!("powermeter: could not list devices from usbmuxd: {e}");
            return ExitCode::FAILURE;
        }
    };

    let matching: Vec<_> = devices
        .into_iter()
        .filter(|d| match (&d.connection_type, args.allow_usb) {
            (Connection::Network(_), _) => true,
            (Connection::Usb, true) => true,
            _ => false,
        })
        .filter(|d| match &args.udid {
            Some(want) => d.udid == *want,
            None => true,
        })
        .collect();

    let dev = match matching.len() {
        0 => {
            eprintln!(
                "powermeter: no matching {} device found via usbmuxd",
                if args.allow_usb { "Wi-Fi or USB" } else { "Wi-Fi" }
            );
            return ExitCode::FAILURE;
        }
        1 => &matching[0],
        n => {
            eprintln!("powermeter: {n} matching devices found; pass --udid to select one");
            return ExitCode::FAILURE;
        }
    };

    let provider = dev.to_provider(UsbmuxdAddr::default(), "sp-powermeter");
    let mut client = match DiagnosticsRelayClient::connect(&provider).await {
        Ok(c) => c,
        Err(e) => {
            eprintln!("powermeter: could not open lockdown diagnostics_relay: {e}");
            return ExitCode::FAILURE;
        }
    };

    let mut ticker = tokio::time::interval(Duration::from_secs(args.interval_secs));
    let mut taken: u64 = 0;

    loop {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {
                let _ = client.goodbye().await;
                break;
            }
            _ = ticker.tick() => {
                match client.ioregistry(None, Some("AppleSmartBattery"), None).await {
                    Ok(Some(dict)) => {
                        let sample = extract_battery_sample(&dict);
                        drop(dict);
                        println!("{}", format_sample_line(now_unix_secs(), &sample));
                    }
                    Ok(None) => {
                        eprintln!("powermeter: diagnostics_relay returned no AppleSmartBattery entry");
                    }
                    Err(e) => {
                        eprintln!("powermeter: ioregistry query failed: {e}");
                        return ExitCode::FAILURE;
                    }
                }
                taken += 1;
                if let Some(limit) = args.count && taken >= limit {
                    let _ = client.goodbye().await;
                    break;
                }
            }
        }
    }

    ExitCode::SUCCESS
}
