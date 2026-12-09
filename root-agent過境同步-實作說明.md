# 實作說明：讓 root-agent 在過境期間與 root-server 同步，不再錯過過境

> **給執行的 LLM**：本檔是**已決定要做**的任務，請依下列規格實作。
> - 範圍只限本檔列出的檔案。
> - 不要處理 `專題方向差異（待人決定）.md`、`發現問題.md` 的項目，也不要動上層 `scripts/` 的 minikube 實驗。

- 撰寫日期：2026-12-04。依使用者指示覆寫本檔，並改了檔名。
  - 本檔前身是 `satctl與satctl_30指令-實作說明.md`，更早是 `星地鏈路netem模擬-實作說明.md`。這兩個任務都已實作完成：VM 上 `~/.local/bin/satctl`、`satctl_30` 都可以用；儀表板的依軌道 netem 鏈路模擬也已經在運作。
- 只修改 Windows 上的 repo（`C:\Users\USER\Desktop\spire`），**不要直接改 VM 的 `~/spire`**，由使用者自己同步。
- `nested-spire/` 與 `nested-spire_30x/` 兩份部署都要改，兩份的 `dashboard/app-smt.py` 必須維持逐位元組相同（目前 `cmp` 相同）。兩份 `docker-compose.yaml` 只能在 bridge 名稱上不同。
- 以下路徑相對於 repo 根目錄；行號是 2026-12-04 Windows 的版本。

---

## 1. 背景：x30 下 root-agent 每次都錯過過境，憑證到期後 Leader 停擺

### 1.1 實測經過（VM，`nested-spire_30x`，x30，`ca04c35`，2026-12-04，以下為台灣時間）

- 12:33:10 部署。root-agent 認證成功，Agent-SVID 效期 96 分鐘，**14:09:11 到期**。
- 12:34:56 起，儀表板的鏈路模擬（依軌道，不可見時 netem 遺失 100%）開始阻斷，root-agent 同步失敗。
- SPIRE agent 失敗後會自動退避，重試間隔一路拉長：10 → 15 → 20 → 30 → 38 → 63 → 89 → 137 → 179 → 265 秒，之後約 **4 分鐘**一次。
- 13:18 起進入換發期，改成約每 **2 分鐘** reattest 一次，每次約 3 秒。
- 14:09:57 憑證過期又換發不到，root-agent 結束。之後 Docker 約每 **63 秒**重啟一次，每次只試約 3 秒。到 14:42 已重啟 42 次。
- 每次過境（鏈路可通）都和 root-agent 的嘗試錯開：

| 過境（可通） | 長度 | 最近的嘗試 | 結果 |
|---|---|---|---|
| 12:50:26–34 | 8 秒 | 12:49:02、12:52:51 同步 | 錯過 |
| 12:53:32–46 | 14 秒 | 12:52:51、12:56:50 同步 | 錯過 |
| 13:38:25–34 | 9 秒 | 13:37:29、13:39:22 reattest | 錯過 |
| 13:41:32–46 | 14 秒 | 13:41:27 reattest（約 13:41:30 結束，早 2 秒） | 錯過 |
| 14:05:05–21 | 16 秒 | 14:04:05、14:05:57 reattest | 錯過 |
| 14:26:25–33 | 8 秒 | 14:26:15 重啟（約 14:26:18 結束） | 錯過 |
| 14:29:32–45 | 13 秒 | 14:29:25 重啟（約 14:29:28 結束，早 4 秒） | 錯過 |

- 結果：Leader 停擺，nestedA-server 失去網路；7 顆的 workload 憑證都過期、從樹上移除；成員 fail-closed。
- 證據的來源：`docker logs nested-spire_30x-root-agent-1`、`telemetry/linksim.csv`、儀表板的事件紀錄。

### 1.2 根本原因
1. **過境長度被壓縮**：x30 把每次過境（真實約 4–8 分鐘）壓縮成 **8–16 秒**。過境之間的間隔（21–45 分鐘）和 96 分鐘的效期相比是夠的，問題不在間隔。
2. **SPIRE 的重試計時沒有縮放**：同步失敗後的退避最長約 4 分鐘、換發時每 2 分鐘 reattest、結束後 Docker 每 63 秒重啟。每次嘗試都只是一個約 3 秒的時間點，要落在 8–16 秒的開窗裡，機率約只有 5–20%。而且只要一直沒成功，退避就不會重置。
3. **換發本身很快**（1–3 秒）。只要有一次嘗試落在過境期間，就很可能成功。所以要修的是讓「嘗試」**對準**「過境開始的時間」，而不是讓過境變長。
4. 原速（`real`）的過境有 4–8 分鐘，比最長的退避還長，不會發生這個問題。但本檔的做法兩種 profile 都適用。

