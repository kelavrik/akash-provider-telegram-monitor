# Akash Provider Telegram Monitor

A lightweight, **read-only** watcher that turns your Akash Network provider's activity into Telegram notifications.

Instead of refreshing dashboards, you get a message the moment a tenant rents your hardware, when they leave, how much you earned, and a daily revenue/inventory summary.

```
🟢 Новая аренда
4 CPU · 8 GB RAM · 100 GB SSD · 1× GPU
Цена: ~$15.20/день
Tenant: akash1abc12...xyz789
DSEQ: 26715531
```

```
🔴 Аренда закончилась
4 CPU · 8 GB RAM · 100 GB SSD · 1× GPU
Длительность: 2ч 13м
Заработано: $1.40
Tenant: akash1abc12...xyz789
DSEQ: 26715531
```

```
📊 Сводка за сутки — 2026-05-08
Заработано за сутки: 1.4500 ACT, 0.7200 AKT (≈ +$1.89)
На счету: 127.81 ACT + 158.88 AKT (≈ $223.93)
Новых аренд: 6
Закрыто: 4

Текущие аренды:
• 2 CPU · 4 GB RAM · 16 GB SSD — с 05.05 (3.0 дн) · $9.26/день
• 2 CPU · 2 GB RAM · 4 GB SSD — с 18.04 (20.0 дн) · $0.10/день
```

---

## Features

- 🟢 **Lease WON** — instant push when a tenant accepts your bid (resources, real winning price, tenant address)
- 🔴 **Lease CLOSED** — instant push when a tenant ends a lease (duration, total earned in $)
- ⚠️ **Low AKT balance** — warning when the wallet falls below a configurable threshold (you need AKT to pay tx gas)
- 💀 **Provider pod down** — alerts when the akash-provider pod is not Running/Ready
- 📊 **Daily summary** at a configurable hour: 24-hour earnings delta, total wallet, new vs. closed leases, current active leases with start dates and rates

All notifications are **deduplicated** by lease ID — one event = one message.

## Non-features (by design)

- 🔒 **Never signs transactions.** The script does not load the provider's private key. It cannot withdraw, send, or move money — only `kubectl logs` and `bank balances` style queries.
- 📜 **No write access** to the cluster. No `kubectl apply / delete / edit`. No `helm` calls.
- 🌐 **No incoming network ports.** Only outbound HTTPS to the Telegram API.

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│ host (root)                                                     │
│                                                                 │
│  systemd timer ─every 30s──► /opt/akash-monitor/watch.sh        │
│                                  │                              │
│                                  ├─ kubectl logs <provider-pod> │
│                                  │    (parses lease won/closed) │
│                                  │                              │
│                                  ├─ provider-services query     │
│                                  │   bank / market / deployment │
│                                  │                              │
│                                  ├─ writes /var/lib/akash-...   │
│                                  │   (state.env, seen-leases,   │
│                                  │    watch.log)                │
│                                  │                              │
│                                  └─ curl ─► api.telegram.org    │
│                                            (optional SOCKS proxy)│
└─────────────────────────────────────────────────────────────────┘
```

## Requirements

- An Akash Network **provider 0.12.0+** running in Kubernetes
- Host with `kubectl` configured for the provider's cluster (root access, since systemd unit and config live under `/opt`)
- `bash`, `jq`, `curl`, `awk`, `sed` (everything in any modern Linux)
- A Telegram bot token (free, via [@BotFather](https://t.me/BotFather))
- (Optional) SOCKS5 / HTTP proxy if `api.telegram.org` is blocked from your provider's region

## Install

```bash
git clone https://github.com/kelavrik/akash-provider-telegram-monitor.git
cd akash-provider-telegram-monitor
sudo ./install.sh

# Edit credentials
sudo nano /opt/akash-monitor/config.env
#   - TG_TOKEN (from @BotFather)
#   - TG_CHAT  (your chat id, see config.env.example for instructions)
#   - PROVIDER (your akash1... address)
#   - DRY_RUN="false" once you've confirmed alerts look right

