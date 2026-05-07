#!/bin/bash
# Akash provider monitor — read-only watcher with rich event details
set -u

CFG=/opt/akash-monitor/config.env
STATE=/opt/akash-monitor/state.env
SEEN=/var/lib/akash-monitor/seen-leases.txt
LOG=/var/lib/akash-monitor/watch.log
mkdir -p "$(dirname "$LOG")"
touch "$SEEN"

source "$CFG"
[[ -f "$STATE" ]] && source "$STATE" || true
LAST_LOG_TS="${LAST_LOG_TS:-}"
LAST_BAL_CHECK="${LAST_BAL_CHECK:-0}"
LAST_LOW_BAL_ALERT="${LAST_LOW_BAL_ALERT:-0}"
LAST_SUMMARY_DAY="${LAST_SUMMARY_DAY:-}"
WIN_COUNT_24H="${WIN_COUNT_24H:-0}"
CLOSE_COUNT_24H="${CLOSE_COUNT_24H:-0}"
YESTERDAY_ACT="${YESTERDAY_ACT:-}"
YESTERDAY_AKT="${YESTERDAY_AKT:-}"

ts(){ date +%s; }
iso(){ date -u +%Y-%m-%dT%H:%M:%SZ; }
log_line(){ echo "$(iso) $*" >> "$LOG"; }

save_state(){
  cat > "$STATE" <<EOS
LAST_LOG_TS="$LAST_LOG_TS"
LAST_BAL_CHECK="$LAST_BAL_CHECK"
LAST_LOW_BAL_ALERT="$LAST_LOW_BAL_ALERT"
LAST_SUMMARY_DAY="$LAST_SUMMARY_DAY"
WIN_COUNT_24H="$WIN_COUNT_24H"
CLOSE_COUNT_24H="$CLOSE_COUNT_24H"
YESTERDAY_ACT="$YESTERDAY_ACT"
YESTERDAY_AKT="$YESTERDAY_AKT"
EOS
}

tg_send(){
  local text="$1"
  if [[ "${DRY_RUN:-true}" == "true" ]]; then
    log_line "DRY_RUN would send: ${text:0:200}"
    return 0
  fi
  local resp
  IFS=',' read -ra CHAT_LIST <<<"$TG_CHAT"
  for cid in "${CHAT_LIST[@]}"; do
    [[ -z "$cid" ]] && continue
    resp=$(curl -sS --max-time 15 --proxy "$TG_PROXY" \
      -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
      -d "chat_id=${cid}" \
      -d "parse_mode=Markdown" \
      -d "disable_web_page_preview=true" \
      --data-urlencode "text=${text}" 2>&1)
    if echo "$resp" | grep -q '"ok":true'; then
      log_line "TG sent ($cid): ${text:0:60}"
    else
      log_line "TG ERROR ($cid): $resp"
    fi
  done
}

fmt_bytes(){
  local b="${1:-0}"
  awk -v b="$b" 'BEGIN{
    if (b>=1073741824) {
      v=b/1073741824;
      if (v==int(v)) printf "%d GB", v;
      else printf "%.1f GB", v;
    } else if (b>=1048576) {
      v=b/1048576;
      if (v==int(v)) printf "%d MB", v;
      else printf "%.0f MB", v;
    } else printf "%d B", b;
  }'
}

fmt_cpu(){
  local m="${1:-0}"
  awk -v m="$m" 'BEGIN{
    v=m/1000;
    if (v == int(v)) printf "%d CPU", v;
    else printf "%.1f CPU", v;
  }'
}

fmt_duration(){
  local s="${1:-0}"
  if [[ $s -lt 60 ]]; then echo "${s}s"
  elif [[ $s -lt 3600 ]]; then echo "$((s/60))м"
  elif [[ $s -lt 86400 ]]; then echo "$((s/3600))ч $((s%3600/60))м"
  else echo "$((s/86400))д $((s%86400/3600))ч"; fi
}

short_addr(){
  local a="$1"
  echo "${a:0:11}...${a: -6}"
}

