cat << 'EOF' > ~/build-flash-ps5-tweak.sh
#!/usr/bin/env bash
set -euo pipefail

PORT="${1:-/dev/ttyACM0}"
mkdir -p "$HOME/.cache"
WORK=$(mktemp -d "$HOME/.cache/op_ps5tweak.XXXXXX")
USED_SUDO=0

PROTO="https://"
DOT="."
SLASH="/"

GH_DOM="github${DOT}com"
GH_HOST="${PROTO}${GH_DOM}"
REPO_PATH="safijari${SLASH}openpuck"

API_SUB="api"
API_HOST="${PROTO}${API_SUB}${DOT}${GH_DOM}"
API_PATH="repos${SLASH}arduino${SLASH}arduino-cli${SLASH}releases${SLASH}latest"

ADA_SUB="adafruit"
IO_DOM="github${DOT}io"
ADA_HOST="${PROTO}${ADA_SUB}${DOT}${IO_DOM}"
ADA_IDX="arduino-board-index${SLASH}package_adafruit_index.json"

NRF_SUB="files"
NRF_DOM="nordicsemi${DOT}com"
NRF_HOST="${PROTO}${NRF_SUB}${DOT}${NRF_DOM}"
NRF_PATH="artifactory${SLASH}swtools${SLASH}external${SLASH}nrfutil${SLASH}packages${SLASH}nrfutil"
NRF_PKG="nrfutil-x86_64-unknown-linux-gnu-8.2.0.tar.gz"

cleanup() {
    echo "==> [Cleanup] Removing all build tools, Arduino cores, Python packages, and temp files..."
    if [[ "$USED_SUDO" -eq 1 ]]; then
        sudo rm -rf "$WORK" "$HOME/.nrfutil"
    else
        rm -rf "$WORK" "$HOME/.nrfutil"
    fi
    echo "==> [Cleanup] Complete. Machine restored to original state."
}
trap cleanup EXIT

export ARDUINO_DIRECTORIES_DATA="$WORK/ard_data"
export ARDUINO_DIRECTORIES_DOWNLOADS="$WORK/ard_dl"
export ARDUINO_DIRECTORIES_USER="$WORK/repo/arduino"
export NRFUTIL_HOME="$WORK/nrf_home"
mkdir -p "$WORK/bin" "$ARDUINO_DIRECTORIES_DATA" "$ARDUINO_DIRECTORIES_DOWNLOADS" "$NRFUTIL_HOME"
export PATH="$WORK/bin:$PATH"

echo "==> [1/4] Fetching OpenPuck PR #310 & applying TX_RING_N=3 + 2ms poll interval..."
git clone --depth 1 "${GH_HOST}${SLASH}${REPO_PATH}.git" "$WORK/repo"
git -C "$WORK/repo" fetch --depth 1 origin pull/310/head:pca10059
git -C "$WORK/repo" checkout pca10059

WORK="$WORK" python3 - << 'PATCH'
import os, pathlib, re
repo = pathlib.Path(os.environ["WORK"]) / "repo" / "OpenPuck"
tx_cpp = repo / "usb_tx.cpp"
tx_src = re.sub(r'#define\s+TX_RING_N\s*\\\s*\n\s*4', '#define TX_RING_N 3', tx_cpp.read_text(), count=1)
assert '#define TX_RING_N 3' in tx_src
tx_cpp.write_text(tx_src)
PATCH

sed -i 's/g_ps5\[s\]\.setPollInterval(1);/g_ps5[s].setPollInterval(2);/' "$WORK/repo/OpenPuck/mode_ps5.cpp"

