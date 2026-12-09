#!/usr/bin/env bash
# 實驗三：憑證輪替頻率對系統負荷的影響（計畫目標 2 的核心 / 報告 4.3、4.4「平衡點」）
#
# 作法：掃描 server.conf 的 default_x509_svid_ttl ∈ {60m,30m,10m,5m,2m}，
#       每個設定下觀察固定時間窗，記錄 spire-server / spire-agent 的 CPU、記憶體，
#       以及該時間窗內的簽發次數（SPIRE 於 TTL 的 50% 觸發輪替，
#       故理論簽發率 ≈ 2N/TTL 次/小時，N 為有效 SVID 數）。
#
# 用法：./03_rotation_load.sh 10m [觀察秒數=600] [暖機秒數=120]
#       ./03_rotation_load.sh restore      實驗結束後還原原本的 server ConfigMap
#       建議依序跑：60m 20m 10m 5m 2m，觀察窗一律 1200 秒。
#       注意：觀察窗必須涵蓋數次輪替（輪替間隔 = TTL/2），否則該組會數到 0 次。
#       60m 那組在 20 分鐘窗內幾乎不輪替，這是刻意保留的「閒置基線」。
source "$(dirname "$0")/env.sh"
SUM="$RESULTS/03_rotation_summary.csv"
# 備份只保留可重新套用的內容（去掉 resourceVersion、uid、managedFields 等），
# 否則還原時 kubectl apply 會因 resourceVersion 過期回 Conflict
BK="$RESULTS/_backup_server_cm.json"

restore(){
  [ -f "$BK" ] || { echo "沒有備份 $BK，無法還原"; exit 1; }
  kubectl -n "$SPIRE_NS" apply -f "$BK" && kubectl -n "$SPIRE_NS" delete pod "$SERVER_POD" \
    && kubectl -n "$SPIRE_NS" wait --for=condition=Ready pod/"$SERVER_POD" --timeout=180s \
    && echo ">> 已還原 $SERVER_CM 並重啟 $SERVER_POD（備份檔 $BK 保留）"
}
if [ "${1:-}" = "restore" ]; then restore; exit $?; fi

TTL=${1:?請給 TTL，例如 10m（或 restore）}; WINDOW=${2:-1200}; WARM=${3:-120}
OUT="$RESULTS/03_rotation_ttl_${TTL}.csv"

if [ ! -f "$BK" ]; then
  kubectl -n "$SPIRE_NS" get cm "$SERVER_CM" -o json | python3 -c '
import json, sys
cm = json.load(sys.stdin)
md = cm["metadata"]
for k in ("resourceVersion", "uid", "creationTimestamp", "managedFields", "generation", "selfLink"):
    md.pop(k, None)
(md.get("annotations") or {}).pop("kubectl.kubernetes.io/last-applied-configuration", None)
json.dump(cm, sys.stdout, indent=2)' > "$BK" || { rm -f "$BK"; echo "備份 ConfigMap 失敗，中止"; exit 1; }
  echo ">> 已備份原 ConfigMap 至 $BK"
fi
echo ">> 還原指令（實驗結束後執行）：$0 restore"

# --- 1. 改 TTL 並開 DEBUG log（簽發事件多半只在 DEBUG 等級出現）---
TMP=$(mktemp -d)
kubectl -n "$SPIRE_NS" get cm "$SERVER_CM" -o jsonpath='{.data.server\.conf}' > "$TMP/server.conf"
if grep -q "default_x509_svid_ttl" "$TMP/server.conf"; then
  sed -i.bak -E "s/default_x509_svid_ttl[[:space:]]*=.*/default_x509_svid_ttl = \"$TTL\"/" "$TMP/server.conf"
elif grep -q "default_svid_ttl" "$TMP/server.conf"; then
  sed -i.bak -E "s/default_svid_ttl[[:space:]]*=.*/default_svid_ttl = \"$TTL\"/" "$TMP/server.conf"
else
  sed -i.bak -E "0,/trust_domain/s//default_x509_svid_ttl = \"$TTL\"\n        trust_domain/" "$TMP/server.conf"
fi
# 刻意不調高 log_level：DEBUG 本身會墊高 Server CPU，汙染本實驗的量測對象。
# 輪替事件改由 agent 端的 info 等級日誌統計，不需 DEBUG：首次簽發印 "Creating X509-SVID"，
# 之後的輪替（SPIRE 1.11）印 "Renewing X509-SVID"，兩者都要算。
echo ">> 套用後的關鍵設定："; grep -E "ttl|log_level" "$TMP/server.conf" | sed 's/^/     /'

