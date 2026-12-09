#!/usr/bin/env bash
# 實驗四：以「同選擇器、多註冊條目」放大簽發負載
#
# 原理：SPIRE 中一個工作負載若同時符合多筆註冊條目，會一次取得多份 SVID，
#       每份都各自輪替。因此在只有一個 Pod 的環境下，仍可讓 SPIRE Server
#       承受相當於 N 個工作負載的簽發負載。
#       報告中須敘明此為「簽發負載之等效模擬」，非真實 N 個 Pod。
#
# 用法：./04_scale_entries.sh add 400     # 新增 400 筆
#       ./04_scale_entries.sh clean       # 清除本腳本建立的條目
#       ./04_scale_entries.sh count       # 只看目前條目數
source "$(dirname "$0")/env.sh"
ACTION=${1:?add | clean | count}; N=${2:-10}
SVR="kubectl -n $SPIRE_NS exec $SERVER_POD -- $SERVER_BIN"

# 注意：不能用 -F': *' 切，因為 spiffe:// 本身含冒號會被切碎。
# 改成移除「欄位名 + 第一個冒號 + 後續空白」，保留整段值。
strip(){ sed -E 's/^[^:]*:[[:space:]]*//'; }

count_entries(){ $SVR entry show 2>/dev/null | grep -cE "^Entry ID"; }

[ "$ACTION" = "count" ] && { echo "目前條目數：$(count_entries)"; exit 0; }

PARENT=$($SVR entry show -spiffeID "$WL_SPIFFE_ID" 2>/dev/null | grep '^Parent ID' | head -1 | strip | tr -d '\r')
SELS=$($SVR entry show -spiffeID "$WL_SPIFFE_ID" 2>/dev/null | grep '^Selector' | strip | tr -d '\r' \
       | while read -r s; do printf -- "-selector %s " "$s"; done)

[ -z "$PARENT" ] && { echo "抓不到既有條目的 Parent ID，請確認 WL_SPIFFE_ID=$WL_SPIFFE_ID 正確"; exit 1; }
[ -z "$SELS" ]   && { echo "抓不到選擇器，請確認 WL_SPIFFE_ID=$WL_SPIFFE_ID 正確"; exit 1; }
echo ">> Parent ID : $PARENT"
echo ">> Selectors : $SELS"
BEFORE=$(count_entries); echo ">> 目前條目數：$BEFORE"

case "$ACTION" in
  add)
    FAIL=0; ERR=""
    for i in $(seq 1 "$N"); do
      OUT=$($SVR entry create -parentID "$PARENT" \
              -spiffeID "${WL_SPIFFE_ID}/load-$i" $SELS 2>&1)
      if [ $? -ne 0 ]; then
        FAIL=$((FAIL+1)); [ -z "$ERR" ] && ERR="$OUT"
      fi
      printf "\r   建立 %d/%d（失敗 %d）" "$i" "$N" "$FAIL"
    done; echo
    [ -n "$ERR" ] && { echo "!! 首個錯誤訊息："; echo "$ERR" | head -5; }
    ;;
  clean)
    $SVR entry show 2>/dev/null | awk -v pat="${WL_SPIFFE_ID}/load-" '
      /^Entry ID/{id=$NF} /^SPIFFE ID/{ if (index($0,pat)) print id }' | while read -r id; do
      $SVR entry delete -entryID "$id" >/dev/null 2>&1
    done
    ;;
esac

AFTER=$(count_entries)
echo ">> 條目數：$BEFORE → $AFTER（變化 $((AFTER-BEFORE))）"
if [ "$ACTION" = "add" ] && [ "$((AFTER-BEFORE))" -lt "$N" ]; then
  echo "!! 實際新增少於預期，請把上面的錯誤訊息貼出來再繼續，不要直接跑掃描。"
fi
