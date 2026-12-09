#!/usr/bin/env bash
# 共用設定檔：所有腳本都會 source 這支。先依你的環境改這裡。

# --- SPIRE 控制面 ---
SPIRE_NS="${SPIRE_NS:-spire}"
SERVER_POD="${SERVER_POD:-spire-server-0}"
SERVER_STS="${SERVER_STS:-spire-server}"
SERVER_CM="${SERVER_CM:-spire-server}"          # 放 server.conf 的 ConfigMap 名稱
SERVER_BIN="${SERVER_BIN:-/opt/spire/bin/spire-server}"
AGENT_DS="${AGENT_DS:-spire-agent}"

# --- 工作負載 ---
WL_NS="${WL_NS:-default}"
WL_LABEL="${WL_LABEL:-app=client}"              # 用來找 client pod 的 label
WL_DEPLOY="${WL_DEPLOY:-client}"
AGENT_BIN="${AGENT_BIN:-/opt/spire/bin/spire-agent}"
WL_SOCK="${WL_SOCK:-/run/spire/sockets/agent.sock}"
TRUST_DOMAIN="${TRUST_DOMAIN:-example.org}"
WL_SPIFFE_ID="${WL_SPIFFE_ID:-spiffe://example.org/ns/default/sa/default}"

# --- mTLS 量測用端點（02_mtls_overhead.sh）---
# 若用 manifests/mtls-demo.yaml，預設 NodePort 30443 / 30080
MTLS_URL="${MTLS_URL:-https://$(minikube ip 2>/dev/null || echo 127.0.0.1):30443/}"
PLAIN_URL="${PLAIN_URL:-http://$(minikube ip 2>/dev/null || echo 127.0.0.1):30080/}"
CERT_DIR="${CERT_DIR:-$HOME/spire-certs}"       # 放 svid.0.pem / svid.0.key / bundle.0.pem

# --- 輸出 ---
RESULTS="${RESULTS:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/results}"
mkdir -p "$RESULTS"

wl_pod() { kubectl -n "$WL_NS" get pod -l "$WL_LABEL" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }

# 毫秒時間戳：優先用 bash 5 內建的 EPOCHREALTIME（無子行程，誤差最小），
# 其次 GNU date %3N，最後才退回 python3（macOS 上唯一可行，但每次多約 25ms 啟動成本）。
if [ -n "${EPOCHREALTIME:-}" ]; then
  now_ms() { local e="${EPOCHREALTIME/,/.}"; echo $(( ${e/./} / 1000 )); }
elif date +%3N >/dev/null 2>&1 && [ "$(date +%3N)" != "3N" ]; then
  now_ms() { date +%s%3N; }
else
  now_ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
fi
