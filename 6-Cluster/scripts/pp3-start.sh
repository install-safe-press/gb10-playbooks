#!/bin/bash
# PP=3：GB10-3(head) → GB10-1 → GB10-2，不改接線，GB10-4 不參與
# 用法：
#   ./pp3-start.sh [recipe]        正常啟動（NCCL 走 QSFP RDMA）
#   CHECK=1 ./pp3-start.sh         只做檢查，不啟動
#   NET=tcp ./pp3-start.sh         NCCL 改走 MGMT 網路（RDMA 失敗時的備案）
set -uo pipefail
cd "$(dirname "$0")"
source "$HOME/.local/bin/env"

RECIPE="${1:-recipes/3x-spark-cluster/qwen3.5-397b-int4-autoround-pp3ring.yaml}"
NET="${NET:-rdma}"
CONFIG=.env.pp3
SESSION=vllm-pp3
API=http://127.0.0.1:8000/v1/models
LOGDIR="$HOME/vllm-logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/vllm-pp3-$(date +%Y%m%d-%H%M%S).log"
TIMEOUT=1800
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5"
ERR="NCCL error|Engine core initialization failed|RuntimeError:|ValueError:|out of memory|ibv_modify_qp|break the ring|Patch script failed|Cluster stopped|^Error:|No route to host|ncclRemoteError|unhandled system error"

[ -f "$RECIPE" ] || { echo "❌ 找不到 recipe：$RECIPE"; exit 1; }
[ -f "$CONFIG" ] || { echo "❌ 找不到 $CONFIG"; exit 1; }
if [ "$NET" = tcp ]; then
  grep -v '^CONTAINER_NCCL_IB' "$CONFIG" > .env.pp3-tcp
  printf 'CONTAINER_NCCL_IB_DISABLE=1\nCONTAINER_NCCL_SOCKET_IFNAME=enP7s7\n' >> .env.pp3-tcp
  CONFIG=.env.pp3-tcp
fi
NODES=$(grep -E '^CLUSTER_NODES=' "$CONFIG" | cut -d= -f2 | tr ',' ' ')
CONTAINER=$(grep -E '^container:' "$RECIPE" | awk '{print $2}' | tr -d "\"'"); CONTAINER=${CONTAINER:-vllm-node}
MODEL_ID=$(grep -E '^model:' "$RECIPE" | awk '{print $2}' | tr -d "\"'")
MODEL_DIR=".cache/huggingface/hub/models--${MODEL_ID//\//--}"

echo "recipe ：$RECIPE"
echo "模型   ：$MODEL_ID"
echo "image  ：${CONTAINER}:latest"
echo "節點   ：$NODES（GB10-4 不參與）"
echo "NCCL   ：$NET（config：$CONFIG）"
echo

# ---- 1. 不能有其他 vLLM 在跑 ----
if curl -fs "$API" >/dev/null 2>&1; then echo "❌ port 8000 已有 vLLM 在跑，先停掉（./tp4-stop.sh 或 ./pp3-stop.sh）"; exit 1; fi
for s in vllm vllm-tp4 vllm-pp3; do
  tmux has-session -t "$s" 2>/dev/null && { echo "❌ tmux '$s' 還在，先停掉"; exit 1; }
done
for ip in $NODES 192.168.101.104; do
  c=$($SSH "$ip" "docker ps --format '{{.Names}}' | grep -E 'vllm|qwen4|nvsync'" 2>/dev/null)
  [ -n "$c" ] && { echo "❌ $ip 還有容器在跑：$c"; exit 1; }
done
echo "✅ 沒有其他 vLLM 在跑"