### 1.3 為什麼不能直接在過境開始時重啟 root-agent
重啟會讓 SPIRE agent 的退避歸零，啟動後馬上同步。如果憑證已過期，也會馬上重新認證。這正是我們要的效果。

但目前 **root-agent 擁有 Leader 的網路空間**：`nestedA-server`、`smt-manager` 都是 `network_mode: "service:root-agent"`（`spire-tutorials/docker-compose/nested-spire/docker-compose.yaml` 第 85 行，smt-manager 同樣）。重啟 root-agent 會讓這兩個留在已經不存在的舊網路空間，每次都要 `recover-leader`。

另外，nestedA-server 的 KeyManager 是 `memory`，重啟它會產生新的中介 CA。所以要先把網路空間的擁有者換成一個不會重啟的容器（2.1），之後才能安全地重啟 root-agent（2.2）。

---

## 2. 要做的修改

### 2.1 Leader 的網路空間改由獨立的 holder 容器擁有
1. 新增 `sat-revocation/cmd/netns-holder/main.go`：一個只會等待的程式。
   - 等到收到 `SIGTERM`／`SIGINT` 後結束，結束碼 0。不做其他事、不開連接埠。
   - `CGO_ENABLED=0` 靜態編譯。
   - `set-env.sh` 第 232 行的 `go build` 清單加上 `./cmd/netns-holder`，兩份部署的 `scripts/set-env.sh` 都要改。
2. 兩份 `docker-compose.yaml` 新增服務 `leader-net`：
   - `image: ghcr.io/spiffe/spire-agent:1.11.2`，`entrypoint: ["/opt/sat/bin/netns-holder"]`，掛載 `../../../sat-revocation/bin/netns-holder:/opt/sat/bin/netns-holder:ro`。比照 `root-ca-keeper` 的做法，用已經下載過的 image，不另外拉。
   - `hostname: root-agent`，讓現有的 hostname 保持不變。
   - `restart: unless-stopped`。
   - `networks`：原本 `root-agent` 的 `ground_link: {}` 和 `space_net`（`aliases: [nestedA-server]`）**整段移到這裡**。
3. `root-agent`、`nestedA-server`、`smt-manager` 都改成 `network_mode: "service:leader-net"`，`depends_on` 加上 `leader-net`。
   - `root-agent` 拿掉 `networks:` 和 `hostname:`，因為 `network_mode: service:` 不能同時設定。`pid: "host"` 保留。
   - 調整 `root-agent` 上方的註解：重啟 root-agent 不再影響另外兩個。
4. 所有「用 root-agent 代表 Leader 網路」的地方，都改成 `leader-net`：
   - `sat-revocation/scripts/test-revocation.py`：
     - `leader_url()`（約第 71 行）讀 `space_net` IP 的容器。
     - `GROUND_NET`、`ground(up)`（約第 230、297–302 行）切斷／接回星地網路的容器，改成 `cname("leader-net")`。
     - T4 拔掉 agent5 的部分不用改。
   - `spire-tutorials/docker-compose/nested-spire/dashboard/app-smt.py`：
     - `root_agent_wait()`（第 391 行）檢查「在不在 ground_link 上」的容器。
     - `ground_link_state()` 等只看 root-server 的地方不用改。
5. **Leader 停擺的判斷**改成新的結構：
   - 涉及的函式：`satctl.py` 的 `leader_problem()`（第 117 行，`LEADER_SVCS` 第 59 行）、`app-smt.py` 的 `leader_problem()`、`test-revocation.py` 的 `leader_down()`（約第 288 行）。
   - `leader-net` 不在運行：停擺，原因「Leader 的網路空間（leader-net）不在運行」。
   - `nestedA-server` 或 `smt-manager` 的 `StartedAt` 早於 `leader-net`：停擺，原因「留在舊的網路空間」。這是原本對 root-agent 的判斷，改成比對 leader-net。
   - `root-agent` 不在運行（restarting／exited）：**仍算停擺**。這時 nestedA-server 雖然有網路，但拿不到上游中介 CA，Workload API socket 也不見了。不過原因要改成「root-agent 未運行（憑證過期或認證失敗），下一次過境會自動重試」，不再寫「nestedA-server、smt-manager 也已斷網」。
   - **root-agent 比 nestedA-server 晚啟動不再算停擺**，因為 2.2 每次過境都會重啟它。
