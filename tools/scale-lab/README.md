# Fleets of simulated agents

A throwaway control plane (published images, Envoy with client certificates, PostgreSQL, Valkey) and
the real agent binary in simulation mode, one process per host in one container. It publishes only
loopback ports 18080 and 19902, under the Compose project name `strato-scale`, and has memory and CPU
limits, so it can run beside another Strato on the machine.

    export NO_PROXY=localhost,127.0.0.1
    ./up.sh main-<sha> <agents to enroll> [sites]   # removes the previous lab, starts an empty one
    TOP=10 python3 steps.py 60 100 200 400          # idle load at growing sizes, with the slowest SQL
    python3 workload.py setup                       # networks, group, image; after agents are online
    python3 workload.py create 200 8 20             # 200 VMs, 8 requests at once, over 20 networks
    python3 workload.py start 16
    python3 events.py ring 1 | restart | crash 20
    ./f mem | count | stop
    docker compose down --volumes                   # removes everything

To test an own build: APP_DIR=<release build folder> COMPOSE_FILE=compose.yaml:compose.binary.yaml

Limits: FLEET_MEMORY, FLEET_CPUS, CONTROL_PLANE_CPUS, CONTROL_PLANE_MEMORY, DB_CPUS, DB_MEMORY,
DATABASE_POOL_SIZE, LAB_CPUSET (the CPUs that all of it may use, for example 0-11,16-27). An agent needs
about 8 MB on 4 cores and 10 to 11 MB on 24 threads. Results are added to state/results.jsonl.

`/health/live` is asked with the token and therefore waits for the database; `/health/live#anonymous` is
asked without it, as a container's health check does.

Not like a real fleet: simulated agents can't run the metadata service or the DNS resolver, so the
networks here have both off; no SPIRE; agents on one machine have no network delay.

## Results on a 32-thread machine, 2026-12-31

Control plane of main 61939ead (with PR 2261), agents of main-c5c87dc1ab9d, one run each, on a machine that
also ran another Strato. PostgreSQL had 4 cores and a pool of 16 connections. Envoy's limit was raised to
20,000 connections, except in the first table. All agents counted as able to run the DNS resolver.
The /health/live times include a sign-in check in the database, because the probe sends a token.

Envoy's default limit of 1,024 connections, one site, idle, 4 cores for the control plane:

| Agents | Control plane cores | /health/live p50 / p95 | Refused connections in Envoy | Requests waiting there |
| --- | --- | --- | --- | --- |
| 300 | 0.51 | 2.9 / 4.3 ms | 0 | 0 |
| 500 | 0.86 | 2.7 / 43 ms | 1,542 | 67 |
| 600 | 1.06 | 2.5 / 3.8 ms | 8,047 | 228 |

Idle agents with Envoy's limit raised:

| Agents | Sites | Cores allowed | Control plane cores | PostgreSQL cores | /health/live p50 / p95 | Agent list p50 |
| --- | --- | --- | --- | --- | --- | --- |
| 100 | 1 | 4 | 0.20 | 0.12 | 3 / 4 ms | 0.13 s |
| 500 | 1 | 4 | 0.80 | 0.34 | 2 / 4 ms | 0.46 s |
| 1,000 | 1 | 4 | 1.86 | 0.76 | 2 / 24 ms | 1.1 s |
| 1,250 | 1 | 4 | 2.83 | 1.10 | 3 / 213 ms | 2.0 s |
| 1,500 | 1 | 4 | 3.75 | 1.38 | 32 / 924 ms | 3.6 s |
| 1,500 | 10 | 4 | 3.7 | 1.2 | 42 / 1,722 ms | 6.2 s |
| 1,500 | 1 | 16 | 3.1 | 1.3 | 2.6 / 3.6 ms | 1.7 s |

The CPU of the control plane gives out first: at 1,500 agents it was at its 4-core limit about 70 % of the
time, with at most 10 of 16 database connections in use and no waits for locks. Memory ended the test at
1,500 agents, so there is no upper limit for 16 cores.

With VMs, 4 cores:

| Test | 750 agents, one site | 100 agents, 2,000 VMs |
| --- | --- | --- |
| Create VMs | 2.0 / 1.9 / 2.0 per second with 1 / 8 / 32 at once | 4.1 per second |
| Start | 600 VMs, all running, 56 of them after 35 to 55 s | |
| One firewall rule | all agents after 4 to 6 s, 7 to 12 s with 600 VMs | 1.2 s |
| Control plane restart | 38 s to stop and start, all agents back 32 s later | all agents back after 15 s |
| Valkey away for 60 s | 85 agents shown as offline for a short time | |
| Kill 75 agents | all shown as offline after 2 s | |
| At rest | | 1.8 control plane cores, 0.2 without VMs |

Skipped: 12 minutes at one size, a larger database pool, 1,250 agents at 10 sites, less than 1,000 with 16 cores.

## First results: cloud container, 4 cores for everything, main-969d524ed7cf, 2026-12-31

One run each, so take these as hints. Seconds and cores are of the control plane unless named.

| Agents | Sites | VMs | Control plane cores | PostgreSQL cores | /health/live p50 | Note |
| --- | --- | --- | --- | --- | --- | --- |
| 50 | 1 | 0 | 0.5 | 0.2 | 8 ms | probed the lists twice a second, later runs every 5 s |
| 200 | 1 | 120 | 1.3 | 0.4 | 8 ms | |
| 400 | 1 | 120 | 2.8 | 0.6 | 5.2 s | overloaded; VM list took 56 s |
| 400 | 8 | 0 | 1.7 | 0.6 | 18 ms | |

- First limit: each desired-state poll loaded every agent row of the site with all columns. PR 2261 asks
  PostgreSQL instead. Idle agents at one site, no VMs, 90 s each:

  | Agents | PR 2261 | Control plane cores | /health/live p50 |
  | --- | --- | --- | --- |
  | 200 | without / with | 1.35 / 0.78 | 10 ms / 8 ms |
  | 400 | without / with | 2.81 / 1.57 | 5.8 s / 13 ms |
  | 600 | with | 1.86 | 23 ms |

- Second limit: Envoy's 1,024 connections. At 600 agents about 175 requests waited in Envoy, and a firewall
  change reached the last agents after 22 s (4.8 s with 400 agents). Issue #2263.
- VM creates, 8 at once: about 5/s with 50 agents, 1.5/s with 400 agents at 8 sites. On one network they
  wait for each other on the network's `ipam` advisory lock.
- One firewall rule makes all agents' states be built again: 1.4 s with 50 agents, 22 s with 400.
- Restart with 400 agents: 90 % back after 7 s, all after 23 s.
- `GET /api/vms?limit=25` took about 0.6 s with 300 VMs and 50 agents.

## What the scripts can't show

- `events.py crash` kills processes, and the kernel then closes their connections. A host that loses power
  doesn't do that, so it is noticed only after its heartbeats stop.
- One control plane replica, no log bursts, and none of the costs of real Linux hosts.
- `events.py resolver` makes every agent count as able to run the DNS resolver. Without it the site check of
  PR 2261 runs in its cheap case.

## Settings for larger fleets

    export CONTROL_PLANE_IMAGE=...          # an own image, for example built from main
    export ENVOY_CONFIG=envoy-high.yaml     # 20,000 connections instead of Envoy's default 1,024
    export FLEET_MEMORY=14g CONTROL_PLANE_CPUS=4 CONTROL_PLANE_FILES=65536
