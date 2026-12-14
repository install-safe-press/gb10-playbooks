#!/bin/bash
# 啟動四台 TP=4 vLLM（DeepSeek / b12x 映像）（switchless ring，tmux 背景執行），並等到 API 就緒
# 用法：./tp4-start.sh [recipe 路徑]   （預設 Qwen3.5-397B int4）
set -uo pipefail
cd "$(dirname "$0")"
source "$HOME/.local/bin/env"

RECIPE="${1:-recipes/4x-spark-cluster/deepseek-v4.1-flash-1017.yaml}"
CONFIG=.env.tp4
SESSION=vllm-tp4
API=http://127.0.0.1:8000/v1/models
LOGDIR="$HOME/vllm-logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/vllm-tp4-$(date +%Y%m%d-%H%M%S).log"
TIMEOUT=3600   # 最多等 60 分鐘（510GB + b12x 編譯）

if curl -fs "$API" >/dev/null 2>&1; then
  echo "port 8000 已經有 vLLM 在執行："; curl -s "$API" | python3 -c "import sys,json; [print('  -', m['id']) for m in json.load(sys.stdin)['data']]"
  exit 0
fi
for s in vllm vllm-tp4; do
  if tmux has-session -t "$s" 2>/dev/null; then
    echo "tmux 裡已經有 '$s' 在跑（可能還在載入）。看進度：tmux attach -t $s"; exit 1
  fi
done
if docker ps --format '{{.Names}}' | grep -qx qwen4; then
  echo "qwen4 還在跑（佔用 port 8000），先執行 ./qwen4-stop.sh"; exit 1
fi
[ -f "$RECIPE" ] || { echo "找不到 recipe：$RECIPE"; exit 1; }
[ -f "$CONFIG" ] || { echo "找不到 $CONFIG（先跑 ./run-recipe.sh --discover 再 cp .env $CONFIG）"; exit 1; }

# 從 recipe 讀模型名稱 → HF 快取資料夾
MODEL_ID=$(grep -E '^model:' "$RECIPE" | head -1 | awk '{print $2}' | tr -d "\"'")
[ -n "$MODEL_ID" ] || { echo "recipe 裡找不到 model: 欄位"; exit 1; }
MODEL_DIR=".cache/huggingface/hub/models--${MODEL_ID//\//--}"

# ---------- 啟動前檢查 ----------
NODES=$(grep -E '^CLUSTER_NODES=' "$CONFIG" | cut -d= -f2 | tr ',' ' ')
CONTAINER=$(grep -E '^container:' "$RECIPE" | awk '{print $2}')
LOCAL_IMG=$(docker images --format '{{.ID}}' "${CONTAINER}:latest")
[ -n "$LOCAL_IMG" ] || { echo "本機沒有映像 ${CONTAINER}:latest（先跑 --build-only）"; exit 1; }
echo "模型：$MODEL_ID"
echo "啟動前檢查（$CONFIG）："
fail=0; sizes=""
for ip in $NODES; do
  r=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "dell@$ip" "
    h=\$(hostname)
    img=\$(docker images --format '{{.ID}}' ${CONTAINER}:latest)
    size=\$(du -sL --block-size=1G ~/$MODEL_DIR 2>/dev/null | cut -f1)
    down=\$(ip -br link | grep -E 'np[01] ' | grep -vc ' UP ')
    gpu=\$(nvidia-smi --query-compute-apps=used_memory --format=csv,noheader,nounits 2>/dev/null | awk '{s+=\$1} END{print s+0}')
    echo \"\$h \${img:-none} \${size:-0} \$down \$gpu\"" 2>/dev/null) || { echo "  $ip：❌ SSH 連不上"; fail=1; continue; }
  read -r h img size down gpu <<<"$r"
  sizes+="$size "
  msg=""
  [ "$img" = "$LOCAL_IMG" ] || msg+=" 映像不一致($img)"
  [ "$size" -gt 0 ] 2>/dev/null || msg+=" 沒有模型"
  [ "$down" -eq 0 ] 2>/dev/null || msg+=" QSFP 有 $down 個介面沒 UP"
  [ "$gpu" -lt 2048 ] 2>/dev/null || msg+=" GPU 已被佔用 ${gpu} MiB"
  if [ -z "$msg" ]; then
    echo "  $h ($ip)：✅ 映像 OK、模型 ${size}G、QSFP 4/4 UP、GPU 佔用 ${gpu} MiB"
  else
    echo "  $h ($ip)：❌$msg"; fail=1
  fi
done
if [ "$(echo $sizes | tr ' ' '\n' | sort -u | wc -l)" -ne 1 ]; then
  echo "  ❌ 四台模型大小不一致（$sizes GB），可能有節點沒複製完整"; fail=1
fi
[ $fail -eq 0 ] || { echo "檢查沒過，不啟動。"; exit 1; }

# ---------- 啟動 ----------
echo "啟動 vLLM TP=4：$RECIPE"
echo "log：$LOG"
tmux new-session -d -s "$SESSION" \
  "cd '$PWD' && source '$HOME/.local/bin/env' && uv run --with pyyaml python run-recipe.py '$RECIPE' --config '$CONFIG' --tp 4 2>&1 | tee '$LOG'; echo; echo '=== vLLM 已結束，按 Enter 關閉 ==='; read"

echo -n "等待模型載入"
start=$(date +%s)
while true; do
  if curl -fs "$API" >/dev/null 2>&1; then
    echo; echo "✅ vLLM TP=4 就緒（花了 $(( $(date +%s) - start )) 秒）"
    curl -s "$API" | python3 -c "import sys,json; [print('  -', m['id'], ' max_len', m.get('max_model_len')) for m in json.load(sys.stdin)['data']]"
    echo "看執行畫面：tmux attach -t $SESSION（離開按 Ctrl+b 再按 d）"
    exit 0
  fi
  if ! tmux has-session -t "$SESSION" 2>/dev/null || grep -qE "NCCL error|Engine core initialization failed|RuntimeError:|ValueError:|out of memory|ibv_modify_qp|break the ring|Patch script failed|min_thread_n|min_thread_n|Cluster stopped|^Error:" "$LOG" 2>/dev/null; then
    echo; echo "❌ vLLM 啟動失敗，最後 30 行 log："; tail -30 "$LOG"; exit 1
  fi
  if (( $(date +%s) - start > TIMEOUT )); then
    echo; echo "⚠️ 等超過 $((TIMEOUT/60)) 分鐘還沒就緒。看進度：tmux attach -t $SESSION"; exit 1
  fi
  echo -n "."; sleep 10
done
