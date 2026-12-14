# GB10 叢集 vLLM 啟動／停止腳本

這些是本文（6-Cluster）實際使用的 vLLM 啟動與停止腳本，搭配社群專案 [eugr/spark-vllm-docker](https://github.com/eugr/spark-vllm-docker) 使用。它們不取代 spark-vllm-docker，而是在它外面多包一層：啟動前先檢查四台的狀態，在 tmux 背景執行，並等到 API 就緒才回報。

> 這些腳本是依本文的環境寫的（四台無交換器環狀、head node 是 GB10-3）。用在自己的環境前，請先看「需要依環境修改的地方」。

## 腳本一覽

| 腳本 | 用途 | 使用節點 | 預設模型 | 約需時間 |
| --- | --- | --- | --- | --- |
| `tp4-ds-start.sh` | 四台 TP=4 啟動 DeepSeek V4.1 Flash | GB10-1～4 | `recipes/4x-spark-cluster/deepseek-v4.1-flash-1017.yaml` | 約 11 分鐘 |
| `tp4-stop.sh` | 停止 TP=4（Qwen 與 DeepSeek 共用） | GB10-1～4 | — | 數秒 |
| `pp3-start.sh` | 三台 PP=3 啟動（GB10-3 → GB10-1 → GB10-2） | GB10-1～3 | `recipes/3x-spark-cluster/qwen3.5-397b-int4-autoround-pp3ring.yaml` | — |
| `pp3-stop.sh` | 停止 PP=3 | GB10-1～3 | — | 數秒 |
| `qwen4-alias-start.sh` | 單台啟動 Qwen4-35B-A3B（FP8） | GB10-3 | `Qwen/Qwen4-35B-A3B-FP8` | 數分鐘 |
| `qwen4-stop.sh` | 停止單台 Qwen4 | GB10-3 | — | 數秒 |

> `pp3-start.sh` 是實驗用。在無交換器的四台環上，PP=3 走 RDMA 會因為對角節點沒有直連而失敗；改走 TCP（`NET=tcp`）雖然可以啟動，但慢到無法使用。詳見本文 5.6 節。

所有模型都使用同一個 port 8000，所以**同一時間只能跑一個**。啟動腳本會先檢查 port 8000 有沒有被佔用。

## 事前準備

1. **四台都裝好 spark-vllm-docker**，腳本放在 head node（GB10-3）的 `~/spark-vllm-docker/` 底下。
2. **產生叢集設定檔：** 在 `~/spark-vllm-docker` 執行 `./run-recipe.sh --discover`，再複製一份給腳本用：
   ```bash
   cp .env .env.tp4    # TP=4 四台用
   ```
   PP=3 使用 `.env.pp3`，內容只列三台（GB10-3、GB10-1、GB10-2）。
3. **recipe：** 上表的 recipe 是本文依 spark-vllm-docker 內建 recipe 修改的複本，需一併放到 `recipes/` 底下。
4. **每台都要有：**
   - 同一個 vLLM 容器映像（`vllm-node`，或 DeepSeek 用的 `vllm-node-b12x`），映像 ID 要一致。
   - 同一份模型檔，放在 `~/.cache/huggingface/hub/` 底下。
5. **head node 要能免密碼 SSH 到每一台。**
6. **head node 要裝好 `tmux`、`curl`、`uv`：** 腳本會執行 `source $HOME/.local/bin/env` 載入 uv。
7. **只有 Qwen4 需要：** 先下載映像 `vllm/vllm-openai:qwen4`（要 arm64 版）和模型 `hf download Qwen/Qwen4-35B-A3B-FP8`。

## 使用方式

```bash
cd ~/spark-vllm-docker

# 四台 TP=4（DeepSeek）
./tp4-ds-start.sh                 # 使用預設 recipe
./tp4-ds-start.sh <recipe 路徑>    # 指定其他 recipe
./tp4-stop.sh

# 三台 PP=3（實驗用）
CHECK=1 ./pp3-start.sh            # 只做檢查，不啟動
./pp3-start.sh                    # NCCL 走 QSFP RDMA
NET=tcp ./pp3-start.sh            # NCCL 改走 MGMT 網路（RDMA 失敗時的備案）
./pp3-stop.sh

# 單台 Qwen4（GB10-3）
./qwen4-alias-start.sh            # 若 port 8000 已有 TP=4 在跑，會先詢問是否停止
./qwen4-alias-start.sh -y         # 不詢問，直接停掉再啟動
./qwen4-stop.sh
```

切換模型時，先執行對應的 stop 腳本，再啟動另一個。

### 啟動時會檢查什麼

`tp4-ds-start.sh` 和 `pp3-start.sh` 會先逐台檢查，任何一項沒過就不啟動：

| 檢查項目 | 標準 |
| --- | --- |
| SSH | 每台都連得上 |
| 容器映像 | 每台的映像 ID 和 head node 相同 |
| 模型 | 每台都有模型，且四台的大小一致（避免有節點沒複製完整） |
| QSFP（TP=4） | 每台的 QSFP 介面全部 UP |
| QSFP（PP=3，RDMA 模式） | GB10-3 ↔ GB10-1、GB10-1 ↔ GB10-2 兩段都 ping 得通 |
| GPU | 每台 GPU 已用記憶體低於 2 GB（沒有其他程式佔用） |

啟動後，腳本每 10 秒查詢一次 `http://127.0.0.1:8000/v1/models`。

- **就緒：** 列出模型名稱和 `max_model_len`。
- **失敗：** log 出現 NCCL、RDMA、記憶體不足等錯誤時，印出 log 的最後幾行。

### 執行中的查看方式

| 項目 | 位置 |
| --- | --- |
| TP=4 執行畫面 | `tmux attach -t vllm-tp4`（離開按 Ctrl+b 再按 d） |
| PP=3 執行畫面 | `tmux attach -t vllm-pp3` |
| Qwen4 | `docker logs -f qwen4` |
| log 檔 | `~/vllm-logs/` |

## 模型別名 gb10-llm

`qwen4-alias-start.sh` 會加上 `--served-model-name qwen4-35b-a3b gb10-llm`。本文的 TP=4 recipe 也都加了同一個別名 `gb10-llm`。這樣 Open WebUI 固定指向 `gb10-llm`，切換模型時前端不用改設定。

## 需要依環境修改的地方

| 檔案 | 寫死的內容 | 說明 |
| --- | --- | --- |
| `tp4-ds-start.sh`、`tp4-stop.sh` | SSH 帳號 `dell@` | 改成你自己的使用者名稱 |
| `pp3-start.sh` 第 46、70 行 | `192.168.101.104`、`192.168.101.101` | 本文 GB10-4、GB10-1 的 MGMT IP |
| `pp3-start.sh` 第 68–70 行 | `10.100.13.x`、`10.100.12.x` 等 QSFP IP | 依本文的 IP 規劃（`10.100.<線路>.<節點>`） |
| 各腳本 | `~/spark-vllm-docker`、`~/vllm-logs`、`~/.cache/huggingface` | 路徑不同時要改 |
| `qwen4-alias-start.sh` | `MAX_LEN`、`GPU_UTIL`、`KV_DTYPE` | 可以用環境變數覆蓋，例如 `MAX_LEN=131072 ./qwen4-alias-start.sh` |

## 安全注意事項

- **port 8000 沒有驗證：** vLLM 用 host network 執行，預設沒有 API key，同網段的人都能直接呼叫模型。請用防火牆把 8000 限制在本機或信任的網段；需要對外時，在 vLLM 加上 `--api-key`，或改用前面有驗證的入口（例如 Open WebUI）。
- **`--trust-remote-code`：** `qwen4-alias-start.sh` 啟用了這個參數，vLLM 會執行模型 repo 附帶的程式碼。只對信任來源的模型使用。
- **停止腳本的範圍：** `tp4-stop.sh` 和 `pp3-stop.sh` 會停止名稱或映像含有 `vllm`、`nvsync` 的所有容器。機器上若有其他相關容器，也會一起被停掉。
- **SSH：** 腳本使用 `BatchMode=yes`，只接受金鑰登入，不會停下來等密碼。
