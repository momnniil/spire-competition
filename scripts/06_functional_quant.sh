#!/usr/bin/env bash
# 實驗六：失敗連線與細粒度授權之「量化」驗證
#         對應大專生計畫預期結果第 4 項。
#
# 判定原則：以「是否取得 HTTP 200」界定接受與拒絕，並另外記錄拒絕發生的層級，
#           因為不同的無效憑證會在不同階段被擋下：
#             curl 結束碼 58 → 客戶端自我拒絕（憑證格式損毀，未送出請求）
#             HTTP 400       → 伺服器於應用層拒絕（TLS 1.3 下客戶端憑證驗證失敗之典型表現）
#             其他非零結束碼 → TLS 交握階段失敗
#
# 結果（outcome 欄）：
#   pass         符合期望，且確實由伺服器端判定（或期望接受而取得 200）
#   client_only  curl 在本機就拒絕（結束碼 58），請求沒送到伺服器：
#                不能算伺服器「正確拒絕」，S3、S4 通常是這種
#   error        連不上目標（解析失敗 6、連線失敗 7、逾時 28）：跟憑證無關，不算拒絕
#   fail         不符期望
# 開始前會先確認目標可連線且合法憑證取得 200，否則中止
# （之前沒有部署 mtls-demo 時，S2–S5 會因為「連不上」被算成 100% 正確拒絕）。
#
# 情境：
#   S1 合法 SVID              → 期望接受（對照組，用以證明系統會放行）
#   S2 未提供憑證             → 期望拒絕
#   S3 憑證遭竄改             → 期望拒絕（預期由客戶端自我拒絕）
#   S4 私鑰不匹配             → 期望拒絕（預期由客戶端自我拒絕）
#   S5 格式正確但非信任 CA 簽發 → 期望拒絕（此組才真正驗證伺服器端之憑證鏈檢查）
#   S6 合法身分但未授權       → 期望 403，需另備第二身分之憑證，否則略過
#
# 用法：./06_functional_quant.sh [每組次數=30]
source "$(dirname "$0")/env.sh"
N=${1:-30}
OUT="$RESULTS/06_functional_quant.csv"
CA="$CERT_DIR/bundle.0.pem"; CRT="$CERT_DIR/svid.0.pem"; KEY="$CERT_DIR/svid.0.key"
UNAUTH_CERT_DIR="${UNAUTH_CERT_DIR:-$HOME/spire-certs-unauth}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

for f in "$CA" "$CRT" "$KEY"; do
  [ -f "$f" ] || { echo "缺少 $f，請先執行 scripts/fetch_certs.sh"; exit 1; }
done

# 竄改憑證：破壞 base64 內容但保留 PEM 結構
awk 'NR==2{ $0=substr($0,1,10) "AAAABBBBCCCC" substr($0,23) } {print}' "$CRT" > "$TMP/tampered.pem"
# 不匹配的私鑰
openssl genrsa -out "$TMP/wrong.key" 2048 2>/dev/null
# 格式正確但由不受信任之 CA（自簽）簽發——用以驗證伺服器端的憑證鏈檢查
openssl req -x509 -newkey rsa:2048 -keyout "$TMP/self.key" -out "$TMP/self.pem" \
  -days 1 -nodes -subj "/C=US/O=Untrusted/CN=untrusted-client" >/dev/null 2>&1
[ -s "$TMP/self.pem" ] || { echo "無法產生自簽憑證，請確認 openssl 可用"; exit 1; }

# 前置檢查：目標必須存在、可連線，且合法 SVID 會被接受；否則拒絕情境的數字沒有意義
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert "$CA" --cert "$CRT" --key "$KEY" "$MTLS_URL" 2>/dev/null)
ec=$?
if [ "$ec" != 0 ] || [ "$code" != "200" ]; then
  echo "前置檢查失敗：以合法 SVID 連 $MTLS_URL 得到 curl 結束碼 $ec、HTTP ${code:-000}（期望 0 / 200）。"
  case "$ec" in
    6|7|28) echo "  連不上目標：mtls-demo 是否已部署並 Running？MTLS_URL 是否正確？" ;;
    *)      echo "  目標拒絕了合法憑證：先執行 scripts/fetch_certs.sh 更新憑證，或檢查 mtls-demo 的信任設定。" ;;
  esac
  echo "  中止：在目標不可用時，拒絕情境會被誤算成「正確拒絕」。"
  exit 1
