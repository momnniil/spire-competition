#!/usr/bin/env bash
# 實驗二之二：叢集內 Pod 對 Pod（東西向流量）之 mTLS 效能損耗
#
# 與 02 的差別：請求由叢集內的 curl-client Pod 發出，直接打到 mtls-demo 的 Service，
# 路徑為真實的東西向流量，而非自叢集外經 NodePort 進入。
# 計時由 curl 內部之 -w 取得，不含 kubectl exec 的開銷。
#
# 前置：kubectl apply -f manifests/curl-client.yaml（以及 manifests/mtls-demo.yaml）
#       注意：這兩個 manifest 目前不在 repo 中，需另行取得後放到 manifests/，
#       否則無法從 repo 重現本實驗。
# 用法：./02b_mtls_incluster.sh [新連線次數=50] [keepalive 每輪請求數=20]
source "$(dirname "$0")/env.sh"
N=${1:-50}; K=${2:-20}
OUT="$RESULTS/02b_mtls_incluster.csv"
SVC_HOST="${SVC_HOST:-mtls-demo}"          # 與 SVID 的 DNS 名稱一致，驗證才會通過
MT_URL="https://${SVC_HOST}:8443/"
PL_URL="http://${SVC_HOST}:8080/"
CERTS="--cacert /certs/bundle.0.pem --cert /certs/svid.0.pem --key /certs/svid.0.key"

POD=$(kubectl -n default get pod -l app=curl-client -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$POD" ]; then
  echo "找不到 curl-client Pod，請先 kubectl apply -f manifests/curl-client.yaml"
  [ -f "$(dirname "$0")/../manifests/curl-client.yaml" ] || echo "  （manifests/curl-client.yaml 不在 repo 中，需另行取得）"
  exit 1
fi
echo ">> 量測 Pod：$POD"

echo ">> 前置檢查"
PC=$(kubectl -n default exec "$POD" -- curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$PL_URL" 2>/dev/null)
MC=$(kubectl -n default exec "$POD" -- curl -s -o /dev/null -w '%{http_code}' --max-time 10 $CERTS "$MT_URL" 2>/dev/null)
echo "   明文 $PL_URL → HTTP $PC"
echo "   mTLS $MT_URL → HTTP $MC"
if [ "$PC" != "200" ] || [ "$MC" != "200" ]; then
  echo "!! 端點未正常回應，已中止。"
  kubectl -n default exec "$POD" -- curl -v --max-time 10 $CERTS "$MT_URL" 2>&1 | grep -Ei "error|alert|expired|verify|subject" | head -8
  exit 1
fi

echo "mode,iter,num_connects,time_connect,time_appconnect,time_starttransfer,time_total" > "$OUT"

# --- 新連線：交錯取樣，避免系統負載漂移偏向任何一組 ---
echo ">> (1) 新連線 x$N（叢集內）"
kubectl -n default exec "$POD" -- sh -c "
i=1
while [ \$i -le $N ]; do
  curl -s -o /dev/null -w 'mtls_newconn,\$i,%{num_connects},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total}\n' $CERTS '$MT_URL'
  curl -s -o /dev/null -w 'plain_newconn,\$i,%{num_connects},%{time_connect},0,%{time_starttransfer},%{time_total}\n' '$PL_URL'
  i=\$((i+1))
done" >> "$OUT"

# --- 連線重用：單一 curl 指令連發 K 次，-w 會逐次輸出；num_connects=0 即為重用 ---
echo ">> (2) 連線重用：單連線 $K 請求 x5 輪"
MURL=$(for _ in $(seq 1 "$K"); do printf -- "-o /dev/null '%s' " "$MT_URL"; done)
PURL=$(for _ in $(seq 1 "$K"); do printf -- "-o /dev/null '%s' " "$PL_URL"; done)
for r in $(seq 1 5); do
  kubectl -n default exec "$POD" -- sh -c \
    "curl -s -w 'mtls_keepalive,$r,%{num_connects},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total}\n' $CERTS $MURL" >> "$OUT"
  kubectl -n default exec "$POD" -- sh -c \
    "curl -s -w 'plain_keepalive,$r,%{num_connects},%{time_connect},0,%{time_starttransfer},%{time_total}\n' $PURL" >> "$OUT"
done

echo ">> 完成：$OUT"
python3 - "$OUT" <<'PY'
import csv,sys,statistics as st
rows=list(csv.DictReader(open(sys.argv[1])))
def sel(mode,reused=None):
    out=[]
    for r in rows:
        if r["mode"]!=mode: continue
        if reused is True  and r["num_connects"]!="0": continue
        if reused is False and r["num_connects"]=="0": continue
        try: out.append(float(r["time_total"])*1000)
        except: pass
    return out
def line(lbl,v):
    if not v: print(f"   {lbl}: 無資料"); return None
    m=st.mean(v); s=st.pstdev(v) if len(v)<2 else st.stdev(v)
    print(f"   {lbl}: {m:.3f} ms（標準差 {s:.3f}，n={len(v)}）"); return m
print("\n== 叢集內東西向流量 ==")
mn=line("mTLS 新連線      ", sel("mtls_newconn"))
pn=line("明文 新連線      ", sel("plain_newconn"))
mk=line("mTLS 連線重用    ", sel("mtls_keepalive",reused=True))
pk=line("明文 連線重用    ", sel("plain_keepalive",reused=True))
hs=[(float(r["time_appconnect"])-float(r["time_connect"]))*1000
    for r in rows if r["mode"]=="mtls_newconn" and float(r["time_appconnect"])>0]
line("mTLS 交握        ", hs)
if mn and pn: print(f"\n   新連線增幅：{(mn/pn-1)*100:.1f}%（絕對 +{mn-pn:.3f} ms）")
if mk and pk: print(f"   連線重用增幅：{(mk/pk-1)*100:.1f}%（絕對 +{mk-pk:.3f} ms）")
PY