6. `satctl.py` 的 `cmd_recover_leader()`：
   - 先確認 `leader-net` 在運行，不在就 `docker compose up -d leader-net`。
   - 再重啟 root-agent，等 healthcheck 通過，做法同現在。
   - **只有在 2.1-5 判定「留在舊的網路空間」時**才重啟 nestedA-server、smt-manager。
   - 成員的處理不變。
7. **已部署的系統要重新部署**：改用 holder 需要 `clean-env.sh` 加 `set-env.sh <profile>`。在兩份部署的 README 和 `功能與使用說明.md` 註明這一點。

### 2.2 過境開始時重啟 root-agent（`app-smt.py`）
1. 新增 `kick_root_agent(reason)`：在背景執行緒中執行，同一時間只能有一個。
   - `docker restart -t 2 <PROJECT>-root-agent-1`。root-agent 在 `restarting` 狀態時也有效，而且會略過 Docker 的重啟退避。
   - 重啟前記下 root-server 上這個 agent 的 `x509svid_expires_at`，以及序號（`spire-server agent list -output json`）。
   - 重啟後每 1 秒檢查一次，直到這次過境結束（`LINKSIM["next"]` 的 `pass_end`，換算成真實時間），再多等 5 秒：
     - root-agent 在運行，而且 `spire-agent healthcheck -socketPath /opt/spire/sockets/workload_api.sock` 成功：記為「已同步」。
     - root-server 上的 `x509svid_expires_at` 變晚了，或序號變了：記為「已換發」，並記下新的到期時間。
   - 過境還剩 ≥ 6 秒，而且第一次重啟 6 秒後仍未同步（例如低仰角時 15% 遺失造成失敗），就再重啟一次。**每次過境最多 2 次。**
   - 結果寫進 `LINKSIM["kick"]`，欄位包括：`at`、`reason`、`tries`、`synced`、`renewed`、`expires_at`、`message`，並記一筆事件：
     - 成功：「過境開始：重啟 root-agent 立即同步 → 已同步／已換發，憑證到期 hh:mm（模擬 hh:mm）」。
     - 失敗：level 為 `error`，訊息寫「本次過境 root-agent 未完成同步（嘗試 N 次）」。
   - `/api/state` 的 `linksim` 加上 `kick`。
2. 觸發時機（只在下列情況，而且鏈路模擬的模式是 `orbit`、沒有手動切斷）：
   - `linksim_tick()`（第 846 行）的 `changed and visible`，也就是「進入地面站可見範圍」那一刻。觸發要在第 900 行記完事件之後、鎖外面進行。
   - 使用者按「恢復星地鏈路」（`forced_cut` 由 True 變 False），而且這時可見。
   - 模式由 `off` 切到 `orbit`，而且這時可見。
   - 儀表板啟動時已經在過境中。
3. **不觸發**的情況：
   - `LINK_SIM=off` 或模式 `off`。
   - `test_running()`（第 414 行）回報 test-revocation.py 正在執行。
   - `RECOVER["running"]`，也就是自動 recover-leader 正在執行。
   - 距上一次觸發不到 30 秒（真實時間）。
4. 和現有的自動恢復（第 329–383 行）的關係：
   - kick 完成而且 root-agent 健康後，若 2.1-5 的 `leader_problem()` 仍回報「留在舊的網路空間」，才呼叫 `recover_leader("過境中 root-agent 已恢復")`。
   - `root_agent_wait()` 的「restarting 時不能 recover」維持。
5. 網頁（`index-smt.html`）：
   - 在鏈路說明那一行顯示最近一次 kick 的結果與時間，例如「上次過境：已換發（14:05），憑證到期 15:41」。
   - 失敗時用警告色。
   - 版面不要另外改動（`發現問題.md` 第 58 項：使用者要求維持介面）。

### 2.3 satctl 的提示文字要用實際的指令名稱
`satctl.py` 第 208 行的 `recover with: satctl recover-leader` 是寫死的。用 `satctl_30` 執行時，照提示打會操作到原速那份。

改法：
- 包裝腳本（`sat-revocation/scripts/satctl`、`satctl_30`）設定 `SATCTL_NAME=<自己的名稱>`。
- `satctl.py` 的提示用 `os.environ.get("SATCTL_NAME", "satctl")`。
- 直接執行 `python3 satctl.py` 時，提示寫 `NESTED_DIR=<資料夾> python3 satctl.py recover-leader`。

