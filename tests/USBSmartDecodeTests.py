import json
import subprocess
import sys


def decode(helper, report):
    return subprocess.run(
        [helper, "decode"], input=json.dumps(report), text=True, capture_output=True
    )


def main(helper):
    model = "TEST ATA SSD"
    identity = bytearray(512)
    identity[0] = 0x40
    identity[164] = 1  # IDENTIFY word 82: SMART support
    identity[167] = 0x40  # Word 83: support flags are valid
    identity[170] = 1  # Word 85: SMART enabled
    identity[175] = 0x40  # Word 87: enabled flags are valid
    model_bytes = model.encode("ascii").ljust(40)
    identity[54:94] = bytes(model_bytes[index ^ 1] for index in range(40))

    attributes = bytearray(512)
    attributes[0] = 1  # SMART sector revision
    attributes[2:8] = bytes([194, 2, 0, 100, 100, 27])
    attributes[14:20] = bytes([192, 2, 0, 100, 100, 53])
    attributes[-1] = -sum(attributes[:-1]) % 256
    report = {
        "version": 1,
        "device": "disk9",
        "usb_registry_id": 4294967300,
        "captured_unix": 123456,
        "mode": "Sat16",
        "model": model,
        "identity_redacted_hex": identity.hex(),
        "smart_data_hex": attributes.hex(),
        "thresholds_hex": None,
        "status_sense_hex": None,
        "notes": [],
    }

    for flag in (True, False, 1, 0):
        result = decode(helper, dict(report, driver_reattached=flag))
        assert result.returncode == 0, (flag, result.stderr)
        snapshot = json.loads(result.stdout)
        assert snapshot["driver_reattached"] is bool(flag), snapshot
        assert snapshot["health"]["temperature_c"] == 27, snapshot
        assert "unsafe_shutdowns" not in snapshot["health"], snapshot
        warned = any(
            "USB driver restoration was not confirmed" in warning
            for warning in snapshot["warnings"]
        )
        assert warned is (not flag), snapshot

    for invalid in (None, "1", -1, 2, 0.5):
        result = decode(helper, dict(report, driver_reattached=invalid))
        assert result.returncode == 1 and not result.stdout, (invalid, result.stdout)

    model = "KINGSTON SA400S37480G"
    model_bytes = model.encode("ascii").ljust(40)
    identity[54:94] = bytes(model_bytes[index ^ 1] for index in range(40))
    result = decode(helper, dict(report, model=model, identity_redacted_hex=identity.hex(),
                                 driver_reattached=True))
    assert result.returncode == 0, result.stderr
    snapshot = json.loads(result.stdout)
    assert snapshot["health"]["unsafe_shutdowns"] == 53, snapshot
    print("USB SMART decoder tests passed")


if __name__ == "__main__":
    main(sys.argv[1])
