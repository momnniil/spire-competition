#!/usr/bin/env bash
# 實驗一：SVID 核發延遲（對應計畫目標 2「動態身分自動引導」/ 報告 4.3）
#
# A 部分：Workload API 取得 SVID 的延遲（穩態）
#   主要數據 fetch_reported_ms：spire-agent api fetch 自己印出的
#     "Received N svid after X"，在 Pod 內量測，不含 kubectl exec 開銷。
#   舊的量法（kubectl exec fetch 總時間 減 kubectl exec 空轉基準）兩欄仍保留，
#   但 exec 開銷約 100 ms、Workload API 只有幾 ms，相減後只剩雜訊
#   （實測 -2、5、1 ms，標準差大於平均值），不可當作核發延遲。
# B 部分：冷啟動引導延遲（Secret Zero 的核心證據）
#   刪除 Pod → 量 Pod Running 時間、以及首次成功取得 SVID 的時間。
#
# 用法：./01_issue_latency.sh [A重複次數=30] [B重複次數=5]
source "$(dirname "$0")/env.sh"
NA=${1:-30}; NB=${2:-5}
OUT_A="$RESULTS/01a_fetch_latency.csv"
OUT_B="$RESULTS/01b_bootstrap_latency.csv"

echo "iter,exec_baseline_ms,fetch_total_ms,fetch_reported_ms" > "$OUT_A"

# "Received 1 svid after 3.456789ms" -> 3.457（也處理 µs、s 單位；抓不到則 NA）
reported_ms(){
  python3 -c '
import re, sys
m = re.search(r"Received \d+ svid after ([0-9.]+)(ns|µs|us|ms|s)\b", sys.stdin.read())
f = {"ns": 1e-6, "µs": 1e-3, "us": 1e-3, "ms": 1, "s": 1000}
print("%.3f" % (float(m.group(1)) * f[m.group(2)]) if m else "NA")'
}
P=$(wl_pod); [ -z "$P" ] && { echo "找不到 workload pod"; exit 1; }

# 基準指令自動偵測：SPIRE 官方映像檔可能是精簡版，未必有 true 或 /bin/sh。
# 挑一個在 pod 內確實可執行、且幾乎不做事的指令，用來扣除 kubectl exec 的固定開銷。
BASE_CMD=""
for c in "true" "/bin/sh -c :" "$AGENT_BIN --version"; do
  if kubectl -n "$WL_NS" exec "$P" -- $c >/dev/null 2>&1; then BASE_CMD="$c"; break; fi
done
if [ -z "$BASE_CMD" ]; then
  echo "!! 找不到可用的基準指令，將以 0 記錄基準；報告中請改述為「含 kubectl exec 開銷之端到端延遲」"
else
  echo ">> 基準指令：kubectl exec ... -- $BASE_CMD"
fi

echo ">> A. Workload API 取得延遲，pod=$P，$NA 次"
for i in $(seq 1 "$NA"); do
  if [ -n "$BASE_CMD" ]; then
    t0=$(now_ms); kubectl -n "$WL_NS" exec "$P" -- $BASE_CMD >/dev/null 2>&1; t1=$(now_ms)
  else t0=0; t1=0; fi
  t2=$(now_ms); FOUT=$(kubectl -n "$WL_NS" exec "$P" -- "$AGENT_BIN" api fetch x509 -socketPath "$WL_SOCK" 2>&1); t3=$(now_ms)
  echo "$i,$((t1-t0)),$((t3-t2)),$(reported_ms <<< "$FOUT")" >> "$OUT_A"
  printf "\r   %d/%d" "$i" "$NA"
done; echo

echo "iter,pod_running_ms,first_svid_ms" > "$OUT_B"
echo ">> B. 冷啟動引導延遲，$NB 次（每次會砍掉 workload pod）"
for i in $(seq 1 "$NB"); do
  OLD=$(wl_pod)
  kubectl -n "$WL_NS" delete pod "$OLD" --wait=false >/dev/null 2>&1
  t0=$(now_ms); RUN=""; SVID=""
  while :; do
    NP=$(wl_pod)
    if [ -n "$NP" ] && [ "$NP" != "$OLD" ]; then
      PH=$(kubectl -n "$WL_NS" get pod "$NP" -o jsonpath='{.status.phase}' 2>/dev/null)
      if [ "$PH" = "Running" ]; then
        [ -z "$RUN" ] && RUN=$(( $(now_ms) - t0 ))
        if kubectl -n "$WL_NS" exec "$NP" -- "$AGENT_BIN" api fetch x509 -socketPath "$WL_SOCK" >/dev/null 2>&1; then
          SVID=$(( $(now_ms) - t0 )); break
        fi
      fi
    fi
    [ $(( $(now_ms) - t0 )) -gt 180000 ] && { echo " 逾時"; break; }
  done
  echo "$i,${RUN:-NA},${SVID:-NA}" >> "$OUT_B"
  echo "   第 $i 次：Running ${RUN}ms，取得 SVID ${SVID}ms"
  sleep 5
done
echo ">> 完成：$OUT_A / $OUT_B"
