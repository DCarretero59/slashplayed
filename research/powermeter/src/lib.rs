//! Allowlisted battery-telemetry extractor for AppleSmartBattery IORegistry replies.
//!
//! An AppleSmartBattery IORegistry dictionary also contains device and battery serial numbers and
//! adapter metadata. This module reads ONLY the five allowlisted numeric/boolean keys and drops
//! every other key unread without cloning, formatting, or logging it.

use plist::{Dictionary, Value};

/// The five allowlisted fields from IORegistry entry `AppleSmartBattery`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct BatterySample {
    /// Instantaneous battery current in mA (negative while discharging).
    pub instant_amperage: Option<i64>,
    /// Smoothed/average battery current in mA (negative while discharging).
    pub amperage: Option<i64>,
    /// Battery voltage in mV.
    pub voltage: Option<i64>,
    /// Battery temperature in centi-degrees Celsius (e.g. 3120 = 31.20 C).
    pub temperature: Option<i64>,
    /// Whether the battery is currently charging.
    pub is_charging: Option<bool>,
}

fn plist_i64(val: Option<&Value>) -> Option<i64> {
    let v = val?;
    v.as_signed_integer()
        .or_else(|| v.as_unsigned_integer().map(|u| u as i64))
}

fn plist_bool(val: Option<&Value>) -> Option<bool> {
    val?.as_boolean()
}

/// Extracts ONLY the five allowlisted fields from an `AppleSmartBattery` IORegistry dictionary.
/// Everything else in `dict` is never iterated, read, or formatted.
pub fn extract_battery_sample(dict: &Dictionary) -> BatterySample {
    BatterySample {
        instant_amperage: plist_i64(dict.get("InstantAmperage")),
        amperage: plist_i64(dict.get("Amperage")),
        voltage: plist_i64(dict.get("Voltage")),
        temperature: plist_i64(dict.get("Temperature")),
        is_charging: plist_bool(dict.get("IsCharging")),
    }
}

/// Parses a full `com.apple.mobile.diagnostics_relay` `IORegistry` reply plist and returns only
/// the allowlisted fields, dropping the rest of the reply unread.
pub fn parse_diagnostics_reply(reply: Dictionary) -> Result<BatterySample, &'static str> {
    match reply.get("Status").and_then(Value::as_string) {
        Some("Success") => {}
        _ => return Err("diagnostics relay did not return Status=Success"),
    }
    let ioreg = reply
        .get("Diagnostics")
        .and_then(Value::as_dictionary)
        .and_then(|d| d.get("IORegistry"))
        .and_then(Value::as_dictionary)
        .ok_or("missing Diagnostics.IORegistry dictionary")?;
    Ok(extract_battery_sample(ioreg))
}

fn fmt_opt_i64(v: Option<i64>) -> String {
    match v {
        Some(n) => n.to_string(),
        None => "?".to_string(),
    }
}

fn fmt_opt_bool(v: Option<bool>) -> &'static str {
    match v {
        Some(true) => "true",
        Some(false) => "false",
        None => "?",
    }
}

/// Formats one sample line containing ONLY the Unix timestamp (seconds) and the five allowlisted
/// fields.
pub fn format_sample_line(unix_secs: u64, sample: &BatterySample) -> String {
    format!(
        "{unix_secs} InstantAmperage={} Amperage={} Voltage={} Temperature={} IsCharging={}",
        fmt_opt_i64(sample.instant_amperage),
        fmt_opt_i64(sample.amperage),
        fmt_opt_i64(sample.voltage),
        fmt_opt_i64(sample.temperature),
        fmt_opt_bool(sample.is_charging),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn made_up_reply() -> Dictionary {
        let mut adapter = Dictionary::new();
        adapter.insert("SerialString".into(), Value::String("FAKE-ADAPTER-SERIAL-999".into()));

        let mut ioreg = Dictionary::new();
        ioreg.insert("InstantAmperage".into(), Value::Integer((-1120i64).into()));
        ioreg.insert("Amperage".into(), Value::Integer((-1085i64).into()));
        ioreg.insert("Voltage".into(), Value::Integer(3924u64.into()));
        ioreg.insert("Temperature".into(), Value::Integer(3210u64.into()));
        ioreg.insert("IsCharging".into(), Value::Boolean(false));
        // Sensitive fields that must be dropped unread and never appear in output.
        ioreg.insert("Serial".into(), Value::String("FAKE-BATT-SERIAL-12345".into()));
        ioreg.insert(
            "BatterySerialNumber".into(),
            Value::String("FAKE-BATT-SN-67890".into()),
        );
        ioreg.insert(
            "ManufacturerData".into(),
            Value::Data(b"SENSITIVE-RAW-BYTES".to_vec()),
        );
        ioreg.insert("AdapterDetails".into(), Value::Dictionary(adapter));

        let mut diagnostics = Dictionary::new();
        diagnostics.insert("IORegistry".into(), Value::Dictionary(ioreg));

        let mut reply = Dictionary::new();
        reply.insert("Status".into(), Value::String("Success".into()));
        reply.insert("Diagnostics".into(), Value::Dictionary(diagnostics));
        reply
    }

    #[test]
    fn extracts_only_allowlisted_fields_from_reply() {
        let sample = parse_diagnostics_reply(made_up_reply()).expect("valid reply");
        assert_eq!(
            sample,
            BatterySample {
                instant_amperage: Some(-1120),
                amperage: Some(-1085),
                voltage: Some(3924),
                temperature: Some(3210),
                is_charging: Some(false),
            }
        );

        let line = format_sample_line(1_798_530_000, &sample);
        assert_eq!(
            line,
            "1798530000 InstantAmperage=-1120 Amperage=-1085 Voltage=3924 Temperature=3210 IsCharging=false"
        );
        assert!(!line.contains("FAKE-"));
        assert!(!line.contains("Serial"));
        assert!(!line.contains("SENSITIVE"));
        assert!(!line.contains("Adapter"));
    }

    #[test]
    fn handles_unsigned_twos_complement_negative_current() {
        // IORegistry on 64-bit iOS sometimes encodes negative mA as unsigned 64-bit two's complement.
        let mut ioreg = Dictionary::new();
        ioreg.insert(
            "InstantAmperage".into(),
            Value::Integer(((-1120i64) as u64).into()),
        );
        ioreg.insert("Amperage".into(), Value::Integer(((-950i64) as u64).into()));
        ioreg.insert("Voltage".into(), Value::Integer(4010u64.into()));
        ioreg.insert("Temperature".into(), Value::Integer(2980u64.into()));
        ioreg.insert("IsCharging".into(), Value::Boolean(true));

        let sample = extract_battery_sample(&ioreg);
        assert_eq!(sample.instant_amperage, Some(-1120));
        assert_eq!(sample.amperage, Some(-950));
        assert_eq!(sample.voltage, Some(4010));
        assert_eq!(sample.temperature, Some(2980));
        assert_eq!(sample.is_charging, Some(true));
    }

    #[test]
    fn missing_fields_render_as_question_mark() {
        let ioreg = Dictionary::new();
        let sample = extract_battery_sample(&ioreg);
        let line = format_sample_line(1_798_530_005, &sample);
        assert_eq!(
            line,
            "1798530005 InstantAmperage=? Amperage=? Voltage=? Temperature=? IsCharging=?"
        );
    }

    #[test]
    fn rejects_non_success_reply() {
        let mut reply = Dictionary::new();
        reply.insert("Status".into(), Value::String("Failure".into()));
        assert!(parse_diagnostics_reply(reply).is_err());
    }
}
