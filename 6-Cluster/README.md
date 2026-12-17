# AI 應用_【第6章：集群與網路】GB10 從一台到四台：雙機、三機環形、四機無交換器環狀叢集實作
 
Dec 14, 2026 · @Install-Safe 大叔裝機安
 ![GB10](images/all-gb10.png)
GB10（NVIDIA DGX Spark 與各品牌 GB10 機種）上市至今已經一年多，價格不但沒降，反而漲了一倍！這一年大家拿它做的事，大多一台就能完成：用 Ollama 加 Open WebUI 架一個本地自己的類 ChatGPT、用 ComfyUI 生圖、在 VS Code 裡讓 AI 幫忙寫程式、AI Agent。這些在本系列前面的篇章都寫過了。
 
一台用熟了，下一個問題自然是：**手上有兩台、三台、四台的時候，還能做什麼？** 答案就在機器背後那兩個 200G QSFP 埠。可以不用交換器，幾台直接串起來，128 GB 就變成 256、384、512 GB，可以跑一台放不下的 400B 等級大模型、處理 1M tokens 的超長文件，變成整個團隊共用的 AI 服務。
 
這篇就是我們從一台一路加到四台的完整紀錄。
 
## 前言：一台到四台，各能做到什麼
 
![GB10](images/cluster-intro-apply.png) 
 
先看每多一台能做到什麼程度：
 
| 台數 | 合計記憶體 | 能跑的模型（本文實測） | 適合 |
| --- | --- | --- | --- |
| 一台 | 128 GB | Qwen4-35B-A3B（FP8）；單人約 36 tok/s，64 人總吞吐 247 tok/s | 個人、小團隊日常使用、開發測試 |
| 兩台 | 256 GB | 一台放不下的模型（TP=2），例如 Qwen3.8-Flash-Next；或一台跑 LLM、一台跑 ComfyUI | 想跑更大的模型，或要同時跑 LLM 和生圖 |
| 三台 | 384 GB | Qwen3.5-397B（int4，PP=3） | 想跑 400B 等級的模型 |
| 四台 | 512 GB | Qwen3.5-397B（TP=4，單人約 41–44 tok/s）、DeepSeek V4.1 Flash（1M 上下文） | 小型團隊共用大模型、超長文件與大型程式碼庫 |
 
四台不接交換器、用 QSFP 線接成環狀，就能用 TP=4 跑 300~500B 等級的模型和 1M 上下文，這是本文最後要完成的成果。
本篇著重於「基本觀念」與「架構」，LLM 調校與安全不在本文討論範圍。
 
### 加機器是為了跑更大的模型，不是為了更快
 
先講結論，避免期待落差：**多台 GB10 換來的是「跑得動」，不一定是「跑得快」。** 我們實測同樣的多人併發條件（輸入 1024、輸出 256 tokens）：
 
| 配置 | 模型 | 單人速度 | 64 人同時的總吞吐量 |
| --- | --- | --- | --- |
| 一台 | Qwen4-35B-A3B（FP8） | 約 36 tok/s | 247 tok/s |
| 四台 TP=4 | Qwen3.5-397B（int4） | 約 36–44 tok/s | 227 tok/s |
  
四台的總吞吐量和一台差不多，但四台跑的是十倍以上大的模型。所以選台數的問題應該是：**你需要多大的模型、多長的上下文？** 而不是「要多快」。
 
本文是 GB10 Playbook 第 6 類「集群與網路」的合併長文，涵蓋原本規劃的 6a 雙機叢集、6b NCCL 多機通訊、6c 三機環形與四機叢集。每個階段用同樣的順序說明：**接線 → 設定 → 能跑什麼 → 實測 → 踩雷**，讀者可以直接跳到自己的台數。
 
以下是四台 GB10 的系統、驅動與韌體版本：
 
| 項目 | 內容 |
| --- | --- |
| 機器 | Dell Pro Max GB10 × 4 |
| DGX OS | 7.6.0 |
| Kernel | 7.0.0-1027-nvidia |
| NVIDIA 驅動 | 580.196.07 |
| ConnectX-7 韌體 | 28.50.1002 |
| NCCL | 2.32.7（主機）、OpenMPI 4.1.6 |
| QSFP 線材 | 200G DAC × 4 |
 
參考文件：
 
**NVIDIA DGX Spark 官方 playbook**
 
