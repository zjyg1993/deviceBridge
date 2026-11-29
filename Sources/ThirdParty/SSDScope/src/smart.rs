use crate::disks::Health;
use std::{collections::BTreeMap, path::PathBuf};

pub fn helper_path() -> Option<PathBuf> {
    let executable = std::env::current_exe().ok()?;
    // Packaged executable first, then a local development build, then standard installations.
    let mut candidates = vec![
        executable.parent()?.join("smartctl"),
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("runtime/smartctl"),
    ];
    candidates.extend(
        [
            "/opt/homebrew/sbin/smartctl",
            "/opt/homebrew/bin/smartctl",
            "/usr/local/sbin/smartctl",
            "/usr/local/bin/smartctl",
        ]
        .map(PathBuf::from),
    );
    candidates.into_iter().find(|p| p.is_file())
}

pub fn parse_health(value: &serde_json::Value, exit_code: i32) -> Option<Health> {
    // Command/open/read errors are not health results. Bits 3–7 remain valid health warnings.
    if exit_code < 0 || exit_code & 7 != 0 {
        return None;
    }
    let passed = value
        .pointer("/smart_status/passed")
        .and_then(|v| v.as_bool());
    let nvme = value.get("nvme_smart_health_information_log");
    if passed.is_none() && nvme.is_none() && value.get("ata_smart_attributes").is_none() {
        return None;
    }
    let number = |pointer: &str| value.pointer(pointer).and_then(|v| v.as_f64());
    let mut raw = BTreeMap::new();
    if let Some(attributes) = value
        .pointer("/ata_smart_attributes/table")
        .and_then(|v| v.as_array())
    {
        for attr in attributes {
            if let (Some(name), Some(value)) = (
                attr.get("name").and_then(|v| v.as_str()),
                attr.pointer("/raw/value").and_then(|v| v.as_f64()),
            ) {
                raw.insert(name.into(), value);
            }
        }
    }
    if let Some(values) = nvme.and_then(|v| v.as_object()) {
        for (key, value) in values {
            if let Some(value) = value.as_f64() {
                raw.insert(key.clone(), value);
            }
        }
    }
    Some(Health {
        status: match passed {
            Some(true) => "Verified",
            Some(false) => "Failing",
            None => "Unknown",
        }
        .into(),
        temperature_c: number("/temperature/current")
            .or_else(|| number("/nvme_smart_health_information_log/temperature")),
        percentage_used: number("/nvme_smart_health_information_log/percentage_used")
            .filter(|v| (0.0..=255.0).contains(v)),
        power_on_hours: number("/power_on_time/hours")
            .or_else(|| number("/nvme_smart_health_information_log/power_on_hours")),
        power_cycles: number("/power_cycle_count")
            .or_else(|| number("/nvme_smart_health_information_log/power_cycles")),
        unsafe_shutdowns: number("/nvme_smart_health_information_log/unsafe_shutdowns"),
        media_errors: number("/nvme_smart_health_information_log/media_errors"),
        bytes_read: number("/nvme_smart_health_information_log/data_units_read")
            .map(|v| v * 512_000.0),
        bytes_written: number("/nvme_smart_health_information_log/data_units_written")
            .map(|v| v * 512_000.0),
        raw,
    })
}
