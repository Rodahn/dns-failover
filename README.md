---
title: "dns-failover — Pi-hole health probe with explicit DNS failover"
project: dns-failover
type: readme
status: draft
created: 2026-12-01
updated: 2026-12-01
author: [opencode]
source: ai-agent
original_path: "README.md"
needs_review: true
---

# dns-failover — Pi-hole health probe with explicit DNS failover

A small systemd service + timer that probes the LAN's **filtering** resolver
(Pi-hole on TrueNAS, `192.168.8.8`) with a real DNS query and, when it stops
answering, repoints the host's resolver at the **unfiltered authority**
(OPNsense Unbound, `192.168.8.2`) — and repoints it back when Pi-hole returns.

It exists because `systemd-resolved` cannot be relied on to notice that Pi-hole
has died: Pi-hole is a container on a NAS that keeps answering on its IP, and
`resolved` has no independent health probe of its own. See
[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

---

## Status — 2026-12-01

| Fact | Value | How it was checked |
|---|---|---|
| Script in the repo | **v2** — per-link `resolvectl`, validated answers, reconcile every run, `--check`/`--dry-run` | `dns-failover-check.sh`; tested on Alexandria |
| Unit/timer installed on the four workstations | **No** — not restored after the Ubuntu 26.04 reinstalls | `systemctl is-enabled dns-failover.timer` on Alexandria + Theophinia (`not-found`) |
| DHCP advertised DNS (transitional) | `192.168.8.8,192.168.8.2` — target is **`192.168.8.2` only** (the floor), with the unit promoting hosts to `.8.8` | `domain_name_servers` in `/conf/config.xml`; Kea generated config |
| Filtering today | Host-dependent: Alexandria `.8.8` (filtered), Theophinia `.8.2` (unfiltered) | `resolvectl status` + `dig doubleclick.net` on both, 2026-12-01 ~13:00 |
| v1 script (2026-04) | **Cannot work** on this baseline; v2 replaces it | [`docs/KNOWN-ISSUES.md`](docs/KNOWN-ISSUES.md) 1–3 |

Design in one line: **DHCP advertises `.8.2` (always works, unfiltered); the unit
promotes each host to `.8.8` while it resolves.** So a missing or broken unit
costs filtering, never DNS — and non-Linux devices simply stay unfiltered.

Read [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) §0 before installing anything.

---

## Topology

```
        LAN clients (desktops, phones, TVs)
                 │  DHCP: .8.2 floor; unit promotes this host to .8.8
                 ▼
   ┌─────────────────────────────┐        ┌──────────────────────────────┐
   │ 192.168.8.8  TrueNAS Freya  │        │ 192.168.8.2  OPNsense        │
   │  docker: pihole/pihole      │  fwd   │  unbound 1.25.1              │
   │   ├ dnsmasq + gravity lists │ ─────► │   ├ authority for            │
   │   ├ blocks → 0.0.0.0        │  plus  │   │   lan.bastionestate.com  │
   │   └ web UI :20720           │  1.1.1.1│   └ recursion                │
   └─────────────────────────────┘        │  kea (DHCP, hands out DNS)   │
                                          └──────────────────────────────┘
```

* `192.168.8.8` is **not** a DNS appliance — it is the NAS. Stopping the
  `pihole` container leaves the IP answering perfectly; only a DNS transaction
  reveals the outage.
* `192.168.8.2` is Unbound on the router: authoritative for
  `lan.bastionestate.com` and a recursive resolver. It has **no** blocklists.
* A workstation on the fallback keeps working but loses filtering. That is the
  intended trade: filtered, then functional, then broken.

## How it behaves (v2)

Candidates are tried in order; the first whose answer matches wins:

```
.8.8 (Pi-hole, filtered)  →  .8.2 (Unbound, unfiltered floor)  →  [optional public]
```

| Reachable candidate | Host resolver | Filtering |
|---|---|---|
| `.8.8` answers | `.8.8` (single server) | on |
| `.8.8` dead, `.8.2` answers | `.8.2` | **off**, DNS still works |
| `.8.8` back | `.8.8` | on again |
| neither answers | left as-is, unit exits 2 | — (the gateway is gone) |

The unit reconciles every run rather than only on transitions, so a DHCP renewal
that resets the link is corrected within one tick. Worst case is one 30 s
interval plus ~2 s of probing.

## Documentation map

| Read | For |
|---|---|
| [`AGENTS.md`](AGENTS.md) | Agent operating rules: what may be changed, how to verify, what never to do |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | Topology, failure taxonomy, why `resolved` fails, design decisions (ADRs) |
| [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) | Install / restore / rollback on Ubuntu 26.04, per-host access, post-reinstall checklist |
| [`docs/OPERATIONS.md`](docs/OPERATIONS.md) | Runbook: health checks, safe outage simulation, incident matrix, fleet audit |
| [`docs/KNOWN-ISSUES.md`](docs/KNOWN-ISSUES.md) | Defects in the shipped v1 script, with evidence and fixes |
| [`docs/PROVENANCE.md`](docs/PROVENANCE.md) | Original 2026-04 write-up (credit to Leo / Gemini), kept verbatim |

## Files in this repo

```
dns-failover-check.sh      # the logic (v2), installed to /usr/local/bin
dns-failover.conf.example  # candidate chain + timeouts (/etc/dns-failover.conf)
dns-failover.service       # oneshot unit running the script
dns-failover.timer         # 30 s timer
```

Installed copies live in `/usr/local/bin/dns-failover-check.sh`,
`/etc/systemd/system/` and (optionally) `/etc/dns-failover.conf`.

## 60-second health check

On any workstation:

```sh
dig @192.168.8.8 doubleclick.net +short +tries=1   # 0.0.0.0 = filtering works
dig doubleclick.net +short                         # via the local resolver
resolvectl dns <iface>                             # .8.8 alone when promoted
sudo /usr/local/bin/dns-failover-check.sh --check   # what the unit would choose
```

If the second line returns a real IP, that host is on the unfiltered floor —
either the unit is not installed/running, or Pi-hole is genuinely down (the
`--check` output distinguishes the two).