fi
echo ">> 前置檢查通過：$MTLS_URL 以合法 SVID 回傳 200"

echo "scenario,iter,curl_exit,http_code,elapsed_ms,outcome,reject_layer" > "$OUT"

run(){   # $1=代號 $2=accept|reject $3...=curl 參數
  local sc="$1" expect="$2"; shift 2
  echo ">> $sc（期望：$expect）x$N"
  for i in $(seq 1 "$N"); do
    local t0 t1 code ec outcome layer
    t0=$(now_ms)
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" "$MTLS_URL" 2>/dev/null)
    ec=$?; t1=$(now_ms)
    if [ "$ec" = 0 ] && [ "$code" = "200" ]; then
      layer="accepted"
      [ "$expect" = "accept" ] && outcome=pass || outcome=fail
    else
      case "$ec" in
        0)  layer="http_${code}" ;;      # 連線成功但被應用層拒絕
        58) layer="client_refused" ;;    # curl 拒絕使用本地憑證，未送出請求
        6|7|28) layer="unreachable_${ec}" ;;  # 解析失敗／連線失敗／逾時：根本沒到 TLS
        *)  layer="tls_failed_${ec}" ;;  # TLS 交握階段失敗
      esac
      if [ "$expect" != "reject" ]; then outcome=fail
      elif [ "$ec" = 58 ]; then outcome=client_only
      elif [ "$ec" = 6 ] || [ "$ec" = 7 ] || [ "$ec" = 28 ]; then outcome=error
      else outcome=pass
      fi
    fi
    echo "$sc,$i,$ec,${code:-000},$((t1-t0)),$outcome,$layer" >> "$OUT"
    printf "\r   %d/%d" "$i" "$N"
  done; echo
}

run S1_valid            accept --cacert "$CA" --cert "$CRT" --key "$KEY"
run S2_no_cert          reject --cacert "$CA"
run S3_tampered_cert    reject --cacert "$CA" --cert "$TMP/tampered.pem" --key "$KEY"
run S4_wrong_key        reject --cacert "$CA" --cert "$CRT" --key "$TMP/wrong.key"
run S5_untrusted_ca     reject --cacert "$CA" --cert "$TMP/self.pem" --key "$TMP/self.key"

if [ -f "$UNAUTH_CERT_DIR/svid.0.pem" ]; then
  echo ">> S6_unauthorized（期望：403）x$N"
  for i in $(seq 1 "$N"); do
    t0=$(now_ms)
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert "$CA" \
           --cert "$UNAUTH_CERT_DIR/svid.0.pem" --key "$UNAUTH_CERT_DIR/svid.0.key" "$MTLS_URL" 2>/dev/null)
    ec=$?; t1=$(now_ms)
    [ "$ec" = 0 ] && [ "$code" = "403" ] && o=pass || o=fail
    echo "S6_unauthorized,$i,$ec,${code:-000},$((t1-t0)),$o,http_${code}" >> "$OUT"
    printf "\r   %d/%d" "$i" "$N"
  done; echo
else
  echo ">> 略過 S6：$UNAUTH_CERT_DIR 無憑證（細粒度授權需額外之策略執行點）。"
fi

echo
echo ">> 完成：$OUT"
awk -F, 'NR>1{t[$1]++; if($6=="pass") p[$1]++; if($6=="client_only") c[$1]++; if($6=="error") e[$1]++; L[$1","$7]++}
END{
  printf "\n   %-20s %6s %6s %8s %8s %6s   %s\n","情境","次數","符合","符合率","本機拒絕","錯誤","拒絕層級";
  for(s in t){
    lay="";
    for(k in L){split(k,a,","); if(a[1]==s) lay=lay sprintf("%s(%d) ",a[2],L[k])}
    printf "   %-20s %6d %6d %7.1f%% %8d %6d   %s\n", s, t[s], p[s]+0, (p[s]+0)*100/t[s], c[s]+0, e[s]+0, lay
  }}' "$OUT" | sort
echo
echo "   本機拒絕（client_only）：curl 在本機就拒絕，請求沒送到伺服器，不計入「符合」。"
echo "   錯誤（error）：連不上目標，與憑證無關。"