### 2.4 測試
1. `test-revocation.py` 的 T11 要配合新結構：
   - root-agent 自己重啟並重新認證後，**不需要 `recover-leader` Leader 就應該恢復**。nestedA-server、smt-manager 的 `StartedAt` 不變，7×7 互驗恢復，撤銷樹保留。
   - 新增一項檢查 `T11 Leader recovers without recover-leader`。
   - 原本的 `satctl recover-leader` 檢查保留：它仍要以結束碼 0 完成。
2. 新增 `sat-revocation/cmd/netns-holder` 的最小測試：送 `SIGTERM` 後 1 秒內結束，結束碼 0。
3. `go test ./...` 全部通過。

### 2.5 文件
- `sat-revocation/功能與使用說明.md`：
  - §1 架構圖與元件表加上 `leader-net`（Leader 衛星網路空間的擁有者）。
  - §2.11「Leader 停擺與恢復」改寫：root-agent 重啟不再影響 nestedA-server、smt-manager；儀表板在每次過境開始時重啟 root-agent 讓它立即同步。
  - §8 刪掉「`recover-leader` 要人執行……nestedA-server、smt-manager 不會」那一條，改成新的限制：儀表板沒開時，不會有過境開始時的重啟。
- `sat-revocation/scripts/README.md`：`recover-leader` 與 Leader 停擺的段落同步更新。
- `docker-compose.yaml` 的註解（第 55、62–66、84 行）同步更新。

---

## 3. 驗收條件

在 VM 上由使用者同步後執行，用 `clean-env.sh` 加 `set-env.sh x30` 重新部署。從 Windows 透過 SSH 轉發開頁面，**不要在 VM 裡的瀏覽器開**。

1. **結構**：
   - `docker inspect -f '{{.HostConfig.NetworkMode}}'` 在 root-agent、nestedA-server、smt-manager 三個容器上都是 `container:<leader-net 的 id>`。
   - 手動 `docker restart <root-agent>` 之後，`satctl_30 status` 不顯示 `LEADER DOWN`（等 healthcheck 通過後），nestedA-server、smt-manager 的 `StartedAt` 不變，7×7 互驗全部接受。
2. **主要目標：連續 4 小時不停擺**（x30）。
   - 條件：儀表板開著、依軌道模擬、網頁關著，連續運作 4 小時（真實時間）。
   - root-agent 的 Agent-SVID **從未過期**：每 10 分鐘記錄 root-server 上的 `x509svid_expires_at - now`，一直大於 0。
   - 到期時間至少往後延 2 次，也就是確實換發過。
   - root-agent 沒有因為錯誤而結束：只看 log 的 `Agent crashed`，不看 `RestartCount`，因為 kick 本身會增加 RestartCount。
   - 每次過境的 kick 結果（事件紀錄或 `linksim.kick`）：**「已同步」的比例 ≥ 90%**。進入換發期之後的過境，至少一次「已換發」。
   - nestedA-server 的中介 CA 也有換新：比對前後的 `spire-server localauthority x509 show` 或 `bundle show`。
   - **如果中介 CA 沒有換成功**，在回報中寫出時間線，不要另外修。nestedA-server 的上游請求也有自己的重試時機，屬於另一個問題。
   - 成員全程沒有 `NO LEADER CONTACT`，7×7 互驗一直接受。
3. **原速**：`set-env.sh real` 部署後，root-agent 每次過境都會被重啟一次，不會造成成員 fail-closed，也不會產生錯誤事件。
4. **不觸發的情況**：
   - `LINK_SIM=off` 啟動的儀表板，跑 `test-revocation.py` 時沒有任何 kick 事件，結果 33/33（含新增的 T11 項目）。
   - 手動切斷期間進入可見範圍，不會 kick；按「恢復」時才 kick。
5. **satctl 提示**：`satctl_30 status` 在 Leader 停擺時，提示寫 `satctl_30 recover-leader`。
6. **兩份儀表板相同**：`cmp nested-spire/dashboard/app-smt.py nested-spire_30x/dashboard/app-smt.py` 沒有差異。

## 4. 不在範圍內
- 延長 x30 過境的真實時間（例如每次過境至少開 2–3 分鐘），或改變 x30 的憑證效期：這些會改變「單純 1/30 縮放」的實驗設計，屬於 `專題方向差異（待人決定）.md` 第 38 項，不要做。
- 修改 SPIRE 本身的重試／退避參數（SPIRE 沒有提供設定），或改用其他 SPIRE 版本。
- 儀表板沒開時的過境同步：鏈路模擬本來就只在儀表板開著時存在。
- satnode、smt-manager、`vcer` 的程式。
- nestedA-server 中介 CA 的換發時機（見 3-2 最後一點）。
