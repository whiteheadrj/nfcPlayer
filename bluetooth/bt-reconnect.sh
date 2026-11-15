#!/usr/bin/env bash
# Keep paired + trusted Bluetooth headphones connected. Many headphones don't
# reconnect to the Pi on their own when switched on — they wait for the host —
# so every BT_RECONNECT_SECONDS this tries to connect each trusted audio device
# that isn't connected. While the headphones are off it's a harmless no-op.
# Pair headphones once with bt-pair.sh. Runs as the nfc-bt-reconnect service.

INTERVAL="${BT_RECONNECT_SECONDS:-20}"

while true; do
  if ! bluetoothctl show 2>/dev/null | grep -q "Powered: yes"; then
    bluetoothctl power on >/dev/null 2>&1
  fi
  for mac in $(bluetoothctl devices Trusted 2>/dev/null | awk '$1 == "Device" {print $2}'); do
    info="$(bluetoothctl info "$mac" 2>/dev/null)"
    grep -q "Paired: yes" <<<"$info" || continue
    grep -q "Connected: yes" <<<"$info" && continue
    grep -q "UUID: Audio Sink" <<<"$info" || continue
    name="$(sed -n 's/^\s*Name: //p' <<<"$info")"
    if bluetoothctl --timeout 15 connect "$mac" 2>/dev/null | grep -q "Connection successful"; then
      echo "Connected $name ($mac)"
    fi
  done
  sleep "$INTERVAL"
done
