#!/usr/bin/env bash
# Pair Bluetooth headphones with the Pi (one-time). Put the headphones in
# pairing mode, then run:
#   bash ~/nfc-player/bt-pair.sh            # scan and pick from a list
#   bash ~/nfc-player/bt-pair.sh AA:BB:...  # pair a known address
# After pairing, the nfc-bt-reconnect service reconnects them automatically
# whenever they're switched on.
set -uo pipefail

bluetoothctl power on >/dev/null

MAC="${1:-}"
# Keep discovery running in the background while we pick and pair — BlueZ
# forgets unpaired devices shortly after a scan stops.
bluetoothctl --timeout 90 scan on >/dev/null 2>&1 &
SCAN_PID=$!
trap 'kill $SCAN_PID 2>/dev/null' EXIT

if [ -z "$MAC" ]; then
  echo "Scanning for 15 seconds — make sure the headphones are in pairing mode..."
  sleep 15
  mapfile -t DEVICES < <(bluetoothctl devices | awk '$1 == "Device" {mac=$2; $1=$2=""; sub(/^  /, ""); print mac "  " $0}' \
                         | grep -vE '  ([0-9A-F]{2}-){5}[0-9A-F]{2}$')
  if [ ${#DEVICES[@]} -eq 0 ]; then
    echo "No named devices found. Is pairing mode on? Try again." >&2
    exit 1
  fi
  echo "Found:"
  for i in "${!DEVICES[@]}"; do printf '  %d) %s\n' $((i + 1)) "${DEVICES[$i]}"; done
  read -rp "Number to pair: " n
  MAC="$(awk '{print $1}' <<<"${DEVICES[$((n - 1))]}")"
else
  echo "Looking for $MAC..."
  sleep 8
fi

echo "Pairing $MAC..."
# Pair inside one interactive session with an agent registered. A one-shot
# `bluetoothctl pair` has no agent, so it pairs without bonding: no link key is
# stored and the headphones are forgotten as soon as they power off.
{
  echo "agent NoInputNoOutput"
  echo "default-agent"
  sleep 1
  echo "pair $MAC"
  sleep 15
  echo "trust $MAC"
  sleep 1
  echo "connect $MAC"
  sleep 8
  echo "quit"
} | bluetoothctl >/dev/null 2>&1

INFO="$(bluetoothctl info "$MAC")"
if ! grep -q "Bonded: yes" <<<"$INFO"; then
  echo "Pairing failed — make sure the headphones are in pairing mode and try again." >&2
  exit 1
fi
grep -q "Connected: yes" <<<"$INFO" || echo "Paired, but not connected yet — the reconnect service will retry."
echo
echo "Done. Audio now plays through RCA and $MAC together, and the headphones"
echo "will reconnect automatically whenever they're switched on."
