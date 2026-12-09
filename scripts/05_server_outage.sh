#!/usr/bin/env bash
# 實驗五：控制面中斷下的信任鏈降級行為（對應報告 5.2 限制(三)、5.3 未來工作(二)，
#         同時作為研究計畫「間歇連線環境」的前導觀察）
#
# 作法：關閉 SPIRE Server → 持續探測工作負載能否 (a) 取得/更新 SVID (b) 維持 mTLS 連線
#       → 觀察在 TTL 到期前後的行為差異 → 恢復 Server，量測收斂時間。
# 建議先把 TTL 設短（例如 ./03_rotation_load.sh 2m 60 30），整個實驗約 8 分鐘可完成。
#
# 欄位說明：
#   svid_fetch_ok    工作負載此刻能否從 Workload API 取得 SVID（反映 SPIRE 狀態）
#   mtls_ok          用 fetch_certs.sh 事先存下的「固定」測試憑證連 mtls-demo 是否成功。
#                    它反映的是該檔案的憑證是否仍有效、mtls-demo 是否還信任它，
#                    不是 SPIRE 此刻的狀態，報告中不可當作「工作負載 mTLS 是否中斷」。
#   fixed_cert_valid 該固定憑證此刻是否還沒過期（openssl -checkend 0），用來解讀 mtls_ok
# 前置：mtls-demo 需已部署；其 manifest（manifests/mtls-demo.yaml）目前不在 repo 中，
#       需另行取得。
#
# 用法：./05_server_outage.sh [中斷秒數=300]
source "$(dirname "$0")/env.sh"
DOWN=${1:-300}
OUT="$RESULTS/05_outage.csv"
echo "t_s,phase,server_up,svid_fetch_ok,mtls_ok,fixed_cert_valid" > "$OUT"
P=$(wl_pod)
CA="$CERT_DIR/bundle.0.pem"; CRT="$CERT_DIR/svid.0.pem"; KEY="$CERT_DIR/svid.0.key"

probe(){
  local t=$1 phase=$2 up=$3 f=0 m=0 v=0
  kubectl -n "$WL_NS" exec "$P" -- "$AGENT_BIN" api fetch x509 -socketPath "$WL_SOCK" >/dev/null 2>&1 && f=1
  [ -f "$CRT" ] && curl -s -o /dev/null --max-time 5 --cacert "$CA" --cert "$CRT" --key "$KEY" "$MTLS_URL" && m=1
  [ -f "$CRT" ] && openssl x509 -in "$CRT" -noout -checkend 0 >/dev/null 2>&1 && v=1
  echo "$t,$phase,$up,$f,$m,$v" >> "$OUT"
  echo "   t=${t}s $phase server=$up svid=$f mtls(固定測試憑證)=$m 固定憑證未過期=$v"
}

START=$(date +%s)
echo ">> 基線 30s"
for _ in 1 2 3; do probe $(( $(date +%s)-START )) baseline 1; sleep 10; done

echo ">> 關閉 SPIRE Server（$DOWN 秒）"
kubectl -n "$SPIRE_NS" scale sts "$SERVER_STS" --replicas=0 >/dev/null
T0=$(date +%s)
while [ $(( $(date +%s)-T0 )) -lt "$DOWN" ]; do probe $(( $(date +%s)-START )) outage 0; sleep 20; done

echo ">> 恢復 SPIRE Server，量測收斂"
kubectl -n "$SPIRE_NS" scale sts "$SERVER_STS" --replicas=1 >/dev/null
T1=$(date +%s)
while :; do
  probe $(( $(date +%s)-START )) recovery 1
  LAST=$(tail -1 "$OUT" | cut -d, -f4)
  [ "$LAST" = "1" ] && { echo ">> 收斂時間：$(( $(date +%s)-T1 )) 秒"; break; }
  [ $(( $(date +%s)-T1 )) -gt 300 ] && { echo ">> 逾時未收斂"; break; }
  sleep 10
done
echo ">> 完成：$OUT"