# ---- 2. 三台的 image / 模型 / GPU ----
LOCAL_IMG=$(docker image inspect "${CONTAINER}:latest" --format '{{.Id}}' 2>/dev/null)
[ -n "$LOCAL_IMG" ] || { echo "❌ 本機沒有 ${CONTAINER}:latest"; exit 1; }
LOCAL_SZ=$(find -L "$HOME/$MODEL_DIR/snapshots" -type f -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')
[ "${LOCAL_SZ:-0}" -gt 0 ] || { echo "❌ 本機沒有模型：~/$MODEL_DIR"; exit 1; }
bad=0
for ip in $NODES; do
  mapfile -t r < <($SSH "$ip" "docker image inspect ${CONTAINER}:latest --format '{{.Id}}' 2>/dev/null || echo none; find -L ~/$MODEL_DIR/snapshots -type f -printf '%s\\n' 2>/dev/null | awk '{s+=\$1} END{print s+0}'; nvidia-smi --query-compute-apps=used_memory --format=csv,noheader,nounits 2>/dev/null | awk '{s+=\$1} END{print s+0}'")
  img=${r[0]:-none}; sz=${r[1]:-0}; gpu=${r[2]:-0}
  msg="$ip  image $( [ "$img" = "$LOCAL_IMG" ] && echo OK || echo 不一致 )  模型 $( [ "$sz" = "$LOCAL_SZ" ] && echo OK || echo "不一致 $sz vs 本機 $LOCAL_SZ bytes" ) $((sz/1024/1024/1024))G  GPU 已用 ${gpu} MiB"
  if [ "$img" != "$LOCAL_IMG" ] || [ "$sz" != "$LOCAL_SZ" ] || [ "$gpu" -ge 2048 ]; then echo "❌ $msg"; bad=1; else echo "✅ $msg"; fi
done
[ $bad = 0 ] || { echo "❌ 檢查沒過，停止"; exit 1; }

# ---- 3. PP 需要的兩段 QSFP：3↔1（.13）、1↔2（.12） ----
if [ "$NET" = rdma ]; then
  ping -c1 -W1 10.100.13.1 >/dev/null && ping -c1 -W1 10.101.13.1 >/dev/null \
    && echo "✅ GB10-3 ↔ GB10-1 QSFP 通" || { echo "❌ GB10-3 ↔ GB10-1 QSFP 不通"; exit 1; }
  $SSH 192.168.101.101 "ping -c1 -W1 10.100.12.2 >/dev/null && ping -c1 -W1 10.101.12.2 >/dev/null" \
    && echo "✅ GB10-1 ↔ GB10-2 QSFP 通" || { echo "❌ GB10-1 ↔ GB10-2 QSFP 不通"; exit 1; }
fi

[ "${CHECK:-0}" = 1 ] && { echo; echo "CHECK=1：檢查完成，不啟動"; exit 0; }

# ---- 4. 啟動 ----
echo; echo "啟動中，log：$LOG"
tmux new-session -d -s "$SESSION" \
  "cd '$PWD' && source '$HOME/.local/bin/env' && uv run --with pyyaml python run-recipe.py '$RECIPE' --config '$CONFIG' 2>&1 | tee '$LOG'; echo; echo '=== vLLM 已結束，按 Enter 關閉 ==='; read"

echo -n "等待模型載入"
start=$(date +%s)
while true; do
  if curl -fs "$API" >/dev/null 2>&1; then
    echo; echo "✅ vLLM PP=3 就緒（花了 $(( $(date +%s) - start )) 秒）"
    curl -s "$API" | python3 -c "import sys,json; [print('  -', m['id'], ' max_len', m.get('max_model_len')) for m in json.load(sys.stdin)['data']]"
    echo "看執行畫面：tmux attach -t $SESSION（離開按 Ctrl+b 再按 d）"
    exit 0
  fi
  if ! tmux has-session -t "$SESSION" 2>/dev/null || grep -qE "$ERR" "$LOG" 2>/dev/null; then
    echo; echo "❌ 啟動失敗，相關錯誤："; grep -nE "$ERR" "$LOG" | tail -8
    echo "---- 最後 20 行 ----"; tail -20 "$LOG"
    [ "$NET" = rdma ] && echo && echo "如果是 NCCL / RDMA 錯誤：./pp3-stop.sh 之後改跑 NET=tcp ./pp3-start.sh"
    exit 1
  fi
  if (( $(date +%s) - start > TIMEOUT )); then
    echo; echo "⚠️ 等超過 $((TIMEOUT/60)) 分鐘還沒就緒。看進度：tmux attach -t $SESSION"; exit 1
  fi
  echo -n "."; sleep 10
done
