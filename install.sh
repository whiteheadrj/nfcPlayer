#!/usr/bin/env bash
# Installer for the NFC book audio player. Run ON THE RASPBERRY PI:
#   bash install.sh
set -euo pipefail

APP_DIR="$HOME/nfc-player"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "==> Installing packages (pcscd, ACR122U driver, pyscard, mpv, Bluetooth)..."
sudo apt-get update
sudo apt-get install -y pcscd pcsc-tools libacsccid1 python3-pyscard mpv \
  bluez rfkill libspa-0.2-bluetooth

echo "==> Blacklisting kernel NFC modules that conflict with the ACR122U..."
sudo tee /etc/modprobe.d/blacklist-acr122u.conf >/dev/null <<'EOF'
install nfc /bin/false
install pn533 /bin/false
install pn533_usb /bin/false
EOF
sudo modprobe -r pn533_usb pn533 nfc 2>/dev/null || true

echo "==> Enabling the PC/SC smartcard daemon..."
sudo systemctl enable --now pcscd

echo "==> Granting PC/SC access to background/boot sessions (polkit)..."
# Modern pcsc-lite (Debian trixie and newer) gates the daemon behind polkit,
# which only allows an active desktop session by default. A boot service is an
# inactive session and gets "SCardEstablishContext: Access denied" — which makes
# the player crash-loop on boot — without this rule.
sudo tee /etc/polkit-1/rules.d/49-pcscd.rules >/dev/null <<'EOF'
polkit.addRule(function(action, subject) {
  if (action.id == "org.debian.pcsc-lite.access_pcsc" ||
      action.id == "org.debian.pcsc-lite.access_card") {
    return polkit.Result.YES;
  }
});
EOF
sudo systemctl restart polkit pcscd 2>/dev/null || true

echo "==> Keeping logs across reboots..."
# Raspberry Pi OS keeps the journal in RAM only (40-rpi-volatile-storage.conf),
# so a reboot wipes the player's history. Persist it, capped to spare the SD card.
sudo mkdir -p /etc/systemd/journald.conf.d
sudo tee /etc/systemd/journald.conf.d/60-persistent-storage.conf >/dev/null <<'EOF'
[Journal]
Storage=persistent
SystemMaxUse=100M
EOF
sudo systemctl restart systemd-journald
sudo journalctl --flush  # move what's in RAM so far onto disk

echo "==> Enabling the InnoMaker HiFi DAC HAT (PCM5122)..."
# The HAT has no ID EEPROM, so its device-tree overlay (the Allo Boss one,
# per InnoMaker's manual) must be enabled by hand. Onboard audio is disabled
# so the DAC is the only analog output.
BOOT_CFG=/boot/firmware/config.txt
[ -f "$BOOT_CFG" ] || BOOT_CFG=/boot/config.txt
NEED_REBOOT=0
if ! grep -q "^dtoverlay=allo-boss-dac-pcm512x-audio" "$BOOT_CFG"; then
  sudo sed -i 's/^dtparam=audio=on/#dtparam=audio=on/' "$BOOT_CFG"
  echo "dtoverlay=allo-boss-dac-pcm512x-audio" | sudo tee -a "$BOOT_CFG" >/dev/null
  NEED_REBOOT=1
fi

echo "==> Enabling Bluetooth..."
sudo rfkill unblock bluetooth
sudo systemctl enable --now bluetooth
bluetoothctl power on >/dev/null 2>&1 || true

echo "==> Configuring audio: RCA out + Bluetooth headphones together..."
# A PipeWire "combine" sink copies audio to the DAC and to any connected
# Bluetooth headphones; WirePlumber is told to allow Bluetooth audio without
# an active login seat (the player runs headless at boot).
mkdir -p "$HOME/.config/pipewire/pipewire.conf.d" "$HOME/.config/wireplumber/wireplumber.conf.d"
cp "$SRC_DIR/bluetooth/rca-plus-bt.conf" "$HOME/.config/pipewire/pipewire.conf.d/"
cp "$SRC_DIR/bluetooth/bt-headless.conf" "$HOME/.config/wireplumber/wireplumber.conf.d/"
systemctl --user restart pipewire pipewire-pulse wireplumber 2>/dev/null || true

# Print the PipeWire ID of the first audio node whose properties match a
# pattern. Scans the whole Audio section: wpctl lists the combined sink under
# "Filters", not "Sinks".
sink_id() {
  for id in $(wpctl status 2>/dev/null | sed -n '/^Audio/,/^Video/p' \
              | grep -oE '[0-9]+\.' | tr -d '.'); do
    props="$(wpctl inspect "$id" 2>/dev/null)"
    if grep -q 'media.class = "Audio/Sink"' <<<"$props" && grep -q "$1" <<<"$props"; then
      echo "$id"; return
    fi
  done
}

# The ALSA devices take a few seconds to reappear after the restart.
for _ in $(seq 15); do
  [ -n "$(sink_id 'alsa.card_name = "BossDAC"')" ] && break
  sleep 1
done
DAC_ID="$(sink_id 'alsa.card_name = "BossDAC"')"
COMBO_ID="$(sink_id 'node.name = "rca_plus_bt"')"
if [ -n "$DAC_ID" ] && [ -n "$COMBO_ID" ]; then
  # RCA level lives on the DAC sink; the combined sink stays at 100% so it
  # doesn't scale the headphones down too. WirePlumber remembers both.
  wpctl set-volume "$DAC_ID" 0.3
  wpctl set-mute "$DAC_ID" 0
  wpctl set-volume "$COMBO_ID" 1.0
  wpctl set-mute "$COMBO_ID" 0
  wpctl set-default "$COMBO_ID"
  echo "    \"RCA + Bluetooth\" (sink $COMBO_ID) is now the default output; RCA at 30% volume."
else
  echo "    DAC not visible yet — it appears after the reboot below."
fi

echo "==> Installing the app to $APP_DIR..."
mkdir -p "$APP_DIR"
cp "$SRC_DIR/nfc_player.py" "$SRC_DIR/bluetooth/bt-pair.sh" "$SRC_DIR/bluetooth/bt-reconnect.sh" "$APP_DIR/"

echo "==> Installing the systemd user service..."
mkdir -p "$HOME/.config/systemd/user"
cp "$SRC_DIR/nfc-player.service" "$SRC_DIR/bluetooth/nfc-bt-reconnect.service" \
  "$HOME/.config/systemd/user/"
# Let the user service run without an active login session (e.g. after reboot).
sudo loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now nfc-player nfc-bt-reconnect
systemctl --user restart nfc-player nfc-bt-reconnect

echo
echo "Done! The player is running and will start automatically on boot."
if [ "$NEED_REBOOT" = 1 ]; then
  echo
  echo "  REBOOT REQUIRED to bring up the DAC HAT, then run 'bash install.sh'"
  echo "  once more (it's idempotent) to set it as the default output."
fi
echo
echo "  Logs:          journalctl --user-unit nfc-player -f"
echo "  Register tags: systemctl --user stop nfc-player"
echo "                 python3 $APP_DIR/nfc_player.py --register"
echo "                 systemctl --user start nfc-player"
echo "  Pair headphones: bash $APP_DIR/bt-pair.sh   (headphones in pairing mode)"
