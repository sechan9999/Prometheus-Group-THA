# Intraday Market Data

A full-stack app that gets intraday stock data from Yahoo Finance and shows it summarized by trading day.

| Path | What it is |
|---|---|
| [`backend/`](backend/) | Node.js + TypeScript (Express 5) REST API |
| [`frontend/`](frontend/) | Angular 22 UI: ticker search with autocomplete, date range, graph and table views |
| [`deploy/`](deploy/) | Kubernetes manifests (Kustomize) for both apps, and the local kind cluster config |
| [`scripts/k8s-local.sh`](scripts/k8s-local.sh) | Script to run the full stack on a local Kubernetes cluster |
| [`PROMPT_LOG.md`](PROMPT_LOG.md) | Log of the AI prompts used to build this project |

## Quick start (local)

Requires Node.js 22 or later. Use two terminals:

```bash
# Terminal 1: backend → http://localhost:3000
cd backend && npm install && npm run dev

# Terminal 2: frontend → http://localhost:4200 (proxies /api to the backend)
cd frontend && npm install && npm start
```

Open http://localhost:4200 and search for a ticker, e.g. `TSLA`.

## API

### `GET /api/stocks/{symbol}/intraday`

Takes the last month of 15-minute bars for `{symbol}` (regular trading hours only) and groups them by trading day. Days are in the **exchange's local timezone**. Each day reports:

- `lowAverage` / `highAverage`: the mean of that day's bar lows / highs, rounded to 4 decimal places.
- `volume`: the total volume for the day.

```json
[
  { "day": "2026-11-02", "lowAverage": 406.201, "highAverage": 408.9048, "volume": 39849689 }
]
```