kubectl -n "$SPIRE_NS" create cm "$SERVER_CM" --from-file=server.conf="$TMP/server.conf" \
  --dry-run=client -o yaml | kubectl -n "$SPIRE_NS" apply -f - >/dev/null
kubectl -n "$SPIRE_NS" delete pod "$SERVER_POD" >/dev/null
kubectl -n "$SPIRE_NS" wait --for=condition=Ready pod/"$SERVER_POD" --timeout=180s
# 讓 agent 重新建立串流、既有 SVID 依新 TTL 重新簽發
kubectl -n "$SPIRE_NS" delete pod -l app=spire-agent >/dev/null 2>&1 || kubectl -n "$SPIRE_NS" rollout restart ds "$AGENT_DS" >/dev/null
sleep 20

echo ">> 暖機 ${WARM}s ..."; sleep "$WARM"

# --- 2. 取樣 ---
USE_TOP=1; kubectl top pod -n "$SPIRE_NS" >/dev/null 2>&1 || USE_TOP=0
echo "t_s,server_cpu_m,server_mem_mi,agent_cpu_m,agent_mem_mi" > "$OUT"
START=$(date +%s); END=$((START+WINDOW))
echo ">> 觀察 ${WINDOW}s（每 10s 取樣）..."
while [ "$(date +%s)" -lt "$END" ]; do
  T=$(( $(date +%s) - START ))
  if [ "$USE_TOP" = 1 ]; then
    L=$(kubectl top pod -n "$SPIRE_NS" --no-headers 2>/dev/null)
    SC=$(echo "$L" | grep "$SERVER_POD" | awk '{gsub("m","",$2);print $2}')
    SM=$(echo "$L" | grep "$SERVER_POD" | awk '{gsub("Mi","",$3);print $3}')
    AC=$(echo "$L" | grep "$AGENT_DS"  | head -1 | awk '{gsub("m","",$2);print $2}')
    AM=$(echo "$L" | grep "$AGENT_DS"  | head -1 | awk '{gsub("Mi","",$3);print $3}')
  else
    D=$(minikube ssh -- docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}}' 2>/dev/null)
    SC=$(echo "$D" | grep spire-server | head -1 | cut -d, -f2 | tr -d '%' | awk '{print $1*10}')
    SM=$(echo "$D" | grep spire-server | head -1 | cut -d, -f3 | awk '{print $1}' | tr -d 'MiB')
    AC=$(echo "$D" | grep spire-agent  | head -1 | cut -d, -f2 | tr -d '%' | awk '{print $1*10}')
    AM=$(echo "$D" | grep spire-agent  | head -1 | cut -d, -f3 | awk '{print $1}' | tr -d 'MiB')
  fi
  echo "$T,${SC:-NA},${SM:-NA},${AC:-NA},${AM:-NA}" >> "$OUT"
  sleep 10
done

# --- 3. 統計簽發事件 ---
# Agent 端 info 等級即可統計：首次簽發 "Creating X509-SVID"、輪替 "Renewing X509-SVID"
APOD=$(kubectl -n "$SPIRE_NS" get pod -l app=spire-agent -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
ALOG=$(kubectl -n "$SPIRE_NS" logs "$APOD" --since="${WINDOW}s" 2>/dev/null)
C_AGENT=$(echo "$ALOG" | grep -cE "(Creating|Renewing) X509-SVID")
SLOG=$(kubectl -n "$SPIRE_NS" logs "$SERVER_POD" --since="${WINDOW}s" 2>/dev/null)
C_SRV=$(echo "$SLOG" | grep -cE "Signed X509[ -]SVID|BatchNewX509SVID")
NENTRY=$(kubectl -n "$SPIRE_NS" exec "$SERVER_POD" -- "$SERVER_BIN" entry show 2>/dev/null | grep -cE "^Entry ID")
[ -f "$SUM" ] || echo "ttl,window_s,n_entries,agent_creating_svid,server_signed,rate_per_hour" > "$SUM"
RATE=$(python3 -c "print(round(max($C_AGENT,$C_SRV)*3600/$WINDOW,1))")
echo "$TTL,$WINDOW,$NENTRY,$C_AGENT,$C_SRV,$RATE" >> "$SUM"

echo
echo ">> TTL=$TTL 完成"
echo "   取樣檔：$OUT"
echo "   輪替事件：agent 端=$C_AGENT  server 端=$C_SRV  → 推估 ${RATE} 次/小時（條目數 $NENTRY）"
[ "$C_AGENT" = "0" ] && echo "   !! agent 端為 0：觀察窗可能短於 TTL/2，請確認 WINDOW 至少涵蓋一次輪替"
echo "   彙總檔：$SUM"
