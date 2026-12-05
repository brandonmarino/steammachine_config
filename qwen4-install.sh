mkdir -p ~/ai
cat << 'EOF' > ~/ai/qwen4-steamos.sh
#!/usr/bin/env bash
set -u

CONTAINER_NAME="llm-env"
LLAMA_DIR="$HOME/ai/llama.cpp"
SERVER_BIN="$LLAMA_DIR/build/bin/llama-server"
LOG_FILE="$HOME/ai/llama-server.log"
PORT=8080
MODEL_REPO="unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL"

SERVER_PID=""

# Ensure child processes and llama-server are killed on exit (frees VRAM & RAM)
cleanup() {
    tput cnorm 2>/dev/null || true
    echo -e "\n\033[1;33mShutting down Qwen4 and freeing VRAM/RAM...\033[0m"
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -TERM "$SERVER_PID" 2>/dev/null || true
        sleep 1
        kill -KILL "$SERVER_PID" 2>/dev/null || true
    fi
    # Guarantee no orphaned llama-server process remains inside or outside the container
    pkill -9 -f "llama-server.*Qwen4" 2>/dev/null || true
    distrobox enter "$CONTAINER_NAME" -- pkill -9 -f "llama-server" 2>/dev/null || true
    exit 0
}

trap cleanup EXIT INT TERM HUP

# 1. Setup Distrobox & compile llama.cpp if not already built
if [ ! -x "$SERVER_BIN" ]; then
    clear
    echo "============================================================"
    echo "  First-Time Setup: Building llama.cpp with Vulkan Support"
    echo "============================================================"
    
    if ! distrobox list | grep -q "$CONTAINER_NAME"; then
        echo "[1/3] Creating Arch Distrobox container ($CONTAINER_NAME)..."
        distrobox create -i archlinux:latest -n "$CONTAINER_NAME" -Y
    fi

    echo "[2/3] Installing Vulkan build dependencies..."
    distrobox enter "$CONTAINER_NAME" -- sudo pacman -Syu --noconfirm base-devel cmake git curl vulkan-icd-loader vulkan-headers shaderc

    echo "[3/3] Cloning and compiling llama.cpp..."
    mkdir -p "$HOME/ai"
    if [ ! -d "$LLAMA_DIR" ]; then
        git clone https://github.com "$LLAMA_DIR"
    else
        git -C "$LLAMA_DIR" pull
    fi

    distrobox enter "$CONTAINER_NAME" -- bash -c "
        cd '$LLAMA_DIR' && \
        cmake -B build -DGGML_VULKAN=ON -DBUILD_SHARED_LIBS=OFF && \
        cmake --build build --config Release -j\$(nproc) --target llama-server
    "
fi

# 2. Launch llama-server in the background via Distrobox
: > "$LOG_FILE"
distrobox enter "$CONTAINER_NAME" -- "$SERVER_BIN" \
    -hf "$MODEL_REPO" \
    --n-gpu-layers 999 \
    --load-mode mmap \
    --lazy-mode on \
    -ot per_layer_token_embd=CPU \
    --ctx-size 32768 \
    --flash-attn on \
    --metrics \
    --host 0.0.0.0 \
    --port "$PORT" \
    --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 \
    >> "$LOG_FILE" 2>&1 &

SERVER_PID=$!

# 3. Live Game Mode Dashboard Loop
tput civis 2>/dev/null || true
LOCAL_IP=$(hostname -I | awk '{print $1}')

PREV_PRED_TOKENS=0
PREV_PRED_SECS=0
PREV_PROMPT_TOKENS=0
PREV_PROMPT_SECS=0
LIVE_GEN_TPS="0.0"
LIVE_PP_TPS="0.0"

