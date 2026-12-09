#!/usr/bin/env bash
# 實驗二：mTLS 安全通訊之效能損耗（對應計畫目標 3 / 報告 4.3）
#
# 三組量測：
#  (1) new-conn：每次都新建連線 → 得到「握手成本」= time_appconnect - time_connect
#  (2) keepalive：單一連線連發 K 次請求 → 得到「連線重用後的每請求額外負擔」
#  (3) 序列吞吐量：固定請求數的總時間 → 得到「吞吐量下降百分比」
# 對照組為同一服務的明文 HTTP 埠。
# 前置：mtls-demo 需已部署；其 manifest（manifests/mtls-demo.yaml）目前不在 repo 中，需另行取得。
#
# 用法：./02_mtls_overhead.sh [新連線次數=50] [keepalive每輪請求數=20]
source "$(dirname "$0")/env.sh"
N=${1:-50}; K=${2:-20}
OUT="$RESULTS/02_mtls_overhead.csv"
CA="$CERT_DIR/bundle.0.pem"; CRT="$CERT_DIR/svid.0.pem"; KEY="$CERT_DIR/svid.0.key"

for f in "$CA" "$CRT" "$KEY"; do
  [ -f "$f" ] || { echo "缺少 $f。先執行 scripts/fetch_certs.sh 取出 SVID。"; exit 1; }
done

MT=(--cacert "$CA" --cert "$CRT" --key "$KEY")

# 前置檢查：兩個端點都必須正常回應，否則量到的是失敗而非效能。
echo ">> 前置檢查"
PC=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$PLAIN_URL" 2>/dev/null)
MC=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${MT[@]}" "$MTLS_URL" 2>/dev/null)
echo "   明文 $PLAIN_URL → HTTP $PC"
echo "   mTLS $MTLS_URL → HTTP $MC"
if [ "$PC" != "200" ] || [ "$MC" != "200" ]; then
  echo "!! 端點未正常回應，已中止。常見原因："
  echo "   - mtls-demo 尚未部署或未 Running（manifests/mtls-demo.yaml 目前不在 repo 中，需另行取得）"
  echo "   - nginx 的伺服器憑證已過期（TTL 設太短時會發生，還原 TTL 後需重啟該 Pod）"
  echo "   - 客戶端憑證無效（先執行 ./scripts/fetch_certs.sh）"
  curl -v --max-time 10 "${MT[@]}" "$MTLS_URL" 2>&1 | grep -Ei "error|alert|expired|verify" | head -5
  exit 1
fi
W='%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total}\n'
echo "mode,iter,time_connect,time_appconnect,time_starttransfer,time_total" > "$OUT"

echo ">> (1) 新連線 x$N"
for i in $(seq 1 "$N"); do
  r=$(curl -s -o /dev/null -w "$W" "${MT[@]}" "$MTLS_URL")  ; echo "mtls_newconn,$i,$r"  >> "$OUT"
  r=$(curl -s -o /dev/null -w "$W" "$PLAIN_URL")            ; echo "plain_newconn,$i,$r" >> "$OUT"
  printf "\r   %d/%d" "$i" "$N"
done; echo

echo ">> (2) keep-alive：單連線 $K 請求 x10 輪"
URLS_M=$(for _ in $(seq 1 $K); do printf -- '-o /dev/null %s ' "$MTLS_URL"; done)
URLS_P=$(for _ in $(seq 1 $K); do printf -- '-o /dev/null %s ' "$PLAIN_URL"; done)
for i in $(seq 1 10); do
  t0=$(now_ms); curl -s "${MT[@]}" $URLS_M ; t1=$(now_ms)
  echo "mtls_keepalive,$i,0,0,0,$(python3 -c "print(($t1-$t0)/1000/$K)")" >> "$OUT"
  t0=$(now_ms); curl -s $URLS_P ; t1=$(now_ms)
  echo "plain_keepalive,$i,0,0,0,$(python3 -c "print(($t1-$t0)/1000/$K)")" >> "$OUT"
done

echo ">> (3) 序列吞吐量：各 200 請求"
t0=$(now_ms); for _ in $(seq 1 200); do curl -s -o /dev/null "${MT[@]}" "$MTLS_URL"; done; t1=$(now_ms)
echo "mtls_throughput,1,0,0,0,$(python3 -c "print(($t1-$t0)/1000)")" >> "$OUT"
t0=$(now_ms); for _ in $(seq 1 200); do curl -s -o /dev/null "$PLAIN_URL"; done; t1=$(now_ms)
echo "plain_throughput,1,0,0,0,$(python3 -c "print(($t1-$t0)/1000)")" >> "$OUT"

echo ">> 完成：$OUT"