fetch_resources_summary(){
  local owner=$1 dseq=$2 gseq=$3
  local g
  g=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    provider-services query deployment group get \
      --owner "$owner" --dseq "$dseq" --gseq "$gseq" \
      --node "$NODE_RPC" -o json 2>/dev/null)
  if [[ -z "$g" ]] || ! echo "$g" | jq -e . >/dev/null 2>&1; then
    echo "(resources unavailable)|0|uact|"
    return
  fi
  local lines
  lines=$(echo "$g" | jq -r '.group_spec.resources[] |
    [(.count|tostring),
     (.resource.cpu.units.val),
     (.resource.memory.quantity.val),
     ((.resource.storage // []) | map(.quantity.val|tonumber) | add // 0 | tostring),
     (.resource.gpu.units.val),
     (.price.denom),
     (.price.amount)] | @tsv' 2>/dev/null)
  [[ -z "$lines" ]] && { echo "(resources unavailable)|0|uact|"; return; }
  local tot_cpu=0 tot_mem=0 tot_storage=0 tot_gpu=0 denom="" price_total=0
  while IFS=$'\t' read -r cnt cpu mem stor gpu d p; do
    tot_cpu=$(awk -v t="$tot_cpu" -v c="$cnt" -v cpu="$cpu" 'BEGIN{print t+c*cpu}')
    tot_mem=$(awk -v t="$tot_mem" -v c="$cnt" -v mem="$mem" 'BEGIN{print t+c*mem}')
    tot_storage=$(awk -v t="$tot_storage" -v c="$cnt" -v stor="$stor" 'BEGIN{print t+c*stor}')
    tot_gpu=$(awk -v t="$tot_gpu" -v c="$cnt" -v gpu="$gpu" 'BEGIN{print t+c*gpu}')
    denom="$d"
    price_total=$(awk -v t="$price_total" -v c="$cnt" -v p="$p" 'BEGIN{print t+c*p}')
  done <<<"$lines"
  local cpu_h=$(fmt_cpu "$tot_cpu")
  local mem_h=$(fmt_bytes "$tot_mem")
  local stor_h=$(fmt_bytes "$tot_storage")
  local gpu_seg=""
  [[ "$tot_gpu" != "0" ]] && gpu_seg=" · ${tot_gpu}× GPU"
  local per_day_usd=""
  if [[ "$denom" == "uact" ]]; then
    per_day_usd=$(awk -v p="$price_total" 'BEGIN{printf "~$%.2f/день", p*14400/1e6}')
  elif [[ "$denom" == "uakt" ]]; then
    per_day_usd=$(awk -v p="$price_total" 'BEGIN{printf "~$%.2f/день", p*14400/1e6*0.61}')
  fi
  echo "${cpu_h} · ${mem_h} RAM · ${stor_h} SSD${gpu_seg}|${price_total}|${denom}|${per_day_usd}"
}

# Pod health
POD_PHASE=$(kubectl get pod -n "$PROVIDER_NS" "$PROVIDER_POD" -o jsonpath='{.status.phase}/{.status.containerStatuses[0].ready}' 2>/dev/null)
if [[ "$POD_PHASE" != "Running/true" ]] && [[ -n "$POD_PHASE" ]]; then
  tg_send "💀 *CRITICAL* — provider pod \`$PROVIDER_POD\` is \`$POD_PHASE\`"
fi

# Logs since last checkpoint, ANSI stripped
NOW_ISO=$(iso)
if [[ -n "$LAST_LOG_TS" ]]; then
  LOGS_RAW=$(kubectl logs -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider --since-time="$LAST_LOG_TS" 2>/dev/null)
else
  LOGS_RAW=$(kubectl logs -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider --since=2m 2>/dev/null)
fi
LOGS=$(echo "$LOGS_RAW" | sed 's/\x1b\[[0-9;]*m//g')

# WON events — uniq by lease ID
WIN_IDS=$(echo "$LOGS" | grep "INF.*lease won" | grep -oE 'lease=[a-z0-9/]+' | cut -d= -f2 | sort -u)
while IFS= read -r LID; do
  [[ -z "$LID" ]] && continue
  KEY="WON:$LID"
  grep -qxF "$KEY" "$SEEN" && continue
  echo "$KEY" >> "$SEEN"
  IFS=/ read -r OWNER DSEQ GSEQ OSEQ PROV_X <<<"$LID"
  TENANT_SHORT=$(short_addr "$OWNER")
  RES=$(fetch_resources_summary "$OWNER" "$DSEQ" "$GSEQ")
  IFS='|' read -r RES_LINE _IGN_PRICE _IGN_DENOM _IGN_PD <<<"$RES"
  # Get the REAL winning lease price (not tenant max from group_spec)
  LEASE_J=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    provider-services query market lease get --owner "$OWNER" --dseq "$DSEQ" --gseq "$GSEQ" --oseq "$OSEQ" \
      --provider "$PROVIDER" --node "$NODE_RPC" -o json 2>/dev/null)
  REAL_PRICE=$(echo "$LEASE_J" | jq -r '.lease.price.amount // "0"' 2>/dev/null)
  REAL_DENOM=$(echo "$LEASE_J" | jq -r '.lease.price.denom // "uact"' 2>/dev/null)
  REAL_PRICE_INT=$(awk -v p="$REAL_PRICE" 'BEGIN{printf "%.0f", p}')
  PER_DAY_REAL=""
  if [[ "$REAL_DENOM" == "uact" ]]; then
    PER_DAY_REAL=$(awk -v p="$REAL_PRICE" 'BEGIN{printf "~\$%.2f/день", p*14400/1e6}')
  elif [[ "$REAL_DENOM" == "uakt" ]]; then
    PER_DAY_REAL=$(awk -v p="$REAL_PRICE" 'BEGIN{printf "~\$%.2f/день", p*14400/1e6*0.61}')
  fi
  tg_send "🟢 *Новая аренда*
${RES_LINE}
Цена: ${PER_DAY_REAL}
Tenant: \`$TENANT_SHORT\`
DSEQ: \`$DSEQ\`"
  WIN_COUNT_24H=$((WIN_COUNT_24H + 1))
done <<<"$WIN_IDS"

# CLOSED events — uniq by lease ID
CLOSE_IDS=$(echo "$LOGS" | grep "INF tearing down lease" | grep -oE 'lease=[a-z0-9/]+' | cut -d= -f2 | sort -u)
while IFS= read -r LID; do
  [[ -z "$LID" ]] && continue
  KEY="CLOSED:$LID"
  grep -qxF "$KEY" "$SEEN" && continue
  echo "$KEY" >> "$SEEN"
  IFS=/ read -r OWNER DSEQ GSEQ OSEQ PROV_X <<<"$LID"
  TENANT_SHORT=$(short_addr "$OWNER")
  RES=$(fetch_resources_summary "$OWNER" "$DSEQ" "$GSEQ")
  IFS='|' read -r RES_LINE PRICE DENOM PER_DAY <<<"$RES"
  L=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    provider-services query market lease get --owner "$OWNER" --dseq "$DSEQ" --gseq "$GSEQ" --oseq "$OSEQ" \
      --provider "$PROVIDER" --node "$NODE_RPC" -o json 2>/dev/null)
  CREATED=$(echo "$L" | jq -r '.lease.created_at // empty' 2>/dev/null)
  CLOSED_AT=$(echo "$L" | jq -r '.lease.closed_on // empty' 2>/dev/null)
  RATE=$(echo "$L" | jq -r '.lease.price.amount // "0"' 2>/dev/null)
  RATE_DENOM=$(echo "$L" | jq -r '.lease.price.denom // "uact"' 2>/dev/null)
  EARNED=""
  # earned = duration_in_blocks * rate (more accurate than withdrawn which lags)
  if [[ -n "$CREATED" && -n "$CLOSED_AT" && "$CLOSED_AT" != "0" && "$RATE" != "0" ]]; then
    BLOCKS=$((CLOSED_AT - CREATED))
    EARNED_RAW=$(awk -v b="$BLOCKS" -v r="$RATE" 'BEGIN{printf "%.0f", b*r}')
    EARNED_HUMAN=$(awk -v u="$EARNED_RAW" -v d="$RATE_DENOM" 'BEGIN{
      v=u/1e6;
      if (d=="uakt") v=v*0.605;  # AKT->USD using oracle ~0.605
      if (v<0.01) printf "\$%.4f", v;
      else if (v<1) printf "\$%.3f", v;
      else printf "\$%.2f", v;
    }')
    EARNED="${EARNED_HUMAN}"
  fi

  DUR=""
  if [[ -n "$CREATED" && -n "$CLOSED_AT" && "$CLOSED_AT" != "0" ]]; then
    BLOCKS=$((CLOSED_AT - CREATED))
    SECS=$((BLOCKS * 6))
    DUR=$(fmt_duration "$SECS")
  fi
  MSG="🔴 *Аренда закончилась*
${RES_LINE}"
  [[ -n "$DUR" ]] && MSG="$MSG
Длительность: ${DUR}"
  [[ -n "$EARNED" ]] && MSG="$MSG
Заработано: ${EARNED}"
  MSG="$MSG
Tenant: \`$TENANT_SHORT\`
DSEQ: \`$DSEQ\`"
  tg_send "$MSG"
  CLOSE_COUNT_24H=$((CLOSE_COUNT_24H + 1))
done <<<"$CLOSE_IDS"

# AKT balance check
NOW=$(ts)
DELTA=$((NOW - LAST_BAL_CHECK))
if [[ "$DELTA" -gt "${BALANCE_CHECK_EVERY:-300}" ]]; then
  BAL_JSON=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    provider-services query bank balances "$PROVIDER" --node "$NODE_RPC" -o json 2>/dev/null)
  AKT_UAKT=$(echo "$BAL_JSON" | jq -r '.balances[] | select(.denom=="uakt") | .amount' 2>/dev/null)
  AKT_UAKT="${AKT_UAKT:-0}"
  if [[ "$AKT_UAKT" -lt "${LOW_AKT_WARN:-5000000}" ]]; then
    LBA_DELTA=$((NOW - LAST_LOW_BAL_ALERT))
    if [[ "$LBA_DELTA" -gt 7200 ]]; then
      AKT_HUMAN=$(awk -v u="$AKT_UAKT" 'BEGIN{printf "%.4f", u/1e6}')
      tg_send "⚠️ *Низкий AKT баланс*: ${AKT_HUMAN} AKT (порог 5)
Провайдер может остаться без газа. Запусти burn-act или пополни AKT."
      LAST_LOW_BAL_ALERT=$NOW
    fi
  fi
  LAST_BAL_CHECK=$NOW
fi

# Daily summary
TODAY=$(date +%F)
HR=$(date +%H)
if [[ "$HR" == "${SUMMARY_HOUR:-9}" && "$LAST_SUMMARY_DAY" != "$TODAY" ]]; then
  BAL=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    provider-services query bank balances "$PROVIDER" --node "$NODE_RPC" -o json 2>/dev/null)
  ACT=$(echo "$BAL" | jq -r '.balances[] | select(.denom=="uact") | .amount' 2>/dev/null)
  AKT=$(echo "$BAL" | jq -r '.balances[] | select(.denom=="uakt") | .amount' 2>/dev/null)
  ACT_H=$(awk -v u="${ACT:-0}" 'BEGIN{printf "%.2f", u/1e6}')
  AKT_H=$(awk -v u="${AKT:-0}" 'BEGIN{printf "%.2f", u/1e6}')
  LEASES=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    provider-services query market lease list --provider "$PROVIDER" --state active --node "$NODE_RPC" -o json 2>/dev/null \
    | jq '.leases | length' 2>/dev/null)
  GPU_USED=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null | awk '{s+=$1; n++} END{if(n>0) printf "%.0f", s/n; else print "?"}')
  # Compute earned in last 24h by comparing to yesterday's snapshot
  EARNED_LINE=""
  if [[ -n "$YESTERDAY_ACT" && -n "$YESTERDAY_AKT" ]]; then
    DIFF_ACT=$(awk -v a="${ACT:-0}" -v b="$YESTERDAY_ACT" 'BEGIN{printf "%.4f", (a-b)/1e6}')
    DIFF_AKT=$(awk -v a="${AKT:-0}" -v b="$YESTERDAY_AKT" 'BEGIN{printf "%.4f", (a-b)/1e6}')
    # USD value: ACT \$1, AKT ~\$0.605
    DIFF_USD=$(awk -v ac="$DIFF_ACT" -v ak="$DIFF_AKT" 'BEGIN{printf "%.2f", ac + ak*0.605}')
    SIGN_ACT=""
    SIGN_AKT=""
    [[ "${DIFF_ACT:0:1}" != "-" ]] && SIGN_ACT="+"
    [[ "${DIFF_AKT:0:1}" != "-" ]] && SIGN_AKT="+"
    SIGN_USD=""
    [[ "${DIFF_USD:0:1}" != "-" ]] && SIGN_USD="+"
    EARNED_LINE="Заработано за сутки: ${DIFF_ACT} ACT, ${DIFF_AKT} AKT (≈ \$${DIFF_USD})"
  else
    EARNED_LINE="Заработано за сутки: первая сводка, baseline сохранён"
  fi
  TOTAL_USD=$(awk -v ac="${ACT:-0}" -v ak="${AKT:-0}" 'BEGIN{printf "%.2f", ac/1e6 + ak/1e6*0.605}')
  # Active leases listing — fetch from chain
  LEASES_JSON=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    provider-services query market lease list --provider "$PROVIDER" --state active --node "$NODE_RPC" -o json 2>/dev/null)
  CURRENT_BLOCK=$(kubectl exec -n "$PROVIDER_NS" "$PROVIDER_POD" -c provider -- \
    /bin/sh -c "curl -s --max-time 5 http://akash-node-1:26657/status" 2>/dev/null \
    | jq -r '.result.sync_info.latest_block_height // "0"')
  LEASES_LIST=""
  while IFS= read -r LEASE_J; do
    [[ -z "$LEASE_J" ]] && continue
    L_OWNER=$(echo "$LEASE_J" | jq -r '.lease.id.owner')
    L_DSEQ=$(echo "$LEASE_J" | jq -r '.lease.id.dseq')
    L_GSEQ=$(echo "$LEASE_J" | jq -r '.lease.id.gseq')
    L_CREATED=$(echo "$LEASE_J" | jq -r '.lease.created_at')
    L_RATE=$(echo "$LEASE_J" | jq -r '.lease.price.amount')
    L_DENOM=$(echo "$LEASE_J" | jq -r '.lease.price.denom')
    BLOCKS_AGO=$((CURRENT_BLOCK - L_CREATED))
    SECS_AGO=$((BLOCKS_AGO * 6))
    DAYS_F=$(awk -v s="$SECS_AGO" 'BEGIN{printf "%.1f", s/86400}')
    START_DATE=$(date -d "@$(($(date +%s) - SECS_AGO))" +'%d.%m' 2>/dev/null || echo '?')
    RES_OUT=$(fetch_resources_summary "$L_OWNER" "$L_DSEQ" "$L_GSEQ")
    L_RES_LINE=$(echo "$RES_OUT" | cut -d'|' -f1)
    L_PER_DAY=""
    if [[ "$L_DENOM" == "uact" ]]; then
      L_PER_DAY=$(awk -v p="$L_RATE" 'BEGIN{printf "\$%.2f", p*14400/1e6}')
    elif [[ "$L_DENOM" == "uakt" ]]; then
      L_PER_DAY=$(awk -v p="$L_RATE" 'BEGIN{printf "\$%.2f", p*14400/1e6*0.605}')
    fi
    LEASES_LIST="${LEASES_LIST}
• ${L_RES_LINE} — с ${START_DATE} (${DAYS_F} дн) · ${L_PER_DAY}/день"
  done < <(echo "$LEASES_JSON" | jq -c '.leases[]?' 2>/dev/null)
  [[ -z "$LEASES_LIST" ]] && LEASES_LIST="
(нет активных)"
  tg_send "📊 *Сводка за сутки* — $TODAY
$EARNED_LINE
На счету: *$ACT_H ACT* + *$AKT_H AKT* (≈ \$$TOTAL_USD)
Новых аренд: *$WIN_COUNT_24H*
Закрыто: *$CLOSE_COUNT_24H*

*Текущие аренды:*${LEASES_LIST}"
  # Save current balances as new yesterday baseline
  YESTERDAY_ACT="${ACT:-0}"
  YESTERDAY_AKT="${AKT:-0}"
  LAST_SUMMARY_DAY=$TODAY
  WIN_COUNT_24H=0
  CLOSE_COUNT_24H=0
fi

# Trim seen-leases to keep file bounded
if [[ $(wc -l < "$SEEN") -gt 1000 ]]; then
  tail -800 "$SEEN" > "${SEEN}.tmp" && mv "${SEEN}.tmp" "$SEEN"
fi

LAST_LOG_TS=$NOW_ISO
save_state
