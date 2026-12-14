#!/usr/bin/env bash
# qwen4-stop.sh — 停止 Qwen4 容器，釋放 gb10-3 記憶體與 port 8000
if docker ps -a --format '{{.Names}}' | grep -qx qwen4; then
  docker rm -f qwen4 >/dev/null && echo "Qwen4 已停止。"
else
  echo "Qwen4 沒有在執行。"
fi
pkill -f "docker logs -f qwen4" 2>/dev/null
exit 0