- [Connect Two Sparks](https://build.nvidia.com/spark/connect-two-sparks)：兩台直連
- [Connect Three Sparks in a Ring](https://build.nvidia.com/spark/connect-three-sparks/three-sparks-ring)：三台環狀（含 netplan 設定）
- [NCCL for Two Sparks](https://build.nvidia.com/spark/nccl/stacked-sparks)：兩台 NCCL 安裝與測試
- [NCCL for Multiple Sparks](https://build.nvidia.com/spark/nccl/three-sparks)：三、四台 NCCL 安裝與測試，含環狀用的 NCCL 環境變數
- [Serve LLMs with vLLM：Multi-node](https://build.nvidia.com/spark/vllm/multi-node)：多台 vLLM
- [NVIDIA/dgx-spark-playbooks](https://github.com/NVIDIA/dgx-spark-playbooks)：上述 playbook 的原始檔與腳本，含 `multi-sparks-through-switch`（接交換器）
- [DGX Spark Hardware Overview](https://docs.nvidia.com/dgx/dgx-spark/hardware.html)：硬體規格與背面接口
 
**NCCL**
 
- [NCCL User Guide：Overview](https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/overview.html)：NCCL 是什麼、支援哪些通訊動作
- [NCCL Environment Variables](https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html)：`NCCL_ALGO`、`NCCL_PROTO`、`NCCL_IB_HCA` 等參數說明
- [NVIDIA/nccl-tests](https://github.com/NVIDIA/nccl-tests)：測試工具；[PERFORMANCE.md](https://github.com/NVIDIA/nccl-tests/blob/master/doc/PERFORMANCE.md) 說明 algbw 與 busbw
- [NVIDIA 開發者論壇：6 台 DGX Spark 環狀，非相鄰節點 NCCL 失敗](https://forums.developer.nvidia.com/t/6-node-dgx-spark-ring-topology-nccl-fails-on-non-adjacent-node-pairs-routed-rdma/377435)：與本文 5.6 節相同的問題
 
**社群工具與本專案**
 
- [eugr/spark-vllm-docker](https://github.com/eugr/spark-vllm-docker)：本文四台 TP=4 使用的 vLLM 啟動工具
- 本專案 [0b-DAC Cable Network NIC Basic](../0b-DAC%20Cable%20Network%20NIC%20Basic/README.md)、[3f 兩台 vLLM](../3f-vLLM-2GB10/TWO-GB10-vLLM.md)
 
## 目錄
 
0. [先懂四個名詞：TP、PP、NCCL 與 KV cache](#0-先懂四個名詞tpppnccl-與-kv-cache)
1. [準備知識：GB10 的網路介面與 IP 規劃](#1-準備知識gb10-的網路介面與-ip-規劃)
2. [一台：基準線](#2-一台基準線)
3. [兩台：QSFP 直連與 NVIDIA Sync](#3-兩台qsfp-直連與-nvidia-sync)
4. [三台：三角形全互連](#4-三台三角形全互連)
5. [四台：無交換器環狀叢集（本期聚焦重點）](#5-四台無交換器環狀叢集本期聚焦重點)
6. [什麼時候需要交換器](#6-什麼時候需要交換器)
7. [總結：怎麼選台數](#7-總結怎麼選台數)
8. [附錄：設定範例、測試指令、常見錯誤與機櫃](#8-附錄設定範例測試指令常見錯誤與機櫃)
9. [結語](#結語)
 
---
 
## 0. 先懂四個名詞：TP、PP、NCCL 與 KV cache
 
一個模型一台放不下時，vLLM 有兩種方法把它分到多台：**TP 把每一層切開、大家一起算；PP 把層數分段、接力算。** 選哪一種，決定了要幾台、對網路的要求，以及能不能在無交換器的互連閉環上跑。後面每一章的選擇都從這裡來。
 
### TP（Tensor Parallel，張量平行）
 
- **比喻：** 一道題目切成四塊，四個人同時算，每算完一步都要對一次答案（NCCL all_reduce）。
- **通訊：** 每一層都要所有節點同步，通訊最頻繁，需要高頻寬、低延遲的網路，所以要走 QSFP。
- **速度：** 每台只需要讀自己那一份權重，單人速度可以變快。
- **限制：** 台數通常要能整除模型的 attention head 數。2 台、4 台沒問題，3 台常常除不盡。
 
### PP（Pipeline Parallel，管線平行）
 
- **比喻：** 生產線。第一台算前面幾層，算完交給下一台，最後一台輸出結果。
- **通訊：** 只有段與段交接時才傳資料，通訊量小，對網路的要求比較低。
- **速度：** 同一時間只有一段在工作，單人速度不會變快；多人同時使用時管線才會填滿，總吞吐量才會提升。
- **限制：** 不受 head 數整除的限制，台數不整齊時也能用。
 
### 兩種切法比較
 
| | TP | PP |
| --- | --- | --- |
| 怎麼切 | 每一層切給所有節點 | 依層數分段 |
| 通訊 | 每層都要全體同步，量大 | 只在段與段交接，量小 |
| 單人速度 | 可以變快 | 不會變快 |
| 台數限制 | 通常要整除 head 數（3 台常不行） | 幾乎沒有 |
| 對網路的要求 | 高 | 低 |
| 在四台無交換器環上 | 可以（NCCL Ring 只跟相鄰節點通訊） | 任選三台跑 PP=3 會失敗（5.6 節） |
 
 ![GB10-tp-pp](images/cluster-tp-pp.png) 
 
 
### 本文各階段的選擇
 
| 台數 | 切法 | 原因 |
| --- | --- | --- |
| 兩台 | TP=2 | 直連頻寬足夠，單人速度最好 |
| 三台 | PP=3 | 3 常常除不盡 head 數，TP=3 只有特定模型能用 |
| 四台 | TP=4 | 4 能整除；環上只有 TP=4 搭配 NCCL Ring，才能讓每台都只跟鄰居通訊 |
 
TP 和 PP 也可以混用，例如 TP=2 × PP=2，本文未實測。
 
### NCCL：多台之間搬資料的那一層
 
![GB10-nccl](images/nccl.png) 
 
模型切到多台之後，真正負責在機器之間傳資料的是 **NCCL**（NVIDIA Collective Communications Library，唸作 Nickel）。TP 每一層的同步、PP 段與段的交接，都是 vLLM 呼叫 NCCL 完成的。所以叢集能不能跑、跑多快，很大一部分取決於 NCCL 有沒有設定對。
 
**它提供的通訊動作**
 
| 動作 | 做什麼 | 誰會用到 |
| --- | --- | --- |
| all_reduce | 每台各有一份部分結果，加總後每台都拿到完整結果 | TP 每一層 |
| reduce_scatter、all_gather | 加總後分散回各台；把各台的片段收集成完整資料 | TP，以及 Ring 演算法內部 |
| broadcast | 一台的資料發給所有台 | 啟動時同步資料 |
| send / recv（點對點） | 一台傳給下一台 | PP 段與段交接 |
 
**跨機時走哪條路**
 
NCCL 支援 PCIe、NVLink、InfiniBand Verbs、IP socket 等多種連線方式，會依硬體自動挑選。GB10 跨機時走 ConnectX-7 的 RoCE（RDMA over Converged Ethernet，以 IB Verbs 介面使用），也就是 QSFP 線。找不到可用的 RDMA 裝置時，NCCL 會退回 IP socket（一般 TCP），速度就會差很多，5.6 節的 TCP 案例就是這種情況。
 
**啟動時的三個步驟**
 
1. **握手：** 每台（每個 rank）先用一般 TCP 互相交換連線資訊，走的是 `NCCL_SOCKET_IFNAME` 指定的介面，本文是 MGMT 的 `enP7s7`。
2. **建立 RDMA 連線：** 依 `NCCL_IB_HCA` 列出的 RDMA 裝置（每台四個 `roce*`）和需要通訊的節點建立連線，之後的資料都走 QSFP。
3. **選演算法與協定，開始傳資料。**
 
所以 MGMT 網路只負責握手，真正的資料走 QSFP。第 2 步只要有一組需要的連線建不起來，NCCL 就無法啟動，這正是環上對角節點不通時 PP=3 失敗的原因。
 
**Ring 演算法：為什麼適合無交換器的環**
 
以四台 all_reduce 為例，NCCL 把資料切成 4 塊，每台只傳給下一個鄰居、只從上一個鄰居收：
 
1. 先沿著環轉 3 輪，每轉一輪就把收到的那一塊加上自己的部分；轉完後，每台各握有一塊「全部加總好」的結果（reduce_scatter）。
2. 再沿著環轉 3 輪，把加總好的結果傳給大家；轉完後，每台都有完整結果（all_gather）。
 
整個過程每台只跟左右兩個鄰居講話，剛好對上折疊環的實體接線。所以我們用 `NCCL_ALGO=Ring` 固定只用 Ring 演算法，避免 NCCL 自動選到其他演算法時需要和沒有直連的節點通訊。
 
**協定（protocol）**
 
NCCL 有 Simple、LL、LL128 三種傳輸協定，分別適合不同大小的訊息，預設全部開啟、由 NCCL 自動挑選。NCCL 文件建議只有懷疑某個協定有問題時才手動關閉。本文實測 LL128 在 GB10 環上處理中型訊息特別慢，所以用 `NCCL_PROTO=^LL128` 把它排除（5.5 節）。
 
**怎麼看 nccl-tests 的數字**
 
nccl-tests 會報兩種頻寬：
 
- **algbw：** 資料量 ÷ 花費的時間。
- **busbw：** 換算成每條連線實際承受的頻寬。all_reduce 的換算方式是 busbw = algbw × 2(n−1)/n，n 是台數。
 
busbw 不受台數影響，可以直接拿來跟 ib_write_bw 測到的線路速度比較。本文說的「約 22 GB/s」指的都是 busbw。
 
**本文用到的 NCCL 環境變數**
 
| 變數 | 本文的值 | 作用 |
| --- | --- | --- |
| `NCCL_SOCKET_IFNAME` | `enP7s7` | 握手走哪個網路介面（MGMT） |
| `NCCL_IB_HCA` | `rocep1s0f0,roceP2p1s0f0,rocep1s0f1,roceP2p1s0f1` | 資料走哪些 RDMA 裝置。四個都列出，兩個 PCIe 半邊才會都用到 |
| `NCCL_IB_MERGE_NICS` | `0` | 不把雙埠網卡合併成一個邏輯裝置（預設為 1，會合併）。環上兩個埠各接不同鄰居，要分開 |
| `NCCL_IB_SUBNET_AWARE_ROUTING` | `1` | NVIDIA DGX Spark 多台 NCCL playbook 使用的設定，讓 NCCL 依子網對應到正確的直連網卡（NCCL 通用文件未列出） |
| `NCCL_NET_PLUGIN` | `none` | 不載入外部網路外掛，使用 NCCL 內建的 IB／RoCE 傳輸 |
| `NCCL_ALGO` | `Ring` | 只用 Ring 演算法 |
| `NCCL_PROTO` | `^LL128` | 排除 LL128 協定 |
| `NCCL_DEBUG` | `INFO`（排錯時） | 印出詳細 log，可以確認用了哪些網卡、是否走 RDMA |
 
### KV cache：記憶體除了放模型，還要放「對話」
 
模型每產生一個字，都要回頭參考前面所有內容。為了不每次都從頭重算，vLLM 會把前面每個 token 算過的中間結果（Key 和 Value）存起來，這塊記憶體就叫 **KV cache**。對話越長、同時使用的人越多，KV cache 就佔越多記憶體。
 
![KV cache：記憶體放完模型，剩下的才給對話](images/kv-cache-memory.png)
 
**GB10 的記憶體怎麼分**
 
GB10 的 128 GB 是 CPU 和 GPU 共用的統一記憶體，vLLM 啟動時依 `gpu_memory_utilization` 決定拿多少來用：
 
| 用途 | 說明 |
| --- | --- |
| 模型權重 | 固定大小，模型越大佔越多 |
| KV cache | 權重放完之後剩下的空間，決定能放多長的對話、多少人同時用 |
| 系統與其他程式 | 作業系統、Docker、Open WebUI 等，需要預留 |
 
所以同一台機器，模型越大，留給 KV cache 的空間就越少。一台跑 397B 等級的模型，不只是權重放不下，就算勉強放得下，也沒有空間留給對話。
 
**多台為什麼有幫助**
 
TP=4 時，模型權重切成四份，每台只放 1/4，每台都空出記憶體給 KV cache，KV cache 本身也跟著切到四台。這就是多台換到的東西：**更長的上下文、更多人同時使用，而不是單人更快。**
 
**本文實測**
 
| 模型（TP=4） | 最長上下文（max_model_len） | KV cache 容量 | 等於可以同時放幾段最長對話 |
| --- | --- | --- | --- |
| Qwen3.5-397B（int4） | 262,144 tokens | 約 457 萬 tokens | 約 17 段 |
| DeepSeek V4.1 Flash | 1,048,576 tokens | 約 2,018 萬 tokens | 約 19 段 |
 
兩個模型的 KV cache 容量差了四倍多，原因是不同模型的注意力設計不同，每個 token 要存的 KV 大小差很多。所以「記憶體多大」不能直接換算成「能放多少字」，要看模型。
 
**實際會遇到的三件事**
 
- **上下文上限要自己設：** `max_model_len` 是單一對話的長度上限。我們一開始設 32,768，Open WebUI 對話超過 32K 就出錯；改成 262,144 後解決。設越大，每段對話能用的空間越多，但 KV cache 總量不變，同時能容納的長對話就越少。
- **同時處理幾個請求，也是在分 KV cache：** DeepSeek 的 `max_num_seqs` 設 2 時單人最快；設 16 時可以多人同時用，但四台記憶體用到 471 / 487 GiB，已經接近上限（5.7 節）。
- **重複的開頭可以共用：** vLLM 的 prefix caching 會讓相同的開頭（例如固定的系統提示詞）共用同一份 KV cache，不用每個人重算。監控 dashboard 上的「Prefix 命中率」就是在看這件事。
 
---
 
## 1. 準備知識：GB10 的網路介面與 IP 規劃
 
每台 GB10 有兩個 QSFP port，但作業系統會看到四個網路介面。叢集的接線、IP 規劃和 NCCL 設定都建立在這個事實上，所以先講清楚。（DAC 線材規格請參考 0b 篇，本文不重複。）
 
![GB10 從一台到四台：背面接線](images/cluster-4-1.png)
 
### 一個 port，兩個 PCIe 半邊
 
GB10 內建的 ConnectX-7 以兩個 PCIe 半邊接到系統，每個半邊各對應到兩個 QSFP port 的其中一路。因此每台會出現四個 QSFP 介面：
 
| 介面名稱 | RDMA 裝置 | 屬於 |
| --- | --- | --- |
| enp1s0f0np0 | rocep1s0f0 | P0，第一個半邊 |
| enP2p1s0f0np0 | roceP2p1s0f0 | P0，第二個半邊 |
| enp1s0f1np1 | rocep1s0f1 | P1，第一個半邊 |
| enP2p1s0f1np1 | roceP2p1s0f1 | P1，第二個半邊 |
 
實測單一半邊的 RDMA 頻寬（ib_write_bw）約 108.8 Gb/s。一條 200G 線要同時用到兩個半邊，才能跑到約 178 Gb/s（NCCL 實測 22–23 GB/s）。所以每條線都要設定**兩組 IP**，一個半邊一組。
 
> 沒有接線的 QSFP port，介面會直接從系統消失（`ip a` 看不到），不是顯示 DOWN。接線後介面才會出現。
 
### 兩張網路分開規劃
 
| 網路 | 介面 | 用途 | 速度 |
| --- | --- | --- | --- |
| MGMT 管理網路 | enP7s7（RJ45） | SSH、下載模型、Open WebUI、Tailscale | 接家用或辦公室交換器 |
| QSFP 叢集網路 | 上表四個介面 | 節點之間的 NCCL / RDMA 通訊、模型檔同步 | 每條線約 178 Gb/s |
 
兩張網路不能混用：MGMT 是 10GBASE-T 埠（本文接的是 1G 交換器），叢集通訊一旦走到 MGMT 就會慢到無法使用（第 5 章有實際案例）。
 
### QSFP IP 命名規則
 
我們用一個好記的規則，看 IP 就知道是哪條線、哪一台：
 
- 第一個半邊（enp1s0f*）：`10.100.<線路>.<節點>/24`
- 第二個半邊（enP2p1s0f*）：`10.101.<線路>.<節點>/24`
- `<線路>` 用兩端節點編號組成，例如 GB10-1 和 GB10-2 之間的線就是 `12`。
 
例如 GB10-1 和 GB10-2 之間的線：GB10-1 端是 10.100.12.1 和 10.101.12.1，GB10-2 端是 10.100.12.2 和 10.101.12.2。
MGMT 則建議改成固定 IP（本文用 192.168.101.101–104），並在每台的 `/etc/hosts` 寫入四台的名稱，之後的 SSH、NCCL 指令都可以直接用主機名稱。
 
---
![GB10 從一台到四台：背面接線](images/cluster-4-2.png)
 
## 2. 一台：基準線
 
一台 GB10 用 vLLM 跑 35B 級的 MoE 模型，已經能同時服務十多人。後面每加一台，都拿這一節的數字來比較。
 
**接線：** 只接 MGMT 網路，不需要 QSFP 線。
 
**能跑什麼：** 128 GB 統一記憶體扣掉系統和 KV cache，適合 30B–120B 等級的模型。Qwen4-35B-A3B（FP8）這類每次只啟用少量參數的 MoE 模型最划算。397B 等級的模型一台放不下。
 
**實測：Qwen4-35B-A3B（FP8），單台 vLLM**（vllm bench serve，輸入 1024 / 輸出 256 tokens）
 
| 同時請求數 | 總吞吐量 | 每次輸出間隔（TPOT） | 首字延遲（TTFT） |
| --- | --- | --- | --- |
| 1 | 36.3 tok/s | 26.4 ms | 0.32 s |
| 4 | 85.4 tok/s | 41.7 ms | 0.57 s |
| 16 | 134.9 tok/s | 105.5 ms | 1.18 s |
| 64 | 247.3 tok/s | 179.3 ms | 14.1 s |
 
**解讀：**
 
- 單人很順，首字延遲只有 0.3 秒，比四台跑大模型還快。
- 64 人同時使用時，首字延遲拉到 14 秒：只有一顆 GPU 在做 prefill，大家要排隊。
- 這張表的限制是「模型大小」，不是速度。想要更強的模型或更長的上下文，就得加機器。
 
**從 Ollama 換到 vLLM：** 1a 篇用的 Ollama 適合一個人用。要給團隊共用、需要同時處理多個請求時，vLLM 的批次處理才能撐出上表的吞吐量。多台叢集也都是用 vLLM。
 
---
 
## 3. 兩台：QSFP 直連與 NVIDIA Sync
 
兩台用一條 200G DAC 線直接對接，不需要交換器，實測兩台間 NCCL 頻寬 22–23 GB/s。這是最簡單、也最常見的 GB10 叢集。手動設定 IP、NCCL 驗證與 vLLM TP=2 的完整步驟，請見 [3f 兩台 vLLM](../3f-vLLM-2GB10/TWO-GB10-vLLM.md)。當時那篇沒有用 NVIDIA Sync，整個叢集都是手動建立的，用的是 NVIDIA 官方 playbook 的腳本加上社群工具。現在兩台或三台 GB10 可以用 PC 端的 NVIDIA Sync 更簡單地完成設定。
 
### 接線
 
一條 DAC 線，**兩台插同一個埠號**：GB10-1 P1 ↔ GB10-2 P1（或兩台都插 P0）。這是 NVIDIA 文件對兩台直連的接法；「P0 接 P1」是三台以上才用的接法，兩台這樣接可能在 Sync 檢查拓撲時被擋下。
 ![兩台接線](images/gb10-2node-wiring.png)
 
之後要擴充到三台時，只要把 GB10-1 那頭從 P1 改插 P0，這條線就直接成為三台的線 A，GB10-2 那頭不用動。
 
 
### 設定：用 NVIDIA Sync 建叢集
 
NVIDIA Sync 的 Cluster Assistant 支援 2–4 台 GB10 透過 ConnectX-7 組成叢集。兩台的情況直接用 Sync 最省事：它會在每台寫入 QSFP 的 netplan 設定（`/etc/netplan/99-nvidia-sync-cluster.yaml`），並設定好節點之間的連線。
（四台要用 Sync 建叢集，就必須透過 200G 交換器連接，見第 6 章。）
 
建立前先確認兩件事：
 
1. 兩台的 DGX OS、kernel、驅動和 ConnectX-7 韌體版本一致（DGX Dashboard 可以更新）。
2. 兩台 MGMT 網路互通，且能用主機名稱互相找到。
在 PC 端安裝並啟動 NVIDIA Sync：
 
![sync](images/sync-0.jpg)
用 MGMT IP 把 GB10 加入 Sync，就能從 Sync 直接連線，也可以一併加入 Tailscale 網路：
 
![sync](images/sync-1.jpg)
透過 Sync 把兩台或三台 GB10 加入 Cluster：
 
![sync](images/sync-2.jpg)
以上截圖是當時三台 Cluster 的設定。做成四台時，這個 Cluster 會先刪除，再手動重建。
 
### 驗證：NCCL 第一次登場
 
NCCL 的運作原理見第 0 章。叢集建好後，先用 nccl-tests 的 `sendrecv_perf` 量兩台之間的實際頻寬，確認 RDMA 真的有走 QSFP，而不是退回 MGMT 網路。
 
實測結果（訊息大小 4 GB）：
 
| 條件 | NCCL sendrecv 頻寬 |
| --- | --- |
| MTU 1500 | 22.31 GB/s（約 178 Gb/s） |
| MTU 9000 | 23.00 GB/s |
 
約 178 Gb/s 表示兩個 PCIe 半邊都有用到。如果只有約 11 GB/s，通常是 NCCL 只用到其中一個半邊，要檢查 `NCCL_IB_HCA` 是否列出全部 RDMA 裝置。測試指令如下。
 
#### NCCL 測試指令
 
以下指令都在 head node 執行。前提是每台都編好**同一版本**的 nccl-tests，且彼此可以免密碼 SSH。`-H` 後面的 `:1` 代表每台只跑一個 rank。
 
**編譯 nccl-tests（每台都要做）**
 
```bash
sudo apt-get install -y libopenmpi-dev
git clone -b v2.19.7 https://github.com/NVIDIA/nccl-tests.git ~/nccl-tests
cd ~/nccl-tests
make -j MPI=1 MPI_HOME=/usr/lib/aarch64-linux-gnu/openmpi CUDA_HOME=/usr/local/cuda
# 使用自己編譯的 NCCL 時，再加 NCCL_HOME=$HOME/nccl/build
```
 
NVIDIA playbook 把 nccl-tests 固定在 v2.19.7。v2.20.0 之後加入的 GIN 測試會和系統的 OpenMPI 連結失敗。
 
**兩台：官方腳本（3f 篇的做法）**
 
```bash
bash setup.sh <GB10-2 管理 IP>                              # 只填對方的管理 IP
bash launch.sh --topology direct <GB10-1 管理 IP> <GB10-2 管理 IP>  # 自己、對方
```
 
**兩台：手動測 sendrecv**
 
```bash
mpirun -np 2 -H gb10-1:1,gb10-2:1 \
  -x NCCL_SOCKET_IFNAME=enP7s7 -x OMPI_MCA_btl_tcp_if_include=enP7s7 \
  -x NCCL_IB_HCA=rocep1s0f0,roceP2p1s0f0,rocep1s0f1,roceP2p1s0f1 \
  -x NCCL_IB_MERGE_NICS=0 -x NCCL_NET_PLUGIN=none -x NCCL_IB_SUBNET_AWARE_ROUTING=1 \
  ~/nccl-tests/build/sendrecv_perf -b 1G -e 4G -f 2 -g 1
```
當時是配合 sparkrun cluster monitor 的 TUI 畫面觀察，請見 [3f 兩台 vLLM](../3f-vLLM-2GB10/TWO-GB10-vLLM.md) 
 
### 能跑什麼
 
- **一個大模型分兩台跑（TP=2）：** 合計約 256 GB 記憶體，可以跑一台放不下的模型。我們第一個叢集就是用兩台跑 vLLM。
- **兩台分工：** 一台跑 LLM，另一台跑 ComfyUI 生圖（見 1d 篇）。兩台不必組叢集，但之後要合併時，線已經接好了。
 
### 踩雷
 
- **在 Sync 刪除叢集，不會清掉各台的 netplan。** `99-nvidia-sync-cluster.yaml` 還留在每台機器上，舊的 QSFP IP 也還在。要改接法或重建叢集時，先在每台把這個檔案備份後移除，再執行 `sudo netplan apply`。
- `netplan apply` 執行時，NetworkManager 會短暫重啟，網路斷 1–2 秒是正常的。
 
---
 
## 4. 三台：三角形全互連
 
三台各用兩個 QSFP port 接成三角形，任兩台都直接相連，NVIDIA Sync 也能直接建立。三台是「不接交換器」還能全互連的最大數量。
 
### 接線
 
三條線，每台的 P0 接下一台的 P1，繞一圈回來：
 
| 線 | 兩端 |
| --- | --- |
| A | GB10-1 P0 ↔ GB10-2 P1 |
| B | GB10-2 P0 ↔ GB10-3 P1 |
| C | GB10-3 P0 ↔ GB10-1 P1 |
 
![三台接線](images/gb10-3node-wiring.png)
 
每台的兩個 port 都用掉了。三台時這個「環」剛好也是全互連：從任何一台出發，另外兩台都是鄰居。
 
### 設定
 
和兩台相同，用 Sync 的 Cluster Assistant 一次加入三台即可。我們的經驗是三台一起建立，比先建兩台再加第三台單純。建好後在指定的 head node（我們用 GB10-3）上部署 Open WebUI，作為使用者入口。
</br>背面實際接線--三台
![三台叢集背面接線](images/3node.jpg)
 
### PP=3 還是 TP=3
 
三台我們用 PP=3 跑 Qwen3.5-397B（int4）。三台合計約 384 GB 記憶體，剛好放得下 397B 等級的模型。沒有用 TP=3，是因為 3 常常除不盡模型的 attention head 數（見第 0 章）。
 
### 另一種用法：3+1
 
如果手上有第四台，但只想讓三台組叢集：三台跑大模型，第四台不接 QSFP，獨立跑 ComfyUI 或小模型。這是我們升級到四台之前用過的過渡配置。
 
### 踩雷
 
- 三台的全互連，是因為「三台剛好每台只需要兩個鄰居」。第四台加入後就不成立了，下一章的問題都從這裡開始。
 
---
 
## 5. 四台：無交換器環狀叢集（本期聚焦重點）  
 
四台 GB10 不接交換器、用四條 QSFP 線接成環，手動設定網路後，可以用 vLLM TP=4 跑 Qwen3.5-397B 和 DeepSeek V4.1 Flash。實測環上 NCCL 頻寬約 22 GB/s，和兩台直連相同，環狀接法沒有損失頻寬。代價是：只有相鄰的兩台能直接通訊，NVIDIA Sync 也不支援這種接法。
 
### 5.1 為什麼只能接成環
 
全互連需要每台連到其他三台，也就是每台要三個 port；GB10 只有兩個。所以四台不接交換器時，只能接成一個環：每台接兩個鄰居，**對角的兩台沒有直連**。NCCL 不會經過第三台轉送資料，所以對角兩台之間無法直接用 RDMA 通訊。
 
### 5.2 NVIDIA Sync 不支援 → 手動設定
 
Sync 的 Cluster Assistant 在四台時要求接交換器，不支援四台直接對接。因此我們只用 Sync 管理裝置和 Tailscale，**叢集網路改為手動設定**：自己寫 netplan、自己設 SSH 免密碼、自己用 NCCL 驗證。
 
開始之前，先在 Sync 中解除 Cluster 設定，並順便把四台的 MGMT IP 改成一致的規則（見下表）。
 
### 5.3 接線：折疊環
 
機櫃由上到下放 GB10-1、GB10-2、GB10-3、GB10-4。如果照編號接成 1→2→3→4→1，最後一條線要從最下面拉到最上面。我們改用「折疊環」：環的順序是 **1 → 2 → 4 → 3 → 1**，每條線最多只跨兩格，而且原本三台時的線可以保留兩條。
 
| 節點 | 角色 | MGMT（enP7s7） | P0：enp1s0f0np0 | P0：enP2p1s0f0np0 | P1：enp1s0f1np1 | P1：enP2p1s0f1np1 | P0 接到 | P1 接到 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| GB10-1 | worker | 192.168.101.101 | 10.100.12.1 | 10.101.12.1 | 10.100.13.1 | 10.101.13.1 | GB10-2（R1） | GB10-3（R4） |
| GB10-2 | worker | 192.168.101.102 | 10.100.24.2 | 10.101.24.2 | 10.100.12.2 | 10.101.12.2 | GB10-4（R2） | GB10-1（R1） |
| GB10-3 | head node | 192.168.101.103 | 10.100.13.3 | 10.101.13.3 | 10.100.34.3 | 10.101.34.3 | GB10-1（R4） | GB10-4（R3） |
| GB10-4 | worker | 192.168.101.104 | 10.100.34.4 | 10.101.34.4 | 10.100.24.4 | 10.101.24.4 | GB10-3（R3） | GB10-2（R2） |
 
- MGMT 子網皆為 /24，gateway 192.168.101.254，DNS 8.8.8.8。
- QSFP 子網皆為 /24，不設 gateway 和 DNS，只用於節點之間互連，MTU 9000。
- IP 規則：`10.100.<線路>.<節點>` 給第一個 PCIe 半邊，`10.101.<線路>.<節點>` 給第二個半邊；`<線路>` 是兩端節點編號，例如 `12` 就是 GB10-1 和 GB10-2 之間的線。
 
| 線 | 兩端 | 子網 |
| --- | --- | --- |
| R1 | GB10-1 P0 ↔ GB10-2 P1 | 10.100.12.0/24、10.101.12.0/24 |
| R2 | GB10-2 P0 ↔ GB10-4 P1 | 10.100.24.0/24、10.101.24.0/24 |
| R3 | GB10-4 P0 ↔ GB10-3 P1 | 10.100.34.0/24、10.101.34.0/24 |
| R4 | GB10-3 P0 ↔ GB10-1 P1 | 10.100.13.0/24、10.101.13.0/24 |
 
直連的組合：1↔2、2↔4、4↔3、3↔1。沒有直連：1↔4、2↔3。
 
背面實際接線--四台（從三台升級時，R1、R4 沿用 A、C；R2 是把 B 在 GB10-3 那頭改插到 GB10-4；R3 是新增的線）：
 
![四台背面接線](images/4node.jpg)
 
換成邏輯拓樸來看，就是一個正方形的環（head node 沿用三台時的 GB10-3）：
 
![四台折疊環拓樸](images/gb10-4node-wiring.png)
 
實線是四條 QSFP 直連；虛線的兩組對角沒有線，這就是第 5.6 節 PP=3 失敗的原因。


 
### 5.4 設定步驟
 
從三台的 Sync 叢集升級到四台，我們的實際順序如下：
 
1. **拆掉舊叢集：** 在 Sync 先解除安裝舊叢集上的模型，再刪除叢集；然後到每台手動移除 `99-nvidia-sync-cluster.yaml`（Sync 不會清）。
2. **MGMT 改固定 IP：** 四台設好固定 IP，並寫入 `/etc/hosts`。
 
`/etc/hosts`
```text
127.0.0.1       localhost
# GB10 cluster MGMT
192.168.101.101 gb10-1 GB10-1
192.168.101.102 gb10-2 GB10-2
192.168.101.103 gb10-3 GB10-3
192.168.101.104 gb10-4 GB10-4
```
3. **換線：** 依上表接成折疊環，確認四台 QSFP 介面全部 UP。
4. **寫 QSFP netplan：** 每台新增 `/etc/netplan/99-gb10-ring.yaml`（權限 600），依第 1 章的規則設定 IP，執行 `sudo netplan apply`。以 GB10-3 為例：
 
`/etc/netplan/99-gb10-ring.yaml`
```yaml
network:
  version: 2
  renderer: NetworkManager
  ethernets:
    enp1s0f0np0:   {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.100.13.3/24]}
    enP2p1s0f0np0: {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.101.13.3/24]}
    enp1s0f1np1:   {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.100.34.3/24]}
    enP2p1s0f1np1: {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.101.34.3/24]}
```
 
5. **互 ping 8 個子網：** 每條線兩個子網，全部 ping 通，才代表實體接線和表格一致。
6. **SSH 免密碼：** 四台互相用同一把金鑰登入，vLLM 和 NCCL 的多機啟動都需要。
7. **統一版本：** 四台的 kernel、驅動、ConnectX-7 韌體必須一致。我們的第四台原本韌體是 28.45.4028，用 DGX Dashboard 更新到 28.50.1002 後，原本出現的「供電不足」警告也消失了。注意：CX7 韌體是跟著系統 OTA 更新，不是用 fwupd。
8. **RDMA 測試：** 用 ib_write_bw 逐條測，四條線單一半邊都在 108.8 Gb/s 左右。
**RDMA 測試指令（ib_write_bw）**
 
ib_write_bw 在 `perftest` 套件裡，四台都要安裝：`sudo apt install -y perftest`。
 
每條線先在一端開 server，再從另一端連過去，測 10 秒。`-d` 指定 RDMA 裝置，`-R` 透過 IP 建立連線，所以 client 端要填對方的 QSFP IP：
 
```bash
# server 端（先執行，會等待連線）
ib_write_bw -d <RDMA 裝置> -R -D 10 --report_gbits
# client 端
ib_write_bw -d <RDMA 裝置> -R -D 10 --report_gbits <server 的 QSFP IP>
```
 
四條線的對應（第一個 PCIe 半邊，10.100 網段）：
 
| 線 | server 端 | server 裝置 | client 端 | client 裝置 | client 填的 IP |
| --- | --- | --- | --- | --- | --- |
| R1 | GB10-2 | rocep1s0f1 | GB10-1 | rocep1s0f0 | 10.100.12.2 |
| R2 | GB10-4 | rocep1s0f1 | GB10-2 | rocep1s0f0 | 10.100.24.4 |
| R3 | GB10-3 | rocep1s0f1 | GB10-4 | rocep1s0f0 | 10.100.34.3 |
| R4 | GB10-3 | rocep1s0f0 | GB10-1 | rocep1s0f1 | 10.100.13.3 |
 
以 R1 為例，也可以在 head node 用一段指令跑完：
 
```bash
ssh gb10-2 'timeout 30 ib_write_bw -d rocep1s0f1 -R -D 10 --report_gbits' &
sleep 2
ssh gb10-1 'ib_write_bw -d rocep1s0f0 -R -D 10 --report_gbits 10.100.12.2'
wait
```
 
看 `BW average[Gb/sec]` 那一欄，每條線約 108.8 Gb/s 就正常。
 
要測第二個 PCIe 半邊，把裝置換成 `roceP2p1s0f0` / `roceP2p1s0f1`，IP 換成 `10.101` 網段（例如 R1 填 10.101.12.2）。一條 200G 線的兩個半邊加起來，才是 NCCL 跑到 22–23 GB/s 的來源。
 
9. **NCCL 測試：** 四台 all_reduce（下一節）。
 
10. **啟動 vLLM TP=4。**
 
```bash
# 步驟 3：確認四個 QSFP 介面都 UP
ip -br link | grep -E 'enp1s0|enP2p1s0'
# 步驟 5：以 GB10-1 為例，ping 兩個鄰居的兩個半邊
ping -c 3 10.100.12.2 && ping -c 3 10.101.12.2   # R1 → GB10-2
ping -c 3 10.100.13.3 && ping -c 3 10.101.13.3   # R4 → GB10-3
```
 
#### 用 IP 核對實體接線
 
四條線在機櫃裡繞來繞去，從照片很難逐條追到兩端。比較可靠的方法是看 IP：每個子網只會出現在一條線的兩端，所以從 IP 的第三碼就能知道這個埠接到哪一台（`12` = GB10-1↔GB10-2，`24` = GB10-2↔GB10-4，以此類推）。在 head node 執行 check-ring-wiring.sh：內容如下
 
```bash
for h in gb10-1 gb10-2 gb10-3 gb10-4; do
  echo "== $h"
  ssh $h 'for i in enp1s0f0np0 enp1s0f1np1; do printf "%-13s %s\n" $i "$(ip -4 -o a show $i | awk "{print \$4}")"; done'
done
```
 
接線正確時應該看到（enp1s0f0np0 = P0、enp1s0f1np1 = P1）：
 
```text
== gb10-1
enp1s0f0np0   10.100.12.1/24    ← R1，接 GB10-2
enp1s0f1np1   10.100.13.1/24    ← R4，接 GB10-3
== gb10-2
enp1s0f0np0   10.100.24.2/24    ← R2，接 GB10-4
enp1s0f1np1   10.100.12.2/24    ← R1，接 GB10-1
== gb10-3
enp1s0f0np0   10.100.13.3/24    ← R4，接 GB10-1
enp1s0f1np1   10.100.34.3/24    ← R3，接 GB10-4
== gb10-4
enp1s0f0np0   10.100.34.4/24    ← R3，接 GB10-3
enp1s0f1np1   10.100.24.4/24    ← R2，接 GB10-2
```
 
（箭頭後的說明是為了閱讀加上的，實際輸出只有介面名稱和 IP。）IP 只代表設定檔怎麼寫，要搭配上面的互 ping 一起看：IP 對、而且 ping 得通，才證明實體線真的接在這兩個埠上。
 
想確認哪一個實體埠是 P0，可以讓網卡閃燈：`sudo ethtool -p enp1s0f0np0 10`，那個埠的燈會閃 10 秒。
 
 
### 5.5 NCCL 深入：環上的調校
 
四台 all_reduce 時，rank 的順序要照實體環排列（我們是 GB10-3 → GB10-1 → GB10-2 → GB10-4），並指定 `NCCL_ALGO=Ring`，讓 NCCL 只跟相鄰的節點通訊。
 
實測結果（nccl-tests all_reduce，四台）：
 
| 訊息大小 | NCCL 預設 | NCCL_PROTO=Simple | NCCL_PROTO=^LL128 |
| --- | --- | --- | --- |
| 8 B–2 KB | 42–59 µs | 55–76 µs | **27–35 µs** |
| 32 KB | 70–77 µs | 75–96 µs | **48 µs** |
| 512 KB | 531 µs | 299 µs | **191 µs** |
| 2 MB | 1,201 µs | 770 µs | 856 µs |
| 512 MB（busbw） | 21.7 GB/s | 21.9 GB/s | — |
 
三個結論：
 
- **大訊息 busbw 約 22 GB/s，和兩台直連相同**，環狀接法沒有損失頻寬。
- **NCCL 預設在 128 KB–2 MB 區間選到 LL128 協定，表現很差**（1 MB 比 4 MB 還慢）。加上 `NCCL_PROTO=^LL128`（排除 LL128）後，中小型訊息快 2–3 倍。
- **MTU 9000 沒有明顯差異：** sendrecv 從 22.31 提高到 23.00 GB/s，但 vLLM 實際推論速度幾乎不變。我們保留 9000，但它不是必要設定。
 
套到 vLLM 的實際效果約 ±5%：單人每 token 時間少約 1 ms。這說明**瓶頸不在環狀網路**，通訊只占單人推論時間的一成以內，主要瓶頸是記憶體頻寬。
 
### 5.6 反例1：PP=3 在環上失敗，TP=4 成功
 
我們原本的規劃是在四台環上用其中三台跑 PP=3，第四台留給 ComfyUI。結果失敗，問題出在規劃本身：
 
- **用 RDMA：** NCCL 初始化時，每個 rank 都要和其他 rank 建立連線。三台中有一組是對角（沒有直連），連線逾時，無法啟動。
- **改走 TCP：** 可以啟動，但流量改走 MGMT 網路，每台約 970 Mb/s 就跑滿，速度慢到無法使用。
 
```text
ibv_modify_qp ... 10.100.13.3 → 10.100.24.2 Connection timed out
```
 
改用 TP=4 + `NCCL_ALGO=Ring` 後就成功了：四台都加入，環上每個節點只需要跟左右鄰居傳資料，剛好符合實體接線。**在無交換器的四台環上，要嘛四台一起用，要嘛只用相鄰的兩台（TP=2），不能任選三台。**
 
#### 反例 2：四台已經接好環，還想同時展示 PP=3？
 
想讓三台之間任兩台都能通訊，唯一的路是讓 NCCL 改走 MGMT。但 MGMT 接的是 1G 交換器，光是啟動模型就要等非常久，實際上無法使用，視同失敗所以放棄。
 
### 5.7 成果：兩個大模型
 
| 項目 | Qwen3.5-397B（int4） | DeepSeek V4.1 Flash |
| --- | --- | --- |
| 模型大小 | 每台約 212 GB | 475 GiB |
| 啟動時間 | 約 410 秒 | 約 681 秒 |
| 最長上下文 | 262,144 tokens | 1,048,576 tokens |
| KV cache 容量（說明見第 0 章） | 約 457 萬 tokens | 約 2,018 萬 tokens |
| 四台記憶體用量 | 約 452 / 522 GB | 約 471 / 487 GiB |
| 單人 prefill | 約 2,650 tok/s | — |
| 單人輸出速度 | 約 41–44 tok/s | 約 26–34 tok/s（依並行設定） |
 
多人併發（vllm bench serve，輸入 1024 / 輸出 256 tokens，已加 `^LL128`）：
 
| 同時請求數 | Qwen3.5-397B 總吞吐 / TTFT | DeepSeek（max_num_seqs 16）總吞吐 / TTFT |
| --- | --- | --- |
| 1 | 36.4 tok/s / 1.03 s | 23.1 tok/s / 1.47 s |
| 4 | 85.6 tok/s / 1.48 s | 69.0 tok/s / 1.23 s |
| 16 | 140.6 tok/s / 4.70 s | 121.2 tok/s / 1.21 s |
| 64 | 226.7 tok/s / 7.67 s | 117.9 tok/s / 90.2 s（超過 16 個請求要排隊） |
 
**怎麼解讀：**
 
- 以每人至少 20 tok/s 算流暢，Qwen3.5-397B 約可同時服務 4–6 人；以 10 tok/s 為可接受，約 16 人。20–30 人的小團隊可以共用。
- 平常給團隊用 Qwen：總吞吐約是 DeepSeek 的 1.8 倍，每人速度也較快。
- 超長文件、大型程式碼庫、長時間 agent 任務用 DeepSeek：1M 上下文是它的強項。
- DeepSeek 的 `max_num_seqs`（同時處理的請求數）是取捨：設 2 時單人最快但 4 人以上就排隊；設 16 時可多人用，但單人速度下降、記憶體也到上限。
 
<!-- 圖片待補：images/owui-tp4.jpg（Open WebUI 使用畫面） -->
 
### 5.8 維運
 
- **模型同步走 QSFP：** 475 GiB 的 DeepSeek 先下載到一台，再用 rsync 經 QSFP 同時複製到兩台鄰居，最後再複製到第四台，共 41 分鐘。每條約 360–430 MB/s，瓶頸是 SSH 單核加密，不是網路。Hugging Face 新版快取的模型資料夾是 symlink，複製時要加 `rsync -L`，計算大小要用 `du -sL`。
- **切換模型：** 兩個模型四台都有，同時只跑一個。停掉後重新啟動另一個，Qwen 約 7 分鐘、DeepSeek 約 11 分鐘。
- **共用模型別名：** 啟動時加 `--served-model-name <原名> gb10-llm`，Open WebUI 的自訂模型固定指向 `gb10-llm`，切換模型時前端不用改設定。
- **監控：** 每台跑一個輕量 agent，head node 上的 dashboard 顯示四台的 GPU、記憶體、溫度和環狀拓樸，說明見下方「監控 dashboard」。
- **散熱：** DeepSeek 滿載時環上流量約 29 Gb/s，head node 的 CPU 溫度到 92°C。四台放在同一個機櫃時，通風設計要特別注意。
 
#### 監控 dashboard
 
四台叢集跑起來之後，最常要確認的是：四台是不是都在工作、記憶體還剩多少、環上的流量和溫度正不正常。我們在 head node 放了一個簡單的 dashboard，一個頁面就能看完整個叢集。
 
![GB10-Cluster 監控 dashboard](images/dashboard-4node.png)
 
**架構**
 
- **agent：** 每台各跑一個（systemd 服務，port 9101），讀取 CPU、記憶體、溫度、`nvidia-smi` 的 GPU 資訊，以及每個網路介面的 TCP 與 RDMA 流量計數器。
- **server：** 跑在 head node 的 Docker 容器裡（port 8091），每秒向四台 agent 和 vLLM 的 `/metrics` 拉一次資料，整理好給網頁讀取。
- **拓樸自動偵測：** 不用手動設定接線。server 會把不同節點上「位在同一個子網」的介面配成一條線，自動排出 R1–R4 的環。
 
**畫面怎麼看**（截圖是 Qwen3.5-397B TP=4、一個人正在對話時）
 
| 區塊 | 顯示內容 | 這張截圖的讀數 |
| --- | --- | --- |
| 生成速度 | 每秒輸出的 tokens，附近 2 分鐘曲線與峰值 | 41 tok/s（峰值 42） |
| 請求、首字延遲 | 執行中與排隊的請求數、平均 TTFT | 1 個執行中，TTFT 1.46 秒 |
| KV cache、Prefix cache 命中 | KV cache 使用率、prefix caching 命中率（見第 0 章） | 0.6%、0.0% |
| 推測解碼 | 草擬 token 接受率與每步 token 數 | 這個模型沒有開啟 |
| 最大上下文 | `max_model_len` | 262,144 tokens |
| QSFP 環狀拓樸 | 每台 GPU 使用率與 TP rank，每段線路的即時流量 | 每段約 1.3 Gb/s，全環合計 5.09 Gb/s |
| 節點表 | 依環的順序列出 GPU、統一記憶體、功耗、溫度、CPU | 四台 GPU 92–93%，記憶體 106–109 / 122 GiB |
| 合計列 | 總功耗、總記憶體、最高溫度 | 117.5 W、429 / 487 GiB、CPU 最高 91°C |
 
**從這張截圖看得出的三件事**
 
- **環上流量很低：** 一個人對話時，整個環只有約 5 Gb/s，每段約 1.3 Gb/s，遠低於 200G 線的上限。這和 5.5 節的結論一致：瓶頸不在網路。
- **四台負載平均：** TP=4 每台各算 1/4，所以四台的 GPU 使用率和記憶體用量幾乎一樣。如果某一台明顯偏低，通常代表那台出了問題。
- **head node 最熱：** GB10-3 除了擔任 TP rank 0，還要處理 API 和 Open WebUI，CPU 溫度 91°C，比其他三台高 15°C 以上。散熱要優先照顧 head node。
 
**換成 DeepSeek V4.1 Flash 時**
 
![GB10-Cluster 監控 dashboard（DeepSeek V4.1 Flash）](images/dashboard-4node-ds.png)
 
同一個 dashboard，換成 DeepSeek 跑一段約 8,000 tokens 的長 prompt：
 
- **推測解碼有作用：** 草擬 token 接受率 43%，每步平均產生 2.6 個 token，生成速度 46 tok/s（峰值 53）。實際對話的接受率比 5.7 節用隨機資料測試時高，所以速度也比併發測試表上的數字快。
- **Prefix cache 命中 45.7%：** 同一份長文件連續提問時，前面的內容不用重算。
- **環上流量約 12.4 Gb/s：** 比 Qwen 單人時高，但仍遠低於線路上限。
- **記憶體 473 / 487 GiB：** 已經接近上限，和 KV cache 那一節講的取捨一致。
 
> dashboard 和 agent 都沒有登入驗證，只適合在內網或 Tailscale 上使用，不要直接對外公開。
 
 
 
 
 
---
 
## 6. 什麼時候需要交換器
 
四台以內，只要固定「四台一起用」，無交換器的環就夠了；需要任意組合節點、超過四台，或想用 NVIDIA Sync 一鍵建立叢集時，就要接交換器。
 
### 無交換器環狀的限制
 
| 限制 | 說明 |
| --- | --- |
| 對角節點無法直接通訊 | 只能四台一起用，或用相鄰的兩台；不能任選三台（5.6 節） |
| 最多四台 | 每台只有兩個 port，再加第五台環會變更長，不在 NVIDIA 支援範圍 |
| NVIDIA Sync 不支援 | 四台環狀要手動設定 netplan、SSH、NCCL，維護全靠自己 |
| 換線就要改設定 | 接線和 IP 綁在一起，搬動或換線後要重新對照 |
 
### 接交換器後的差別
 
- **任兩台都能直接通訊：** 可以任意切成 2+2、3+1、四台一起，不用改線。
- **可以超過四台：** 擴充只受交換器 port 數限制。
- **回到官方支援的做法：** NVIDIA Sync 的 Cluster Assistant 四台時就是要求接交換器。
- **設定變單純：** 每台的 QSFP 介面接到同一個網段，不必規劃每條線的子網。
 
### 交換器要注意的規格
 
- **port 速度要對得上：** GB10 的 QSFP 是 200G，DAC 線建議用 0b 篇介紹的 400G QSFP112。交換器端也要是 QSFP112，否則會降速到 100G 或無法連線。
- **port 數量：** 每台 GB10 有兩個 QSFP port，要跑滿頻寬就需要兩個交換器 port，四台就是 8 個。
- **支援 RoCE：** NCCL 跑 RDMA over Converged Ethernet，交換器需要支援無損傳輸相關功能（如 PFC、ECN）。
- **線長：** QSFP112 DAC 約 1.5–2 m，交換器和 GB10 最好放在同一個機櫃；距離更遠要改用 AOC 或光模組。
 

NVIDIA Sync 0.162.0-9 版已經改成「Ring using four cables」，也就是說，你手動做的四台無交換器環狀，現在 NVIDIA Sync 的 Cluster Assistant 已經正式支援了。
> **官方支援更新（NVIDIA Sync 0.162.0-9）**
> NVIDIA Sync 的 Cluster Assistant 從這個版本開始，已正式支援四台 GB10／DGX Spark 用四條線組成無交換器環狀。早期版本四台必須接交換器，本文的四台環狀當時是手動設定的。

| 台數 | 直接連線（不用交換器） | 使用交換器 |
|---|---|---|
| 2 | 一條線對接 | 每台一條線到交換器 |
| 3 | 三條線組成環狀 | 每台一條線到交換器 |
| 4 | 四條線組成環狀 | 每台一條線到交換器 |
| 5–8 | 不支援 | 每台一條線到交換器 |

使用 Cluster Assistant 前要注意：

- 所有節點都要更新到 2026 年 4 月或更新版本的系統軟體，並且先加入 NVIDIA Sync。
- 直連和交換器不能混用，每條連線只用一條線。
- 精靈會測試每條連線，速度必須達到 184 Gbit/s 以上才算通過。
- 它只負責設定 ConnectX-7 網路和節點之間的 SSH 免密碼登入，**不會設定 NCCL、vLLM、Slurm 或 Kubernetes**。這些還是要照本文後面的章節自己設定。
- 叢集建好之後如果要加節點（例如從三台擴到四台），必須刪掉原本的叢集重新建立。

參考：[NVIDIA Sync — Cluster Assistant](https://docs.nvidia.com/sync/latest/cluster-assistant.html)


 
---
 
## 7. 總結：怎麼選台數
 
先決定要跑多大的模型、多長的上下文，再回推台數；速度和同時使用人數，一台到四台的差距沒有想像中大。
 
| 配置 | QSFP 線材 | 合計記憶體 | 代表模型（本文實測） | 建置方式 | 難度 |
| --- | --- | --- | --- | --- | --- |
| 一台 | 0 | 128 GB | Qwen4-35B-A3B，64 人總吞吐 247 tok/s | 單機 vLLM | 低 |
| 兩台直連 | 1 | 256 GB | 一台放不下的中大型模型（TP=2） | NVIDIA Sync | 低 |
| 三台三角形 | 3 | 384 GB | Qwen3.5-397B（PP=3） | NVIDIA Sync | 中 |
| 四台環狀（無交換器） | 4 | 512 GB | Qwen3.5-397B、DeepSeek V4.1 Flash 1M 上下文（TP=4） | 手動設定 | 高 |
| 四台以上＋交換器 | 每台 1–2 條＋交換器 | 依台數 | 可任意組合 | NVIDIA Sync | 中（需規劃交換器） |
 
**選擇建議：**
 
- **個人或小團隊、只需要一般能力的模型：** 一台就夠，35B 級 MoE 模型已能服務十多人。
- **想跑一台放不下的模型：** 兩台直連，用 Sync 建立最簡單。
- **要跑 400B 等級的模型：** 三台或四台。三台還能用 Sync；四台環狀能多出記憶體給更長的上下文，但要自己維護網路設定。
- **需要彈性分配、或之後還會擴充：** 直接規劃交換器，省掉日後改線和重新設定的成本。
 
> 四台環狀上的 TP=2（只用相鄰兩台）本文未實測。
 
---
 
## 8. 附錄：設定範例、測試指令、常見錯誤與機櫃
 
### A. 四台的 QSFP IP 一覽
 
| 節點 | enp1s0f0np0（P0） | enP2p1s0f0np0（P0） | enp1s0f1np1（P1） | enP2p1s0f1np1（P1） |
| --- | --- | --- | --- | --- |
| GB10-1 | 10.100.12.1 | 10.101.12.1 | 10.100.13.1 | 10.101.13.1 |
| GB10-2 | 10.100.24.2 | 10.101.24.2 | 10.100.12.2 | 10.101.12.2 |
| GB10-3 | 10.100.13.3 | 10.101.13.3 | 10.100.34.3 | 10.101.34.3 |
| GB10-4 | 10.100.34.4 | 10.101.34.4 | 10.100.24.4 | 10.101.24.4 |
 
### B. netplan 範例（GB10-1）
 
檔案 `/etc/netplan/99-gb10-ring.yaml`，權限設為 600。`/etc/netplan/` 底下其他 MGMT 的檔案不要動。
 
```yaml
network:
  version: 2
  renderer: NetworkManager
  ethernets:
    enp1s0f0np0:   {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.100.12.1/24]}
    enP2p1s0f0np0: {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.101.12.1/24]}
    enp1s0f1np1:   {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.100.13.1/24]}
    enP2p1s0f1np1: {dhcp4: false, dhcp6: false, mtu: 9000, addresses: [10.101.13.1/24]}
```
 
```bash
sudo nano /etc/netplan/99-gb10-ring.yaml      # 貼上上面的內容，IP 依各台修改
sudo chmod 600 /etc/netplan/99-gb10-ring.yaml
sudo netplan apply
ip -br a | grep -E 'enp1s0|enP2p1s0'   # 確認四個介面 UP 且 IP 正確
```
 
### C. NCCL 測試指令（示意，依環境調整）
 
四台 all_reduce，rank 順序照實體環排列，在 GB10-3 上執行：
 
```bash
mpirun -np 4 -H gb10-3:1,gb10-1:1,gb10-2:1,gb10-4:1 \
  -x NCCL_SOCKET_IFNAME=enP7s7 -x OMPI_MCA_btl_tcp_if_include=enP7s7 \
  -x NCCL_IB_HCA=rocep1s0f0,roceP2p1s0f0,rocep1s0f1,roceP2p1s0f1 \
  -x NCCL_IB_MERGE_NICS=0 -x NCCL_NET_PLUGIN=none -x NCCL_IB_SUBNET_AWARE_ROUTING=1 \
  -x NCCL_ALGO=Ring -x NCCL_PROTO=^LL128 \
  ~/nccl-tests/build/all_reduce_perf -b 8 -e 512M -f 2 -g 1
```
 
兩台頻寬驗證把 `-np` 改成 2、主機改成相鄰的兩台，程式改用 `sendrecv_perf`。
 
### D. vLLM 環狀叢集用的 NCCL 環境變數
 
```text
NCCL_NET_PLUGIN=none
NCCL_IB_SUBNET_AWARE_ROUTING=1
NCCL_IB_MERGE_NICS=0
NCCL_ALGO=Ring
NCCL_PROTO=^LL128
```
 
### E. 常見錯誤
 
| 症狀 | 原因 | 解法 |
| --- | --- | --- |
| QSFP 介面在 `ip a` 看不到 | 該 port 沒有接線 | 接線後介面才會出現 |
| 刪除 Sync 叢集後舊 QSFP IP 還在 | Sync 不會清各台 netplan | 手動移除 `99-nvidia-sync-cluster.yaml` 後 `netplan apply` |
| 執行 `netplan apply` 時網路斷 1–2 秒 | NetworkManager 重新啟動 | 正常現象 |
| NCCL 只有約 11 GB/s | 只用到一個 PCIe 半邊 | `NCCL_IB_HCA` 列出全部四個 RDMA 裝置 |
| 三台 all_reduce 或 PP=3 連線逾時、被拒 | 環上有一組是對角，沒有直連 | 改用四台 TP=4，或只用相鄰兩台 |
| 四台 NCCL 測試卡住不動 | 其中一台缺 libnccl2，或 nccl-tests 版本不一 | 四台安裝相同版本的 NCCL，用同一版 nccl-tests |
| 128 KB–2 MB 訊息特別慢 | NCCL 預設選到 LL128 協定 | 設 `NCCL_PROTO=^LL128` |
| 出現 `Authorization required, but no authorization protocol specified` | X11 的警告，與 NCCL 無關 | `unset DISPLAY` |
| 第四台出現供電不足警告 | 韌體版本較舊 | DGX Dashboard 更新到與其他節點相同版本 |
| 複製的模型資料夾大小只有幾 GB | Hugging Face 快取是 symlink | 用 `du -sL` 查大小、`rsync -L` 複製 |
| 叢集啟動時 CPU 溫度到 90°C 以上 | 四台同機櫃滿載 | 加強機櫃通風、保留前後進出風空間 |
 
 
 
### F. 手搓 10 吋 12U 機櫃 , 幫這四台找個機櫃好好安置~


![RACK](images/rack-front-1.jpg)
![RACK](images/rack-front-2.jpg)

 
![手搓 10 吋 12U 機櫃配置](images/rack-12u-layout.svg)
 
**成本估算**
 
| 項目 | 規格 | 數量 | 原幣金額 | 新台幣 | 備註 |
| --- | --- | --- | --- | --- | --- |
| 10 吋 12U 機櫃 | 621 + 164 RMB | 1 | RMB 785 | 約 NT$3,907 | 含層板、配件、PDU 等；依臺灣銀行 2026/12/14 人民幣即期賣出 4.977 換算 |
| 上蓋板、前蓋板 | 壓克力 25 × 25 cm | 3 片＋配件 | — | NT$568 | 含壓克力配件 |
| 網路線 | 50 cm | 4 條 | — | NT$288 | 每條約 NT$72 |
| HDMI 欺騙器 | — | 4 個 | — | 待填 | 不接螢幕時模擬顯示器 |
| 進氣風扇＋調速器 | — | 風扇 3 個＋調速器 1 個 | — | NT$287 | 改裝用的材料未計入 |
| 風扇 | InWin EGO AE120 | 1 | — | NT$0 | InWin 好朋友贊助 |
| MGMT 交換器 | MikroTik RB260GS | 1 台 | — | NT$0 | 用了很多年的舊品沿用 |
| **合計** | | | | **約 NT$5,050＋HDMI 欺騙器** | 不含 GB10 主機與 QSFP 線材 |
 
> 人民幣金額以撰文當天匯率換算，實際支付金額依付款方式（信用卡匯率、手續費、運費）而定。
 
- 機櫃的層板和配件建議一次買齊，以免不夠還要再下單。
- 前蓋板也可以用 3D 列印，考量成本，我們用壓克力手工裁切。
 
---
 
## 結語
就只是在 2026 年底留個紀錄，整篇由工人大叔智慧＋Claude 協作完成。本篇內容如果有錯，那就是錯的。
## 如果您在展場看到這一櫃~~敬請膜拜~~ 但請勿 拍打餵食~ 