Errors are returned as [RFC 9457](https://www.rfc-editor.org/rfc/rfc9457) `application/problem+json`:

| Status | When | How the UI handles it |
|---|---|---|
| 400 | The symbol is badly formed | Shows the error with a hint on ticker format. No retry, since retrying gives the same answer. |
| 404 | Yahoo has no data for the symbol | Same as 400. |
| 429 | The client exceeded the rate limit; the response includes `Retry-After` | Try again, disabled with a live countdown until the wait is over. |
| 502 / 504 | Yahoo failed / timed out | Try again. |
| 500 | Unexpected server error, with no details in the body | A generic message and Try again. |
| — | Network failure, or the browser's own timeout (30 s for data, 10 s for autocomplete) | "Unable to reach the server" or "Request timed out", with Try again. |

Any error clears the graph, table and date range, and appears in a red error panel the same width as the search row. **Ticker errors** (a badly formed symbol, a 400 or a 404) appear right under the date pickers and mark the search input invalid. **Service errors** (429, 5xx, network problems, timeouts) appear near the bottom of the page.

Rate limits are per client and **separate for each endpoint**: `RATE_LIMIT_PER_MINUTE` (60) for intraday data and `SEARCH_RATE_LIMIT_PER_MINUTE` (300) for autocomplete. That way typing in the search box can't use up the quota for loading data.

### `GET /api/symbols/search?q={text}`

Symbol suggestions for autocomplete, at most 8. `q` can be a ticker fragment or a company name.

```json
[{ "symbol": "TSLA", "name": "Tesla, Inc.", "exchange": "NASDAQ", "type": "Equity" }]
```

It returns 400 if `q` is missing, longer than 50 characters, or contains characters other than letters, digits, spaces and `. , & ' ^ = -`.

`GET /health` is used for liveness and readiness checks.

## Running the full stack

There are three ways to run it.

| | UI | API | Use it for |
|---|---|---|---|
| Node (dev) | http://localhost:4200 | http://localhost:3000 | Day-to-day development with hot reload |
| Docker Compose | http://localhost:8081 | http://localhost:3000 | A quick check of the production images |
| Kubernetes (kind) | http://localhost:8080 | http://localhost:8080/api | A production-like deployment |

### 1. Node (development)

See [Quick start](#quick-start-local). `ng serve` forwards `/api` to the backend using `frontend/proxy.conf.json`.

### 2. Docker Compose

```bash
docker compose up --build -d --wait    # UI → :8081, API → :3000
docker compose down
```

### 3. Kubernetes on Docker (kind)

Requires Docker, [kind](https://kind.sigs.k8s.io/) and kubectl. On macOS: `brew install kind kubectl`.

```bash
scripts/k8s-local.sh up                 # create cluster, build + load both images, deploy → http://localhost:8080
scripts/k8s-local.sh deploy             # rebuild and roll out after code changes
scripts/k8s-local.sh status             # pods / services
scripts/k8s-local.sh logs [frontend]    # tail logs (default: backend)
scripts/k8s-local.sh down               # delete the cluster
```

The same commands are available as npm scripts from either `backend/` or `frontend/`: `npm run k8s:start`, `npm run k8s:stop` and `npm run k8s:logs`.

**How it fits together:**

```
browser ──► localhost:8080 ──► [frontend Service, NodePort 30080]
                                 └─► frontend pods (nginx)
                                       ├─ /        → Angular app (static files)
                                       └─ /api/*   → http://backend  (ClusterIP Service, cluster DNS)
                                                       └─► backend pods (Node) ──► Yahoo Finance
```

- **Only the frontend is exposed.** The backend is a ClusterIP Service, and NetworkPolicies (`deploy/k8s/base/networkpolicies.yaml`) deny all traffic in the namespace in both directions, then allow only what the app uses: anyone to the frontend on 8080, frontend to backend on 3000, every pod to cluster DNS, and the backend to the public internet on 443 (Yahoo Finance) with private and cloud-metadata ranges excluded. No other pod can call the backend, and a compromised backend can't reach the Kubernetes API or other pods. The browser calls the API on the same origin, so there's no CORS and no backend URL built into the frontend bundle.
- **Client IPs are kept end to end:**
  - The NodePort uses `externalTrafficPolicy: Local`, so the client's IP isn't replaced with the node's.
  - nginx sets `X-Forwarded-For`.
  - The backend runs with `TRUST_PROXY=1`, so the rate limiter counts each client separately.
- **Both deployments:**
  - **2 replicas** (the backend autoscales from 2 to 5 on CPU, see below), rolling updates with `maxUnavailable: 0`, and startup, readiness and liveness probes.
  - A `preStop` delay so a redeploy doesn't drop requests. This was verified with continuous traffic during a rolling restart of both apps.
  - A PodDisruptionBudget per app (`maxUnavailable: 1`), so a node drain or cluster upgrade evicts one pod at a time and never takes the last ready one.
- **Backend autoscaling:** a HorizontalPodAutoscaler scales the backend between 2 and 5 replicas at 70% of its CPU request. It owns the replica count, so the backend Deployment sets no `replicas`. `scripts/k8s-local.sh up` installs metrics-server (v0.9.1) in the kind cluster for it; on another cluster, metrics-server must already be installed.
  - **Hardened pods:** non-root user, read-only root filesystem, all Linux capabilities dropped, `RuntimeDefault` seccomp profile, and no service-account token mounted. nginx gets `emptyDir` volumes for the config it renders at startup and for `/tmp`.
- **Frontend nginx:**
  - Serves the app, falling back to `index.html` for any page route.
  - Hashed files (`main-AB12CD34.js` and similar) are cached for a year. `index.html` is always revalidated.
  - Sends a strict CSP (`script-src 'self'`) and other security headers.
  - Has a `/healthz` endpoint.
- **Configuration:**
  - The backend reads `deploy/k8s/base/backend-config.env`, which kustomize turns into a ConfigMap with a content-hash suffix: changing a value and re-applying rolls the backend out automatically, and `kubectl rollout undo` restores the previous values.
  - The frontend reads `BACKEND_URL` from its environment, and nginx's template renders it into the config at startup.
- The `local` overlay uses the locally built `:local` images (never pulled) and the NodePort.

> **Note:** `kind create cluster` sets your kubectl current context to `kind-intraday-market-data`. The script always passes `--context` explicitly, so it never touches other clusters. Switch back with `kubectl config use-context <previous>`.

### Backend npm scripts (from `backend/`)

| Target | Build + start | Stop | Logs |
|---|---|---|---|
| Node | `npm start` (port 3000) | Ctrl-C | stdout |
| Docker | `npm run docker:start` | `npm run docker:stop` | `npm run docker:logs` |
| Kubernetes (kind) | `npm run k8s:start` | `npm run k8s:stop` | `npm run k8s:logs` |

Other scripts: `npm run dev` (hot reload), `npm run build`, `npm test`, `npm run verify` (typecheck, tests and build).

### Configuration

Settings come from environment variables and are validated at startup. See [`backend/.env.example`](backend/.env.example) for the full list.

### Known limitations

- The response cache and the rate limiter are **in memory, per replica**. With more than one replica, each pod keeps its own cache and its own rate-limit counts. A shared store such as Redis is the next step; the `Cache` interface is already in place for that.
- `TRUST_PROXY` must match the number of proxies actually in front of the API. In the kind setup that's 1 (nginx). Behind an additional ingress or load balancer it would be 2. If it's set too high, clients can spoof their IP.
