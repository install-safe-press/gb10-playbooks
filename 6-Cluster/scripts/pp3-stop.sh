#!/bin/bash
# 停止 PP=3（只動 .env.pp3 裡的三台）
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5"
tmux kill-session -t vllm-pp3 2>/dev/null && echo "已關閉 tmux vllm-pp3"
for ip in $(grep -E '^CLUSTER_NODES=' .env.pp3 | cut -d= -f2 | tr ',' ' '); do
  c=$($SSH "$ip" "docker ps --format '{{.Names}}' | grep -E 'vllm|nvsync' | xargs -r docker stop" 2>/dev/null)
  echo "$ip：${c:-沒有在跑的容器}"
done
