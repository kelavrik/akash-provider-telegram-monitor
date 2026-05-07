#!/bin/bash
# =============================================================================
#  Akash Provider Telegram Monitor — installer
# =============================================================================
#  Run on the host that runs your akash-provider Kubernetes pod (with kubectl
#  configured for that cluster). Idempotent: safe to re-run for upgrades.
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ $EUID -ne 0 ]]; then
  echo "Please run as root (sudo). Needed to install systemd units and write to /opt." >&2
  exit 1
fi

# Dependency check
missing=()
for c in kubectl jq curl awk sed; do
  command -v "$c" >/dev/null 2>&1 || missing+=("$c")
done
if [[ ${#missing[@]} -gt 0 ]]; then
  echo "Missing required commands: ${missing[*]}" >&2
  echo "Install them and re-run, e.g.:  apt install -y ${missing[*]}" >&2
  exit 1
fi

echo "[1/5] Creating directories…"
mkdir -p /opt/akash-monitor /var/lib/akash-monitor

echo "[2/5] Installing watch.sh…"
install -m 750 -o root -g root "$REPO_DIR/watch.sh" /opt/akash-monitor/watch.sh

echo "[3/5] Configuration…"
if [[ -f /opt/akash-monitor/config.env ]]; then
  echo "      /opt/akash-monitor/config.env already exists, leaving it alone."
else
  install -m 600 -o root -g root \
    "$REPO_DIR/config.env.example" /opt/akash-monitor/config.env
  echo "      Created /opt/akash-monitor/config.env from template."
  echo "      ⚠️  EDIT IT before enabling the timer (TG_TOKEN, TG_CHAT, PROVIDER)."
fi

echo "[4/5] Initial state files…"
if [[ ! -f /opt/akash-monitor/state.env ]]; then
  cat > /opt/akash-monitor/state.env <<'EOF'
LAST_LOG_TS=
LAST_BAL_CHECK=0
LAST_LOW_BAL_ALERT=0
LAST_SUMMARY_DAY=
WIN_COUNT_24H=0
CLOSE_COUNT_24H=0
YESTERDAY_ACT=
YESTERDAY_AKT=
EOF
  chmod 600 /opt/akash-monitor/state.env
fi
touch /var/lib/akash-monitor/seen-leases.txt /var/lib/akash-monitor/watch.log
chmod 600 /var/lib/akash-monitor/seen-leases.txt /var/lib/akash-monitor/watch.log

echo "[5/5] Installing systemd units…"
install -m 644 "$REPO_DIR/systemd/akash-monitor.service" /etc/systemd/system/
install -m 644 "$REPO_DIR/systemd/akash-monitor.timer"   /etc/systemd/system/
systemctl daemon-reload

echo
echo "✓ Installed."
echo
echo "Next steps:"
echo "  1) Edit /opt/akash-monitor/config.env (TG_TOKEN, TG_CHAT, PROVIDER, …)"
echo "  2) (Optional) Run a one-off dry test:   /opt/akash-monitor/watch.sh"
echo "  3) Enable the recurring timer:          systemctl enable --now akash-monitor.timer"
echo "  4) Tail logs:                           journalctl -u akash-monitor.service -f"
echo "                                          tail -f /var/lib/akash-monitor/watch.log"
echo
echo "To uninstall:"
echo "  systemctl disable --now akash-monitor.timer"
echo "  rm -rf /opt/akash-monitor /var/lib/akash-monitor /etc/systemd/system/akash-monitor.{service,timer}"
echo "  systemctl daemon-reload"
