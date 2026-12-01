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
| Unit/timer installed on the four workstations | **No** — not restored after the Ubuntu 26.04 reinstalls | `systemctl is-enabled dns-failover.timer` on Alexandria + Theophinia (`not-found`); Jacinda/Ferrias asleep, not yet checked |
| DNS servers advertised by DHCP | `192.168.8.2` **then** `192.168.8.8` (both, unfiltered first) | Kea `subnet4.option_data.domain_name_servers` in `/conf/config.xml` and the generated `kea-dhcp4.conf`; confirmed in a lease on Alexandria |
| DNS server the host actually queries | `.8.2` — `systemd-resolved` takes the first server as its current one | `resolvectl status` on Alexandria after `nmcli con up`: `Current DNS Server: 192.168.8.2`, `DNS Servers: 192.168.8.2 192.168.8.8` |
| Filtering in effect anywhere on the LAN | **No** — `doubleclick.net` still resolves to a real address on Alexandria | `dig doubleclick.net +short` |
| Does the shipped v1 script work on this baseline | **No** — it would log success and change nothing | [`docs/KNOWN-ISSUES.md`](docs/KNOWN-ISSUES.md) issues 1–3 |

So today: the project is **documented, not deployed**, and the fleet is running
unfiltered. Two separate things are missing and they should not be confused:

1. **The filtering path** — DHCP now advertises `.8.8`, but stored **second**, so
   `systemd-resolved` (and most clients) use `.8.2` first and filtering stays
   bypassed. Reordering that list is the remaining one-line fix
   (`DEPLOYMENT.md` §2a).
2. **The failover path** — the v1 script cannot switch a DHCP-supplied link
   server (issues 1–2), so installing it as-is restores nothing. It needs Track B
   (per-link `resolvectl`) or Track A's per-host `ignore-auto-dns`.

Read [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) §0 before installing anything.

---

## Topology

```
        LAN clients (desktops, phones, TVs)
                 │  DNS (desired: 192.168.8.8 only)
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

## How it behaves

| Pi-hole | Host resolver | Filtering |
|---|---|---|
| answering (`up`) | `192.168.8.8` | on |
| dead (`down`) | `192.168.8.2` | **off**, DNS still works |
| back (`up`) | `192.168.8.8` | on again |

The unit runs every 30 s and only acts on a state change. Worst-case detection
is one probe (up to ~6 s, see `KNOWN-ISSUES.md` 7) plus one timer interval —
about 36 s before a host stops using a dead Pi-hole.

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
dns-failover-check.sh     # the probe + switch logic (installed to /usr/local/bin)
dns-failover.service      # oneshot unit running the script
dns-failover.timer        # 30 s timer
```

These are the working copies. The installed copies live in
`/usr/local/bin/dns-failover-check.sh` and `/etc/systemd/system/`.

## 60-second health check

On any workstation:

```sh
dig @192.168.8.8 doubleclick.net +short +timeout=2 +tries=1   # 0.0.0.0 = filtering works
dig doubleclick.net +short                                    # via the local resolver
resolvectl status | sed -n '1,12p'                            # what the host really uses
```

If the second line returns a real IP while the first returns `0.0.0.0`, the
host is bypassing Pi-hole — the normal state after a reinstall.
