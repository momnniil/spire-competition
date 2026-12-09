#!/usr/bin/env bash
# 實驗前的環境自我檢查。先跑這支，全部 OK 再往下。
source "$(dirname "$0")/env.sh"

ok(){ echo "  [OK]   $*"; }
ng(){ echo "  [缺]   $*"; FAIL=1; }

echo "== 1. 工具 =="
for c in kubectl python3 curl; do command -v $c >/dev/null && ok "$c" || ng "$c 未安裝"; done
command -v bc >/dev/null && ok "bc" || echo "  [可略] bc 未安裝（分析改用 python3）"

echo "== 2. SPIRE 控制面 =="
kubectl -n "$SPIRE_NS" get pod "$SERVER_POD" >/dev/null 2>&1 && ok "$SERVER_POD 存在" || ng "找不到 $SERVER_POD（改 env.sh 的 SERVER_POD）"
kubectl -n "$SPIRE_NS" get ds "$AGENT_DS" >/dev/null 2>&1 && ok "DaemonSet $AGENT_DS" || ng "找不到 agent DaemonSet"
kubectl -n "$SPIRE_NS" get cm "$SERVER_CM" >/dev/null 2>&1 && ok "ConfigMap $SERVER_CM" || ng "找不到 server ConfigMap"

echo "== 3. server.conf 的 TTL 參數名稱（版本差異）=="
CONF=$(kubectl -n "$SPIRE_NS" get cm "$SERVER_CM" -o jsonpath='{.data.server\.conf}' 2>/dev/null)
if [ -z "$CONF" ]; then ng "ConfigMap 內沒有 server.conf 這個 key，請 kubectl -n $SPIRE_NS get cm $SERVER_CM -o yaml 看實際 key"
else
  echo "$CONF" | grep -q "default_x509_svid_ttl" && ok "使用 default_x509_svid_ttl（SPIRE >= 1.5）"
  echo "$CONF" | grep -q "default_svid_ttl"      && ok "使用 default_svid_ttl（舊版）"
  echo "$CONF" | grep -qE "default_(x509_)?svid_ttl" || echo "  [注意] 目前沒寫 TTL（吃預設 1h），03 腳本會自動幫你加上去"
  echo "$CONF" | grep -E "ca_ttl|log_level" | sed 's/^/         /'
fi

echo "== 4. 工作負載 =="
P=$(wl_pod); [ -n "$P" ] && ok "workload pod = $P" || ng "用 label $WL_LABEL 找不到 pod（改 env.sh 的 WL_LABEL）"
if [ -n "$P" ]; then
  kubectl -n "$WL_NS" exec "$P" -- "$AGENT_BIN" api fetch x509 -socketPath "$WL_SOCK" >/dev/null 2>&1 \
    && ok "可經 Workload API 取得 SVID" || ng "在 pod 內 fetch x509 失敗（確認 AGENT_BIN / WL_SOCK）"
fi

echo "== 5. 資源量測來源（03 腳本需要其中一種）=="
if kubectl top pod -n "$SPIRE_NS" >/dev/null 2>&1; then ok "metrics-server 可用（kubectl top）"
else
  echo "  [缺] kubectl top 不可用 → 執行：minikube addons enable metrics-server"
  minikube ssh -- docker stats --no-stream --format '{{.Name}}' >/dev/null 2>&1 \
    && echo "  [替代] minikube ssh + docker stats 可用，03 腳本會自動改用它" \
    || echo "  [缺] docker stats 也不可用"
fi

echo "== 6. 註冊條目 =="
kubectl -n "$SPIRE_NS" exec "$SERVER_POD" -- "$SERVER_BIN" entry show 2>/dev/null | grep -cE "^Entry ID" \
  | xargs -I{} echo "  目前條目數：{}"

echo
[ -n "$FAIL" ] && echo ">> 有項目未通過，先修正再繼續。" || echo ">> 檢查通過，可以開始跑 01。"
