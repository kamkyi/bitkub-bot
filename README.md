# Bitkub Automated Trading System

A self-hosted spot trading bot for [Bitkub](https://www.bitkub.com), with a
FastAPI backend and a React operator console.

> ### Read this before anything else
>
> - **Paper trading is the default.** Live trading is impossible until you
>   deliberately enable it in the server environment and restart.
> - **This software cannot guarantee a profit, and does not try to.** A day with
>   zero trades and zero profit is a valid, expected outcome. Nothing in the
>   system will force a trade to hit a target.
> - **You can lose money.** Automated trading concentrates mistakes. Run it in
>   paper mode for a long time, read the P&L page *after* fees and server costs,
>   and only then decide whether live trading is worth it.
> - **No withdrawal capability exists in this codebase.** Give the bot's API key
>   trading permission only, with withdrawals disabled.

---

## What's in here

```
bitkub-bot/                        ← this directory (NOT a git repository)
├── docker-compose.yml             the whole stack
├── .env.example                   copy to .env; never commit .env
├── README.md
├── scripts/
│   ├── deploy.sh                  build, start, verify
│   ├── backup-db.sh               pg_dump → compressed, owner-only
│   └── restore-db.sh              destructive restore, with confirmation
├── bitkub-trading-bot-api/        ← git repository #1 (backend)
└── bitkub-trading-bot-dashboard/  ← git repository #2 (frontend)
```

The two applications are **independent git repositories**. The root directory is
deliberately not one: it holds your real `.env`, and it exists to wire the two
together locally.

---

## Quick start

```bash
cd bitkub-bot

cp .env.example .env

# Generate real secrets. Do not skip this.
openssl rand -hex 32   # → paste as POSTGRES_PASSWORD
openssl rand -hex 48   # → paste as JWT_SECRET

chmod 600 .env

docker compose build
docker compose up -d
docker compose ps
```

Then open **http://localhost:3000** and create the first operator account. That
bootstrap screen closes permanently once one account exists.

Or use the script, which also backs up, validates and verifies:

```bash
./scripts/deploy.sh --no-cache
```

### Verify it works

```bash
curl -s http://127.0.0.1:8000/api/health | jq
docker compose exec backend pytest
docker compose logs -f backend
```

The bot **does not start trading by itself**. Sign in, review the System page,
add symbols to the watchlist, then press Start.

---

## Architecture

```
                    ┌──────────────────────────────────────────┐
  browser  ────────▶│  frontend (nginx :8080 → host :3000)      │
                    │  serves the SPA, proxies /api → backend   │
                    └───────────────────┬──────────────────────┘
                                        │  same origin, HttpOnly cookie
                    ┌───────────────────▼──────────────────────┐
                    │  backend (FastAPI, host loopback :8000)   │
                    │                                           │
                    │  Strategy  →  Risk Manager  →  Order Mgr  │
                    │  proposes     authorises       executes   │
                    │                    │                      │
                    │              Live Guard ─── paper | live  │
                    └────────┬───────────────────────┬─────────┘
                             │                       │
                    ┌────────▼────────┐    ┌─────────▼────────┐
                    │  postgres :5432 │    │   redis :6379    │
                    │  (not exposed)  │    │  (not exposed)   │
                    └─────────────────┘    └──────────────────┘
                                        │
                                        ▼
                                 api.bitkub.com
```

Postgres and Redis have **no host port bindings**. The backend is published on
`127.0.0.1` only. The browser talks to nginx, which is the only service exposed
on a routable port.

### The separation that matters

Strategy code proposes. The Risk Manager authorises. The Order Manager executes.
These are separate modules, and `app/services/strategy/` imports nothing from
the execution or exchange layers — a strategy has no way to place an order, even
by mistake.

Every real-money order additionally passes a central live-trading guard that
checks nine independent conditions. The trading client refuses to be constructed
without it.

---

## Safety controls

| Control | Behaviour |
| --- | --- |
| Default mode | Paper. Live requires `TRADING_MODE=live` **and** `LIVE_TRADING_ENABLED=true` **and** credentials **and** a non-placeholder JWT secret. |
| Emergency stop | Blocks all new orders immediately and cancels open bot orders. Does **not** liquidate positions — that stays a deliberate act. |
| Clearing the stop | Leaves the bot PAUSED and requires reconciliation. It never auto-resumes. |
| Restart safety | After a restart, live orders stay blocked until a human confirms, by typing `ENABLE LIVE TRADING`. |
| Daily loss limit | Entries stop for the day when reached. |
| Profit protection | Once the day runs up, a floor is locked in; falling below it halts new entries. |
| Consecutive losses | Trading pauses after the configured streak. |
| Stale data | Market data older than `MARKET_DATA_STALENESS_SECONDS` blocks every trade. |
| Redis down | Trading stops. Without locks and idempotency, a duplicate order is possible — so no order is sent. |
| Unknown balance | Blocks entries. Unknown state is never treated as permission. |
| Exceptions | Every risk/guard path fails **closed**: an exception is a rejection, never an approval. |
| Withdrawals | Not implemented, anywhere. No interface method exists. |

**The dashboard cannot enable live trading.** Its confirmation dialogs are
usability protection; the backend enforces every state independently.

---

## Enabling live trading (deliberately)

Do not do this until you have run in paper mode long enough to have a meaningful
sample, and the P&L page shows a positive **operational** net profit — that is,
after fees, after slippage, and after the server bill.

1. Create a Bitkub API key. **Disable withdrawal permission.**
2. Verify the private-body symbol ordering — see
   [`bitkub-trading-bot-api/docs/BITKUB_API.md`](bitkub-trading-bot-api/docs/BITKUB_API.md#3--symbol-ordering--the-one-genuinely-ambiguous-area).
   This is the one behaviour that could not be verified without placing a real
   order.
3. Set the smallest position sizes and the tightest daily loss limit you are
   willing to lose entirely.
4. In `.env`:
   ```bash
   TRADING_MODE=live
   LIVE_TRADING_ENABLED=true
   BITKUB_API_KEY=...
   BITKUB_API_SECRET=...
   SECURE_COOKIES=true      # if you are behind HTTPS
   ```
5. `docker compose up -d --force-recreate backend`
6. Sign in. The banner turns **red**. Go to System, read every blocker, then
   confirm the live resume.
7. Watch the first trades manually. Do not walk away.

---

## Adaptive risk (AUTO) — paper first

The pipeline is **Signals → Risk Manager → Orders → Positions → Trades**; the
dashboard's Risk Manager page shows every decision with its exact reason.

| Policy | Where it applies by default | What it does |
| --- | --- | --- |
| **LEGACY** | LIVE | The original sizing, stops and exits — unchanged. |
| **AUTO** | PAPER | ATR/structure-aware stop, volatility-scaled, fee-inclusive sizing, profit lock → one partial → ATR trailing (no fixed full take-profit). |
| **MANUAL** | opt-in | AUTO's machinery with bounded operator-set values. |

In every policy: drawdown tiers (1.0× / 0.7× / 0.4×, entries pause at 8% below the
high-water mark), daily loss limit, exposure and position caps, stale-data and
exchange-rule checks, duplicate-order protection, and a re-validation right before
each order is sent. An order whose outcome is unknown blocks further orders until
it is reconciled with Bitkub.

Open positions always keep the plan they were opened with; changing Settings never
rewrites it.

**Enabling AUTO for live** (only after paper results support it — see *P&L → Policy
comparison*, which refuses to draw conclusions below 30 trades per policy):

1. `ADAPTIVE_POLICY_LIVE_ALLOWED=true` in `.env`, then `docker compose up -d --force-recreate backend`.
2. Settings → *Risk & exit policy* → LIVE policy = AUTO.
3. Reconcile, confirm the live resume, watch the first trades.

---

## Backups

```bash
./scripts/backup-db.sh              # → backups/bitkub-bot-<timestamp>.sql.gz
./scripts/restore-db.sh <dump>      # destructive; asks you to type RESTORE
```

Database dumps contain trading history and password *hashes*. They contain **no
Bitkub API secret and no JWT secret** — those live only in `.env`, which is not
in the database. Back up `.env` separately, and not in the same place.

⚠️ `docker compose down -v` **destroys the Postgres volume** and every trade,
setting and audit record with it. `down`, `restart`, `build` and `up` are safe.

---

## Operating notes

```bash
docker compose ps                        # health of all four services
docker compose logs -f backend           # structured JSON logs, secrets redacted
docker compose exec backend pytest       # the test suite
docker compose exec backend alembic current
docker compose restart backend
```

Logs are rotated at 10 MB × 5 files per service. API secrets, JWT secrets,
passwords and authorization headers are redacted before a line is ever written.

---

## Repository documentation

- [`bitkub-trading-bot-api/README.md`](bitkub-trading-bot-api/README.md) —
  backend architecture, the safety model, configuration layers, testing.
- [`bitkub-trading-bot-api/docs/BITKUB_API.md`](bitkub-trading-bot-api/docs/BITKUB_API.md) —
  every endpoint used, signing, symbol ordering, and what is **unverified**.
- [`bitkub-trading-bot-dashboard/README.md`](bitkub-trading-bot-dashboard/README.md) —
  frontend security model and conventions.

---

## Disclaimer

This software is provided as-is, for educational and personal use. It makes no
promise of profitability, and its authors accept no responsibility for financial
loss. Cryptocurrency trading carries substantial risk. Only trade with money you
can afford to lose entirely.
# bitkub-bot
