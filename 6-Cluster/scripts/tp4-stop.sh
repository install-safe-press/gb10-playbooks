#!/bin/bash
# 停止四台 TP=4 vLLM，並確認每台的 vLLM 容器都已關閉
set -uo pipefail
cd "$(dirname "$0")"
CONFIG=.env.tp4

echo "停止 vLLM（TP=4）…"
if cmp -s .env "$CONFIG"; then ./launch-cluster.sh stop; fi
tmux kill-session -t vllm-tp4 2>/dev/null && echo "已關閉 tmux session 'vllm-tp4'"

NODES=$(grep -E '^CLUSTER_NODES=' "$CONFIG" | cut -d= -f2 | tr ',' ' ')
echo "確認各節點："
for ip in $NODES; do
  left=$(ssh -o ConnectTimeout=5 "dell@$ip" 'docker ps --format "{{.Names}} {{.Image}}" | grep -iE "vllm|nvsync" || true')
  if [ -n "$left" ]; then
    echo "  $ip：還有容器，強制停止 → $left"
    ssh "dell@$ip" "docker ps --format '{{.Names}} {{.Image}}' | grep -iE 'vllm|nvsync' | awk '{print \$1}' | xargs -r docker stop" >/dev/null
  else
    echo "  $ip：✅ 已停止"
  fi
done
echo "完成。"