# Start the recurring timer
sudo systemctl enable --now akash-monitor.timer

# Tail logs
journalctl -u akash-monitor.service -f
tail -f /var/lib/akash-monitor/watch.log
```

That's it. First real lease win/close event will land in your Telegram chat within ~30 seconds of being published on chain.

## Configuration

See [`config.env.example`](config.env.example) for fully commented options. The most common knobs:

| Variable | Purpose |
|---|---|
| `TG_TOKEN`, `TG_CHAT` | Telegram bot & destination chat(s) |
| `TG_PROXY` | SOCKS5/HTTP proxy for Telegram API (use if blocked) |
| `PROVIDER` | Your provider's `akash1...` wallet address |
| `NODE_RPC` | Tendermint RPC for chain queries (default: in-cluster akash-node) |
| `DRY_RUN` | `"true"` writes to log but doesn't actually send to Telegram (for testing) |
| `LOW_AKT_WARN` | uakt threshold below which a low-balance warning is sent |
| `SUMMARY_HOUR` | Hour of day (server time) when the daily summary is sent |

Multiple chat IDs (e.g. personal + group) are supported via comma-separation:
```bash
TG_CHAT="123456789,-1001234567890"
```

## Security notes

- **Never commit your `config.env`** — it contains the bot token. The repo's `.gitignore` already excludes it.
- If your token leaks (you posted it somewhere by accident), revoke immediately via `/revoke` in @BotFather and replace.
- Token is stored on disk with mode `0600` (root-only).
- The script runs as **root** because it uses systemd's standard `/etc/systemd/system/` path and the host's `/root/.kube/config`. If you want to drop privileges, edit `akash-monitor.service` and the file ownership accordingly.

## Troubleshooting

**Bot is silent even though there are real lease events.**
Check `/var/lib/akash-monitor/watch.log`. If it's empty or shows no recent `TG sent` lines, run the watcher manually with `bash -x`:
```bash
sudo bash -x /opt/akash-monitor/watch.sh
```
Common issues:
- `DRY_RUN="true"` is still set — flip to `"false"`.
- `api.telegram.org` is blocked at the network level — set `TG_PROXY`.
- Wrong `TG_CHAT` — message your bot once first to register the chat (private chats only).

**Detector shows 0 wins despite real activity.**
The provider logs ANSI color codes by default. The script strips them, but if the upstream provider image changes formatting, the regex `INF.*lease won` may need adjustment.

**Daily summary shows weird `?` for GPU avg or "first time, baseline saved".**
That's expected on the very first run — the script needs one cycle to record yesterday's balance as a baseline.

**Telegram returns "Bad Request: chat not found".**
You must send at least one message TO the bot from each chat (private or group) before the bot can send TO it. For groups, the bot needs to be a member with permission to send messages.

## Uninstall

```bash
sudo systemctl disable --now akash-monitor.timer
sudo rm -rf /opt/akash-monitor /var/lib/akash-monitor
sudo rm -f /etc/systemd/system/akash-monitor.{service,timer}
sudo systemctl daemon-reload
```

## Contributing

Issues and PRs welcome. Some ideas worth picking up:

- Per-event filters (e.g. only GPU-bearing leases, or only above $X/day)
- More languages for messages (currently mixed RU/EN; PRs to fully localize via `MSG_LANG=` welcome)
- Optional `/balance`, `/leases` interactive commands (would need to disable bot privacy in @BotFather)
- Push to multiple destinations beyond Telegram (Discord webhook, ntfy.sh, etc.)

## License

[MIT](LICENSE) — do whatever you want, just don't blame the authors if something goes wrong.

---

Built for the Akash Network provider community. Special thanks to anyone running a provider — you're keeping decentralized compute alive. 🖤