while true; do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        clear
        echo -e "\033[1;31m[ERROR] llama-server stopped unexpectedly. Last log lines:\033[0m"
        tail -n 15 "$LOG_FILE"
        sleep 8
        exit 1
    fi

    METRICS=$(curl -s --max-time 1 "http://127.0.0.1:${PORT}/metrics" || true)

    clear
    echo "=================================================================="
    echo "   QWEN4-35B-A3B (UD-Q4_K_XL)  |  RX 9070 XT 16GB VULKAN SERVER"
    echo "=================================================================="
    echo ""

    if [ -z "$METRICS" ]; then
        echo -e "  STATUS:  \033[1;33mLOADING MODEL / DOWNLOADING WEIGHTS...\033[0m"
        echo "  (First run downloads ~36GB from Hugging Face to ~/.cache)"
        echo ""
        echo "  Recent Activity:"
        tail -n 6 "$LOG_FILE" | sed 's/^/    /'
    else
        # Parse Prometheus counters (handles both colon and underscore metric names)
        CUR_PRED_TOKENS=$(echo "$METRICS" | awk '/^llamacpp[:_]tokens_predicted_total/ {print $2; exit}')
        CUR_PRED_SECS=$(echo "$METRICS" | awk '/^llamacpp[:_]tokens_predicted_seconds_total/ {print $2; exit}')
        CUR_PROMPT_TOKENS=$(echo "$METRICS" | awk '/^llamacpp[:_]prompt_tokens_total/ {print $2; exit}')
        CUR_PROMPT_SECS=$(echo "$METRICS" | awk '/^llamacpp[:_]prompt_seconds_total/ {print $2; exit}')
        ACTIVE_REQS=$(echo "$METRICS" | awk '/^llamacpp[:_]requests_processing/ {print $2; exit}')

        CUR_PRED_TOKENS=${CUR_PRED_TOKENS:-0}
        CUR_PRED_SECS=${CUR_PRED_SECS:-0}
        CUR_PROMPT_TOKENS=${CUR_PROMPT_TOKENS:-0}
        CUR_PROMPT_SECS=${CUR_PROMPT_SECS:-0}
        ACTIVE_REQS=${ACTIVE_REQS:-0}

        # Calculate instantaneous tokens/sec over the last 1-second window
        LIVE_GEN_TPS=$(awk -v ct="$CUR_PRED_TOKENS" -v pt="$PREV_PRED_TOKENS" \
                           -v cs="$CUR_PRED_SECS" -v ps="$PREV_PRED_SECS" \
                           'BEGIN { dt = ct - pt; ds = cs - ps; if (ds > 0.001) printf "%.1f", dt / ds; else print "0.0" }')

        LIVE_PP_TPS=$(awk -v ct="$CUR_PROMPT_TOKENS" -v pt="$PREV_PROMPT_TOKENS" \
                          -v cs="$CUR_PROMPT_SECS" -v ps="$PREV_PROMPT_SECS" \
                          'BEGIN { dt = ct - pt; ds = cs - ps; if (ds > 0.001) printf "%.1f", dt / ds; else print "0.0" }')

        # Calculate session-wide average tokens/sec
        AVG_GEN_TPS=$(awk -v ct="$CUR_PRED_TOKENS" -v cs="$CUR_PRED_SECS" \
                          'BEGIN { if (cs > 0.001) printf "%.1f", ct / cs; else print "0.0" }')

        PREV_PRED_TOKENS=$CUR_PRED_TOKENS
        PREV_PRED_SECS=$CUR_PRED_SECS
        PREV_PROMPT_TOKENS=$CUR_PROMPT_TOKENS
        PREV_PROMPT_SECS=$CUR_PROMPT_SECS

        echo -e "  STATUS:          \033[1;32mONLINE & READY\033[0m  (Active Requests: ${ACTIVE_REQS})"
        echo "  WEB CHAT UI:     http://localhost:${PORT}"
        echo "  LAN API URL:     http://${LOCAL_IP}:${PORT}/v1"
        echo ""
        echo "------------------------------------------------------------------"
        echo -e "  LIVE GENERATION SPEED:    \033[1;36m${LIVE_GEN_TPS} tok/s\033[0m"
        echo -e "  LIVE PROMPT PROCESSING:   \033[1;35m${LIVE_PP_TPS} tok/s\033[0m"
        echo "------------------------------------------------------------------"
        echo "  SESSION AVG GENERATION:   ${AVG_GEN_TPS} tok/s"
        echo "  TOTAL GENERATED TOKENS:   ${CUR_PRED_TOKENS}"
        echo "  TOTAL PROMPT TOKENS:      ${CUR_PROMPT_TOKENS}"
    fi

    echo ""
    echo "=================================================================="
    echo "  Press [Steam Button -> Exit Game] to stop & unload VRAM/RAM"
    echo "=================================================================="
    sleep 1
done
EOF
chmod +x ~/ai/qwen4-steamos.sh
