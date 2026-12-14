#!/usr/bin/env bash
# qwen4-alias-start.sh（加 gb10-llm 別名）— 在 gb10-3 單機啟動 Qwen4-35B-A3B-FP8（port 8000）
# 用法：./qwen4-start.sh            啟動（若 397B 在跑會先詢問是否停止）
#       ./qwen4-start.sh -y         不詢問，直接停 397B 再啟動
#       KV_DTYPE=fp8 ./qwen4-start.sh   nvfp4 KV cache 不支援時改用 fp8
set -u

NAME=qwen4
IMAGE=${IMAGE:-vllm/vllm-openai:qwen4}
MODEL=Qwen/Qwen4-35B-A3B-FP8
SERVED=qwen4-35b-a3b
PORT=8000
KV_DTYPE=${KV_DTYPE:-fp8}
MAX_LEN=${MAX_LEN:-262144}
GPU_UTIL=${GPU_UTIL:-0.8}
TIMEOUT=900
VLLM_DIR=~/spark-vllm-docker
LOGDIR=~/vllm-logs
LOG=$LOGDIR/qwen4-$(date +%Y%m%d-%H%M%S).log
HF_CACHE=~/.cache/huggingface
YES=0; [ "${1:-}" = "-y" ] && YES=1

mkdir -p "$LOGDIR"
say() { echo "[$(date +%H:%M:%S)] $*"; }

# 1. 已經在跑就不重複啟動
if docker ps --format '{{.Names}}' | grep -qx "$NAME"; then
  say "Qwen4 已在執行中。查看：docker logs -f $NAME"; exit 0
fi
docker rm -f "$NAME" >/dev/null 2>&1

# 2. port 8000 被 397B 佔用 → 停掉
if curl -s -m 3 http://127.0.0.1:$PORT/v1/models >/dev/null 2>&1 || tmux has-session -t vllm 2>/dev/null; then
  say "偵測到 397B（或其他服務）正在使用 port $PORT。"
  if [ $YES -eq 0 ]; then
    read -r -p "要停止 397B 並改跑 Qwen4 嗎？[y/N] " a
    [ "$a" = "y" ] || [ "$a" = "Y" ] || { say "取消。"; exit 1; }
  fi
  (cd "$VLLM_DIR" && ./tp4-stop.sh)
  for i in $(seq 1 30); do
    curl -s -m 2 http://127.0.0.1:$PORT/v1/models >/dev/null 2>&1 || break; sleep 2
  done
  if curl -s -m 2 http://127.0.0.1:$PORT/v1/models >/dev/null 2>&1; then
    say "port $PORT 仍被佔用，請手動確認後再試。"; exit 1
  fi
fi

# 3. 映像檔：沒有就 pull，並確認是 arm64
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  say "下載映像檔 $IMAGE ..."
  docker pull "$IMAGE" || { say "pull 失敗：可能沒有 arm64 版本，需改用 spark-vllm-docker 重建。"; exit 1; }
fi
ARCH=$(docker image inspect --format '{{.Architecture}}' "$IMAGE")
if [ "$ARCH" != "arm64" ]; then
  say "映像檔架構是 $ARCH，不是 arm64，GB10 無法執行。"; exit 1
fi

# 4. 模型是否已下載
if [ ! -d "$HF_CACHE/hub/models--Qwen--Qwen4-35B-A3B-FP8/snapshots" ]; then
  say "尚未下載模型。請先執行：hf download $MODEL"; exit 1
fi

# 5. 啟動
say "啟動 Qwen4（KV=$KV_DTYPE, max_len=$MAX_LEN, gpu_util=$GPU_UTIL）"
docker run -d --name "$NAME" --gpus all --ipc=host --network host \
  -v "$HF_CACHE":/root/.cache/huggingface \
  -e VLLM_USE_RUST_FRONTEND=1 -e HF_HUB_OFFLINE=1 \
  "$IMAGE" "$MODEL" \
  --served-model-name "$SERVED" gb10-llm --port $PORT \
  --trust-remote-code --enable-prefix-caching --disable-flashinfer-autotune \
  --max-model-len "$MAX_LEN" --gpu-memory-utilization "$GPU_UTIL" \
  --kv-cache-dtype "$KV_DTYPE" --attention-config.indexer_kv_dtype fp8 \
  --enable-auto-tool-choice --tool-call-parser qwen4 --reasoning-parser qwen4 \
  --speculative-config '{"method":"mtp","num_speculative_tokens":3,"index_share_for_mtp_iteration":true}' \
  >/dev/null || { say "docker run 失敗"; exit 1; }

nohup docker logs -f "$NAME" >"$LOG" 2>&1 &
say "log：$LOG"

# 6. 等待就緒
START=$(date +%s)
while true; do
  if curl -s -m 3 http://127.0.0.1:$PORT/v1/models | grep -q "$SERVED"; then
    say "Qwen4 就緒（$(( $(date +%s) - START )) 秒）— http://127.0.0.1:$PORT/v1  model=$SERVED"
    exit 0
  fi
  if ! docker ps --format '{{.Names}}' | grep -qx "$NAME" || \
     grep -qE "Engine core initialization failed|RuntimeError:|out of memory|ValueError:" "$LOG" 2>/dev/null; then
    say "啟動失敗，最後 30 行："; tail -30 "$LOG"
    if grep -qi "nvfp4" "$LOG"; then
      say "看起來是 nvfp4 KV cache 不支援，改用：KV_DTYPE=fp8 $0"
    fi
    docker rm -f "$NAME" >/dev/null 2>&1; exit 1
  fi
  if [ $(( $(date +%s) - START )) -ge $TIMEOUT ]; then
    say "等待逾時（${TIMEOUT}s），請看 log：$LOG"; exit 1
  fi
  sleep 10
done
