#!/usr/bin/env bash
# 取得 mTLS 量測所需之客戶端憑證與信任包。
#
# 不經由工作負載 Pod：SPIRE 官方映像檔為精簡版，容器內無 shell、無 cat、無 mkdir，
# 既無法建立 -write 所需的目錄，也無法把檔案讀出來。
# 改以 SPIRE Server 的 x509 mint 直接簽發一張測試用 X509-SVID。
# 該憑證由同一個 CA 簽發，對 mTLS 效能量測而言與工作負載自行取得者等價。
source "$(dirname "$0")/env.sh"
SVR="kubectl -n $SPIRE_NS exec $SERVER_POD -- $SERVER_BIN"
mkdir -p "$CERT_DIR"

echo ">> 以 SPIRE Server 簽發測試憑證：$WL_SPIFFE_ID"
OUT=$($SVR x509 mint -spiffeID "$WL_SPIFFE_ID" -ttl 1h 2>&1)
if ! printf '%s' "$OUT" | grep -q "BEGIN CERTIFICATE"; then
  echo "   （-ttl 不被接受，改用伺服器預設值重試）"
  OUT=$($SVR x509 mint -spiffeID "$WL_SPIFFE_ID" 2>&1)
fi
printf '%s' "$OUT" | grep -q "BEGIN CERTIFICATE" || { echo "簽發失敗："; printf '%s\n' "$OUT" | head -5; exit 1; }

printf '%s' "$OUT" | python3 -c '
import sys, re
t = sys.stdin.read(); d = sys.argv[1]
certs = re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", t, re.S)
keys  = re.findall(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", t, re.S)
if not certs or not keys:
    sys.exit("無法自輸出解析出憑證或私鑰")
open(d + "/svid.0.pem", "w").write(certs[0] + "\n")
open(d + "/svid.0.key", "w").write(keys[0] + "\n")
print("   憑證與私鑰已寫入")
' "$CERT_DIR" || exit 1

echo ">> 取出信任包"
$SVR bundle show -format pem > "$CERT_DIR/bundle.0.pem" || exit 1
chmod 600 "$CERT_DIR/svid.0.key"

echo ">> 驗證"
for f in svid.0.pem bundle.0.pem; do
  openssl x509 -in "$CERT_DIR/$f" -noout -subject >/dev/null 2>&1 \
    && echo "   [OK] $f" || { echo "   [壞] $f 不是有效憑證"; exit 1; }
done
openssl pkey -in "$CERT_DIR/svid.0.key" -noout 2>/dev/null \
  && echo "   [OK] svid.0.key" || { echo "   [壞] svid.0.key 不是有效私鑰"; exit 1; }

echo ">> 憑證效期與身分"
openssl x509 -in "$CERT_DIR/svid.0.pem" -noout -dates -ext subjectAltName | sed 's/^/     /'
echo ">> 完成：$CERT_DIR"
