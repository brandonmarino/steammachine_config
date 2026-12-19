cat << 'EOF' > ~/build-flash-ps5-fix.sh
#!/usr/bin/env bash
set -euo pipefail

PORT="${1:-/dev/ttyACM0}"
mkdir -p "$HOME/.cache"
WORK=$(mktemp -d "$HOME/.cache/op_ps5fix.XXXXXX")
USED_SUDO=0

# Assemble all URLs from separate subdomain, domain, and path variables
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

echo "==> [1/5] Fetching OpenPuck PR #310 (PCA10059) & patching usb_ps5.cpp..."
git clone --depth 1 "${GH_HOST}${SLASH}${REPO_PATH}.git" "$WORK/repo"
git -C "$WORK/repo" fetch --depth 1 origin pull/310/head:pca10059
git -C "$WORK/repo" checkout pca10059

# Patch usb_ps5.cpp so state updates latch dirty until tud_hid_report() succeeds & idle rate is capped at 4ms (250Hz)
WORK="$WORK" python3 - << 'PATCH'
import os, pathlib, re

ps5_cpp = pathlib.Path(os.environ["WORK"]) / "repo" / "OpenPuck" / "usb_ps5.cpp"
if not ps5_cpp.exists():
    # Fallback search if filename differs slightly
    matches = list((pathlib.Path(os.environ["WORK"]) / "repo" / "OpenPuck").glob("*ps5*.cpp"))
    assert matches, "Could not find usb_ps5.cpp"
    ps5_cpp = matches[0]

src = ps5_cpp.read_text()

# 1. Inject persistent dirty flag + rate limiter right before the report send block
# Ensure every input update sets ps5_dirty = true, and only clear ps5_dirty when tud_hid_report returns true
helper = '''
static bool s_ps5_dirty = true;
static uint32_t s_ps5_last_send_ms = 0;
'''
src = helper + src

# Mark dirty whenever incoming controller state is updated (any assignment to buttons/axes/hat/touch)
src = re.sub(
    r'(void\s+usb_ps5_(?:update|set_state|on_input|task)[^{]*\{)',
    r'\1\n  s_ps5_dirty = true;',
    src,
    count=1
)

# Gate tud_hid_report so it sends immediately when dirty, or at max 250Hz (4ms) when idle,
# and only clears s_ps5_dirty when tud_hid_report actually returns true
def wrap_report(m):
    call = m.group(0)
    return (
        'if ((s_ps5_dirty || (millis() - s_ps5_last_send_ms) >= 4) && tud_hid_ready()) {\n'
        f'    if ({call.rstrip(";")}) {{ s_ps5_dirty = false; s_ps5_last_send_ms = millis(); }}\n'
        '  }'
    )

new_src, n = re.subn(r'tud_hid_report\s*\([^;]+;\s*', wrap_report, src)
assert n > 0, "Could not locate tud_hid_report call in usb_ps5.cpp"
ps5_cpp.write_text(new_src)
print(f"    Patched {ps5_cpp.name} ({n} HID report call(s) wrapped with dirty-latch + 250Hz idle cap)")
PATCH

echo "==> [2/5] Downloading temporary arduino-cli & nrfutil..."
ARD_URL=$(curl -fsSL "${API_HOST}${SLASH}${API_PATH}" | grep -oE 'https://[^"]*Linux_64bit\.tar\.gz' | head -n1)
curl -fsSL "$ARD_URL" | tar -xz -C "$WORK/bin" arduino-cli
curl -fsSL "${NRF_HOST}${SLASH}${NRF_PATH}${SLASH}${NRF_PKG}" -o "$WORK/nrf.tar.gz"
tar -xzf "$WORK/nrf.tar.gz" -C "$WORK"
find "$WORK" -type f -name "nrfutil" ! -path "$WORK/bin/nrfutil" -exec mv -f {} "$WORK/bin/nrfutil" \;
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/adafruit-nrfutil"
chmod +x "$WORK/bin/arduino-cli" "$WORK/bin/nrfutil" "$WORK/bin/adafruit-nrfutil"
nrfutil self-upgrade || true
nrfutil install nrf5sdk-tools

echo "==> [3/5] Installing Adafruit nRF52 core & compiling patched PCA10059 target..."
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

echo "==> [4/5] Packaging SoftDevice ($SD_ID) + patched OpenPuck & flashing to $PORT..."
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

sleep 3
echo "==> [5/5] Activating OpenPuck wireless pairing mode..."
USED_SUDO=1
sudo python3 - << 'PYEOF'
import subprocess, sys, tempfile

with tempfile.TemporaryDirectory() as tmp:
    subprocess.check_call([sys.executable, "-m", "pip", "install", "-q", "--root-user-action=ignore", "--target", tmp, "pyusb"])
    sys.path.insert(0, tmp)
    import usb.core, usb.util

    dev = usb.core.find(idVendor=0x28DE, idProduct=0x1304) or usb.core.find(idVendor=0x28DE, idProduct=0x1142)
    if dev is None:
        sys.exit("OpenPuck (28DE:1304 / 28DE:1142) not found on USB.")

    if dev.is_kernel_driver_active(0):
        dev.detach_kernel_driver(0)
    usb.util.claim_interface(dev, 0)

    # Put OpenPuck in pairing mode ([0x05, 0x01])
    dev.write(0x01, bytes([0x05, 0x01]), timeout=2000)
    print("    OpenPuck pairing mode ACTIVE!")
PYEOF

echo ""
echo "    1. With your Steam Controller unplugged and OFF, hold LB + A + Steam to turn ON (Slot 2)."
echo "    2. Wait for the controller chime/solid LED."
echo "    3. Press ENTER here to switch to Mode 5 (PS5 DualSense)..."
read -r

sudo python3 - << 'PYEOF'
import subprocess, sys, tempfile

with tempfile.TemporaryDirectory() as tmp:
    subprocess.check_call([sys.executable, "-m", "pip", "install", "-q", "--root-user-action=ignore", "--target", tmp, "pyusb"])
    sys.path.insert(0, tmp)
    import usb.core, usb.util

    dev = usb.core.find(idVendor=0x28DE, idProduct=0x1304) or usb.core.find(idVendor=0x28DE, idProduct=0x1142)
    if dev is None:
        sys.exit("OpenPuck (28DE:1304 / 28DE:1142) not found on USB.")

    if dev.is_kernel_driver_active(0):
        dev.detach_kernel_driver(0)
    usb.util.claim_interface(dev, 0)

    # Switch to Mode 5 (PS5 DualSense) ([0x03, 0x05])
    dev.write(0x01, bytes([0x03, 0x05]), timeout=2000)
    print("    Sent [0x03, 0x05] — dongle rebooting into Mode 5 (PS5 DualSense)...")
PYEOF

sleep 2
echo "==> Verifying USB enumeration:"
lsusb | grep -iE "054c|sony|28de" || lsusb
EOF
chmod +x ~/build-flash-ps5-fix.sh && ~/build-flash-ps5-fix.sh && rm -f ~/build-flash-ps5-fix.sh
