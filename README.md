# Redis High Availability on Kubernetes with Sidecar Proxy Failover

A production-grade Redis HA setup on Kubernetes using **Sentinel-based automatic failover** and an **HAProxy sidecar proxy** that makes failover completely transparent to your application — zero dropped requests, zero client-side Sentinel logic.

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│                     Kubernetes Cluster                          │
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐   │
│  │              StatefulSet: redis-node (3 Pods)            │   │
│  │                                                          │   │
│  │   Pod 0                Pod 1               Pod 2         │   │
│  │  ┌────────────┐     ┌────────────┐     ┌────────────┐    │   │
│  │  │Redis Master│     │Redis Repli.│     │Redis Repli.│    │   │
│  │  │  (6379)    │     │  (6379)    │     │  (6379)    │    │   │
│  │  ├────────────┤     ├────────────┤     ├────────────┤    │   │
│  │  │ Sentinel   │     │ Sentinel   │     │ Sentinel   │    │   │
│  │  │ (26379)    │     │ (26379)    │     │ (26379)    │    │   │
│  │  └────────────┘     └────────────┘     └────────────┘    │   │
│  └──────────────────────────────────────────────────────────┘   │
│        ▲                                                        │
│        │  Headless Service (DNS: redis-node-X.redis-headless)   │
│        │                                                        │
│  ┌──────────────────────────────────────────────────────────┐   │
│  │         Deployment: proxy-demo-app                       │   │
│  │  ┌─────────────────────┐  ┌──────────────────────────┐   │   │
│  │  │   Python App        │  │   HAProxy Sidecar        │   │   │
│  │  │   connects to       │──│   localhost:6379          │   │   │
│  │  │   localhost:6379    │  │                           │   │   │
│  │  │   (knows NOTHING    │  │  - tcp-check role:master  │   │   │
│  │  │    about Sentinel)  │  │  - timeout queue 25s      │   │   │
│  │  │                     │  │  - auto-routes to master   │   │   │
│  │  └─────────────────────┘  └──────────────────────────┘   │   │
│  └──────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────┘
```

### How It Works

1. **StatefulSet** runs 3 pods, each containing a Redis instance + a Sentinel sidecar.
2. **Sentinel** monitors the master. When the master dies, Sentinels hold a quorum vote and promote a replica.
3. **HAProxy sidecar** sits inside the application pod and binds to `localhost:6379`. It continuously health-checks all 3 Redis nodes using `INFO REPLICATION` and only routes traffic to the one responding with `role:master`.
4. **During failover**, HAProxy detects the master going DOWN and **queues the application's request in memory** (up to 25 seconds). Once Sentinel promotes a new master (~6–7s), HAProxy detects it and flushes the queue — the app's `SET` command succeeds on its first try.
5. **The application** connects blindly to `localhost:6379`. It has zero awareness of Sentinel, topology, or failover.

---

## Repository Structure

```
k8s-redis/
├── configmap.yaml              # Init script, redis.conf, sentinel.conf
├── services.yaml               # Headless + ClusterIP services
├── statefulset.yaml            # 3-node Redis + Sentinel StatefulSet
├── demo-app.yaml               # Sentinel-aware app (for comparison)
├── app-with-proxy.yaml         # HAProxy sidecar + dumb Python app
├── failover_proxy_test.sh      # Automated failover simulation script
└── README.md
```

### Manifest Breakdown

| File | What It Creates | Purpose |
|------|----------------|---------|
| `configmap.yaml` | `ConfigMap: redis-config` | Contains `init.sh` (dynamic master/replica role assignment based on pod index), `redis.conf`, and `sentinel.conf` |
| `services.yaml` | `Service: redis-headless-svc` + `Service: redis-sentinel-svc` | Headless for stable DNS (`redis-node-X.redis-headless-svc`); ClusterIP for Sentinel discovery |
| `statefulset.yaml` | `StatefulSet: redis-node` (3 replicas) | Each pod runs 2 containers: `redis` + `sentinel`. Uses PVCs for data persistence |
| `demo-app.yaml` | `Deployment: redis-demo-app` | A Sentinel-aware Python app (uses `redis.sentinel.Sentinel` client). Requires app-level failover logic |
| `app-with-proxy.yaml` | `Deployment: proxy-demo-app` | The sidecar pattern — a "dumb" Python app + HAProxy. App connects to `localhost:6379`, HAProxy handles all routing |
| `failover_proxy_test.sh` | — | Bash script that identifies the current master, crashes it, captures logs from all 3 components (app, proxy, sentinel) |

---

## Quick Start

### Prerequisites
- A running Kubernetes cluster (minikube, kind, k3s, EKS, GKE, etc.)
- `kubectl` configured and connected

### Deploy

```bash
# 1. Create the ConfigMap (init script + Redis/Sentinel configs)
kubectl apply -f configmap.yaml

# 2. Create the Services (headless + sentinel)
kubectl apply -f services.yaml

# 3. Deploy the StatefulSet (3 Redis + Sentinel pods)
kubectl apply -f statefulset.yaml

# 4. Wait for all pods to be ready
kubectl rollout status statefulset/redis-node