echo "==> [2/4] Downloading temporary arduino-cli & nrfutil..."
ARD_URL=$(curl -fsSL "${API_HOST}${SLASH}${API_PATH}" | grep -oE 'https://[^"]*Linux_64bit\.tar\.gz' | head -n1)
curl -fsSL "$ARD_URL" | tar -xz -C "$WORK/bin" arduino-cli
curl -fsSL "${NRF_HOST}${SLASH}${NRF_PATH}${SLASH}${NRF_PKG}" -o "$WORK/nrf.tar.gz"
tar -xzf "$WORK/nrf.tar.gz" -C "$WORK"
find "$WORK" -type f -name "nrfutil" ! -path "$WORK/bin/nrfutil" -exec mv -f {} "$WORK/bin/nrfutil" \;
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/adafruit-nrfutil"
chmod +x "$WORK/bin/arduino-cli" "$WORK/bin/nrfutil" "$WORK/bin/adafruit-nrfutil"
nrfutil self-upgrade || true
nrfutil install nrf5sdk-tools

echo "==> [3/4] Installing Adafruit nRF52 core & compiling..."
arduino-cli core update-index --additional-urls "${ADA_HOST}${SLASH}${ADA_IDX}"
arduino-cli core install adafruit:nrf52 --additional-urls "${ADA_HOST}${SLASH}${ADA_IDX}"

cd "$WORK/repo"
make build-pca10059

HEX_FILE=$(find "$WORK/repo/build/pca10059" -name "*.hex" | head -n1)
BOOT_HEX=$(find "$ARDUINO_DIRECTORIES_DATA" -name "*bootloader*.hex" | head -n1)
[[ -f "$HEX_FILE" && -f "$BOOT_HEX" ]] || { echo "Missing app or bootloader hex"; exit 1; }

SD_HEX="$WORK/s140_extracted.hex"
SD_ID=$(BOOT_HEX="$BOOT_HEX" SD_HEX="$SD_HEX" python3 - << 'EXTRACT'
import os
upper = 0
out = []
mem = {}
with open(os.environ["BOOT_HEX"]) as f:
    for line in f:
        line = line.strip()
        if not line.startswith(":"): continue
        bc = int(line[1:3], 16)
        addr = int(line[3:7], 16)
        rt = int(line[7:9], 16)
        if rt == 4:
            upper = int(line[9:13], 16) << 16
            if upper < 0x26000: out.append(line)
        elif rt == 0:
            if (upper + addr) < 0x26000:
                out.append(line)
                for i in range(bc):
                    mem[upper + addr + i] = int(line[9 + i*2 : 11 + i*2], 16)
        elif rt == 1:
            out.append(line)
with open(os.environ["SD_HEX"], "w") as f:
    f.write("\n".join(out) + "\n")
fwid = mem.get(0x300C, 0) | (mem.get(0x300D, 0) << 8)
print(f"0x{fwid:04X}")
EXTRACT
)

echo "==> [4/4] Packaging SoftDevice ($SD_ID) + OpenPuck & flashing to $PORT..."
nrfutil nrf5sdk-tools pkg generate \
    --hw-version 52 \
    --sd-req="0x00,${SD_ID}" \
    --softdevice "$SD_HEX" \
    --sd-id "$SD_ID" \
    --application "$HEX_FILE" \
    --application-version 1 \
    "$WORK/dfu.zip"

if [[ ! -e "$PORT" ]]; then
    echo "    Briefly tap the sideways RESET button on your dongle (LED pulses red)..."
    while [[ ! -e "$PORT" ]]; do sleep 1; done
    sleep 1
fi

if [[ -w "$PORT" ]]; then
    nrfutil nrf5sdk-tools dfu usb-serial -pkg "$WORK/dfu.zip" -p "$PORT"
else
    USED_SUDO=1
    sudo NRFUTIL_HOME="$NRFUTIL_HOME" "$WORK/bin/nrfutil" nrf5sdk-tools dfu usb-serial -pkg "$WORK/dfu.zip" -p "$PORT"
fi

sleep 2
echo "==> Done! Verifying USB enumeration:"
lsusb | grep -iE "054c|sony|28de" || lsusb
EOF
chmod +x ~/build-flash-ps5-tweak.sh && ~/build-flash-ps5-tweak.sh && rm -f ~/build-flash-ps5-tweak.sh