# 5. Deploy the demo app with HAProxy sidecar
kubectl apply -f app-with-proxy.yaml
```

### Verify
```bash
# Check pods
kubectl get pods

# Watch app logs (should show continuous SUCCESS writes)
kubectl logs deployment/proxy-demo-app -c app -f

# Check who is master via Sentinel
kubectl exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name mymaster
```

---

## Failover Simulation

### Automated Test
```bash
chmod +x failover_proxy_test.sh
./failover_proxy_test.sh
```

This script will:
1. Identify the current Redis master via Sentinel
2. Start capturing logs from the app, HAProxy, and Sentinel
3. **Delete the master pod** (simulating a crash)
4. Wait for failover to complete
5. Save all logs to `app.log`, `proxy.log`, and `sentinel.log`

### Manual Test
```bash
# 1. Find the master
kubectl exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name mymaster

# 2. Delete it
kubectl delete pod redis-node-0

# 3. Watch the app logs (notice: zero crashes!)
kubectl logs deployment/proxy-demo-app -c app -f

# 4. Watch HAProxy detect failure and recovery
kubectl logs deployment/proxy-demo-app -c proxy -f
```

---

## Failover Results

### Timeline (from actual test logs)

| Time | Event | Component |
|------|-------|-----------|
| T+0s | Master pod deleted | `kubectl` |
| T+1s | HAProxy marks node DOWN (`Layer4 timeout`) | HAProxy |
| T+1s | HAProxy begins queuing app connections | HAProxy |
| T+5s | Sentinel detects `+sdown` (subjectively down) | Sentinel |
| T+5.1s | Sentinel reaches `+odown` (quorum 2/2) | Sentinel |
| T+5.5s | Sentinel elects leader, sends `SLAVEOF NO ONE` | Sentinel |
| T+6s | `+switch-master` — new master promoted | Sentinel |
| T+6.5s | HAProxy detects new master (`Layer7 check passed`) | HAProxy |
| T+6.5s | HAProxy flushes queued connections to new master | HAProxy |
| T+6.5s | App's `SET` command succeeds (was blocked, now completes) | App |

**Total failover time: ~6–7 seconds**
**Application errors: ZERO** (with 20s socket timeout + 25s queue timeout)

### What The Logs Prove

**App logs** — Uninterrupted sequence of `SUCCESS: Wrote -> proxy-message-N`. No timeout errors, no connection refused, no crashes.

**HAProxy logs** — Shows the exact moment each backend goes DOWN and comes back UP:
```
Server redis-master/node-0 is DOWN, reason: Layer4 timeout...
backend redis-master has no server available!
Server redis-master/node-1 is UP, reason: Layer7 check passed...
```

**Sentinel logs** — Shows the quorum mechanics:
```
+sdown master mymaster ...
+odown master mymaster ... #quorum 2/2
+switch-master mymaster <old-ip> 6379 <new-ip> 6379
```

---

## Key Configuration Details

### HAProxy Health Check Logic
```
tcp-check send PING\r\n
tcp-check expect string +PONG
tcp-check send info\ replication\r\n
tcp-check expect string role:master    ← Only routes to the actual master
tcp-check send QUIT\r\n
tcp-check expect string +OK
```
HAProxy checks every node every 1 second (`inter 1s`). Only the node returning `role:master` in its `INFO REPLICATION` output receives traffic.

### Timeout Tuning
| Parameter | Value | Why |
|-----------|-------|-----|
| `timeout queue` (HAProxy) | `25s` | Holds app connections during failover. Must be > failover time (~7s) |
| `socket_timeout` (Python) | `20s` | App-side patience. Must be > failover time to avoid timeout errors |
| `down-after-milliseconds` (Sentinel) | `5000ms` | How long Sentinel waits before marking master as subjectively down |
| `failover-timeout` (Sentinel) | `10000ms` | Max time for the entire failover operation |
| `inter` (HAProxy check) | `1s` | How often HAProxy health-checks each backend |

---

## Two Approaches Compared

This repo contains two approaches for connecting apps to Redis HA:

| Feature | Sentinel-Aware App (`demo-app.yaml`) | Sidecar Proxy (`app-with-proxy.yaml`) |
|---------|--------------------------------------|---------------------------------------|
| App complexity | Must use `redis.sentinel.Sentinel` client | Plain `redis.Redis(host='localhost')` |
| Failover handling | App must catch errors and re-discover master | Transparent — HAProxy handles everything |
| Language dependency | Needs a Redis client with Sentinel support | Works with ANY language/framework |
| Error during failover | App sees connection errors, must retry | Zero errors (proxy queues requests) |
| Network knowledge | App must know Sentinel service address | App only knows `localhost:6379` |

**The sidecar proxy pattern is the recommended approach** for production microservices.

---

## Cleanup

```bash
kubectl delete -f app-with-proxy.yaml
kubectl delete -f demo-app.yaml
kubectl delete -f statefulset.yaml
kubectl delete -f services.yaml
kubectl delete -f configmap.yaml
kubectl delete pvc -l app=redis
```
