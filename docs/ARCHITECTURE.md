---
title: "ARCHITECTURE — dns-failover"
project: dns-failover
type: spec
status: draft
created: 2026-12-01
updated: 2026-12-01
author: [opencode]
source: ai-agent
original_path: "docs/ARCHITECTURE.md"
needs_review: true
---

# ARCHITECTURE — dns-failover

All facts in this document were verified on 2026-12-01 from `host-alexandria`
(Ubuntu 26.04.1). Commands used are quoted so they can be repeated; anything not
verified is marked **unverified**.

---

## 1. The problem being solved

The LAN has two resolvers:

| Address | What it is | Filtering | Authority for `lan.bastionestate.com` |
|---|---|---|---|
| `192.168.8.8` | Pi-hole (Docker container on TrueNAS Freya) | **yes** (gravity blocklists → `0.0.0.0`) | no — forwards the zone to `.8.2` |
| `192.168.8.2` | Unbound on OPNsense (+ Kea DHCP) | no | **yes** |

The desired default for every client is `.8.8`, so that ads, trackers and
telemetry are filtered. The problem is detecting when `.8.8` stops *resolving*,
which is not the same as when it stops *answering on the network*:

* `.8.8` is the NAS itself. If the `pihole` container dies, the address still
  replies to ICMP, still accepts TCP on other ports, and still serves its web UI.
  Any address-level liveness test ("can I reach the host") says healthy.
* DNS is advertised **per subnet**: Kea stores it in
  `subnet4.option_data.domain_name_servers`, and while `option_data_autocollect`
  is set (as it is on every subnet here) OPNsense overwrites it with the subnet's
  interface address on each Apply (`KeaDhcpv4::setNodes()`). There is therefore no
  global DNS field in the GUI, and why the LAN subnet reads `.8.2`. See
  `DEPLOYMENT.md` §2a for the change that makes it `.8.8`.
* `systemd-resolved` does not run an independent health probe. It tracks whether
  DNS transactions to a link's servers succeed, and only rotates to *another
  configured server* when one fails or is refused.
* If DHCP advertises exactly one server, there is no other server to rotate to.
  Every lookup then blocks for the full timeout, and applications see stalls
  rather than a clean failover.
* A Pi-hole whose upstream or database is broken may answer `SERVFAIL`. That is
  a completed transaction from `resolved`'s point of view: the server is
  considered alive and is not failed over.

`resolved.conf(5)` also states what this project ran into: *"Using `DNS=`
configures global DNS servers and does not suppress link-specific
configuration. Parallel requests will be sent to per-link DNS servers configured
automatically by systemd-networkd.service(8), NetworkManager(8), or similar
management services…"*. On a DHCP-configured Ubuntu 26.04 desktop the link
servers win, so editing the global `DNS=` line changes nothing. This is the
central defect of the shipped script — see `KNOWN-ISSUES.md` 1–2.

The conclusion that shaped this project: **probe the service, not the address**,
and apply the result explicitly rather than hoping the resolver notices.

## 2. Behaviour (v2, the shipped script)

Policy, in two sentences: **DHCP advertises the last-resort resolver** (`.8.2`,
unfiltered but co-resident with the gateway), and **this unit promotes a host to
the filtering resolver** (`.8.8`) while that resolver answers a real query —
demoting it again when it does not. Losing the unit therefore costs filtering,
not DNS. Losing both resolvers means the gateway is gone.

Candidates are tried in order (defaults; overridable in
`/etc/dns-failover.conf`):

```
192.168.8.8 | freya.lan.bastionestate.com | 192.168.8.8   # filtered
192.168.8.2 | freya.lan.bastionestate.com | 192.168.8.8   # unfiltered floor
# 9.9.9.9   | example.com                  | any           # opt-in last resort
```

Each run:

1. find the interface carrying the route to the first candidate (a VPN default
   route must not be chosen);
2. probe the candidates in order — the first one whose answer **matches the
   expected value** wins; a reply alone is not enough;
3. read what the link is actually using (`resolvectl dns <iface>`);
4. if it differs, set it to the single winner with `resolvectl dns`, flush
   caches, and read it back;
5. if nothing answers, change nothing and exit 2.

Because step 3 compares desired against actual on every run, a DHCP renewal that
resets the link's DNS is corrected on the next tick. The state file
(`/var/lib/dns-failover/state`) is for logging transitions, not for deciding.
Nothing edits configuration files and nothing restarts `systemd-resolved`.

Latency budget: two probes at `+timeout=1 +tries=1` (≈2 s worst case) plus up to
one 30 s timer interval — about 32 s before a host stops resolving through a dead
Pi-hole, and about the same to come back.

## 3. Failure taxonomy

| # | Failure | Symptom | Does an address check see it? | Does a real query see it? | What v2 does |
|---|---|---|---|---|---|
| 1 | `pihole` container stopped / crashed | Port 53 refused; everything else on `.8.8` fine | **No** | **Yes** (connection refused, `dig` rc 9) | demote to `.8.2` |
| 2 | Pi-hole up, Unbound `.8.2` down | `.lan` names fail; internet names still resolve via Pi-hole's Cloudflare upstreams | No | `.lan` probe fails on both candidates | change nothing — host stays on `.8.8` and the internet keeps resolving via Cloudflare |
| 3 | Pi-hole up, Cloudflare upstreams unreachable, Unbound fine | Internet names resolve via `.8.2`; mostly invisible | No | Not by a `.lan` probe | change nothing |
| 4 | Unbound `.8.2` down and Pi-hole also down | All DNS fails | n/a | Yes | change nothing, exit 2 (nothing to switch to) |
| 5 | TrueNAS `.8.8` down entirely | Nothing answers on `.8.8` | **Yes** | Yes | demote to `.8.2` |
| 6 | Pi-hole answering `SERVFAIL` (broken DB/upstream) | Lookups fail but the server replies | No | **Yes** — v2 validates the answer, not the exit status | demote to `.8.2` |
| 7 | Workstation network down | Nothing works | n/a | n/a | not this tool's job |

**Accepted assumption (stated by the operator, 2026-12-01):** Unbound is
co-resident with the default gateway, so "Unbound down while the WAN gateway is
up" is not an expected state, and clients are blind by design when Unbound is
down — the fallback is not meant to rescue that case. A `.lan` probe is therefore
acceptable, and the "change nothing" outcome in case 2 is the right one: the host
stays on a Pi-hole that still resolves the internet.

The probe (`freya.lan.bastionestate.com`) is forwarded by Pi-hole to Unbound, so
it tests both resolvers together. That is deliberate under this assumption: the
question being answered is "can this server resolve names a client actually
uses", not "is the dnsmasq process alive". `KNOWN-ISSUES.md` 4 records the
alternative (a Pi-hole-local record) and why v2 does not need it yet.

## 4. Design decisions

**ADR-001 — Filtered first, functional second.**
Primary is `.8.8` (filtering), fallback is `.8.2` (unfiltered but authoritative).
During a Pi-hole outage the LAN loses ad-blocking, not DNS. The alternative
(fallback to a public resolver) was rejected as the default because it silently
loses local name resolution; it is documented as an optional last resort in
`OPERATIONS.md` and is off.

**ADR-002 — Active DNS probe, never ping or a port scan.**
The failure this exists for (container on a live host) is invisible to address
checks. A probe must complete a real transaction and validate the *answer*, not
just the exit status.

**ADR-003 — Reconcile every run; state is for logging.**
v1 was edge-triggered, which is fragile: a DHCP renewal, a Network Manager
reapply or a reboot can silently restore the "wrong" server while the state file
still says otherwise. v2 therefore compares desired against actual on every tick
and corrects the difference, with `/var/lib/dns-failover/state` used only to
decide whether a transition is worth logging. Cost is one `resolvectl dns` read
per 30 s; the switch itself only happens when the two disagree.

**ADR-004 — DHCP advertises the floor; the unit promotes the filter.**
Originally: advertise a single server (`.8.8`) so filtering is deterministic and
failover is the unit's job. **Revised 2026-12-01:** the operator chose to
advertise both servers (`192.168.8.8` primary, `192.168.8.2` secondary) so that
clients which cannot run this tool get a native fallback. Consequences, accepted:

* preference follows **list order**, so the order is load-bearing — the stored
  value was `192.168.8.2,192.168.8.8` (the token field appends), `resolved` used
  `.8.2`, and filtering stayed off;
* there is no health check: the second server is tried only after a full client
  timeout, and `SERVFAIL` counts as a live server;
* the unit remains what makes failover proactive and deterministic rather than
  stall-then-fall-through.

**Measured the same day, 13:00, order corrected to `.8.8,192.168.8.2`.** Alexandria
used `.8.8` (filtered); Theophinia kept using `.8.2` (unfiltered) and stayed there
after `resolvectl flush-caches` and fresh queries. Same DHCP data, different
result. Uncached queries cost ~58 ms via `.8.8` vs ~10 ms via `.8.2` (Pi-hole
forwards to Unbound, adding a hop), so a latency-aware resolver has a standing
reason to prefer the unfiltered server. **Dual advertisement cannot guarantee
filtering.**

**Decided 2026-12-01 ~13:30 (final): DHCP advertises `.8.2` only, and the unit
promotes.** `.8.2` is the always-working floor (co-resident with the gateway);
the unit promotes a host to `.8.8` while that resolver answers. Consequences,
chosen deliberately:

* filtering is a **per-host capability**, not a LAN-wide guarantee — the four
  workstations get it if the unit is installed, everything else stays unfiltered;
* the failure mode of a missing or broken unit is *unfiltered*, never *no DNS*;
* a single advertised server means no client-side drift to the fast unfiltered
  resolver, which is what broke the dual-advertisement idea;
* the candidate chain makes the policy literal and extensible (a public last
  resort can be appended, but if `.8.2` is unreachable the gateway is gone and
  nothing else will help);
* phones, cameras and TVs migrate to their own VLANs, where this does not apply.

Non-Linux clients therefore have no filtering and no fallback; accepted.

**ADR-005 — Apply per link, not globally.**
Because link DNS from DHCP takes precedence over global `DNS=`, the working
mechanism is `resolvectl dns <iface> <server>` (runtime, immediate, no file
edit, no `systemd-resolved` restart) or a NetworkManager `ipv4.dns` +
`ipv4.ignore-auto-dns=yes` setting (persistent). The shipped v1 edits
`/etc/systemd/resolved.conf`, which cannot win on these hosts. `resolvectl` is
preferred for the switch because it does not disturb connections or the cache
beyond an explicit `resolvectl flush-caches`. v2 does not use the NM variant: the
floor is delivered by DHCP on purpose, so no per-host static DNS is configured.

**ADR-006 — No third fallback by default.**
If Pi-hole and Unbound are both down, the host keeps whatever it had and fails
loudly. Adding `1.1.1.1` would keep the internet working but silently bypass
both the filter and local authority, and would mask exactly the incident an
operator needs to see. The candidate chain makes it a one-line opt-in
(`dns-failover.conf.example`) for anyone who disagrees, at the cost of local
names.

**ADR-007 — 30 s timer, oneshot service.**
A timer rather than a daemon: no long-running process, survives upgrades,
logs to the journal, trivial to disable. Same-unit execution serialises runs, so
overlapping probes are not a concern (manual runs are — see `KNOWN-ISSUES.md` 7).

## 5. v2 as shipped

| Area | v1 (historical) | v2 (in this repo) |
|---|---|---|
| Target of the switch | `sed` on global `DNS=` in `resolved.conf` | `resolvectl dns <iface> <server>` on the link carrying the route to the first candidate |
| Decision | edge-triggered, two states | reconcile every run; state file only for logging |
| Policy | up/down | ordered candidate chain (`.8.8` → `.8.2` → optional public) |
| Probe | `dig` exit code only, name resolved via Unbound | answer must **match the expected address**; a reply is not enough |
| Interface | assumed | derived per run from the routing table (`IFACE` can force it) |
| State | `/var/run` (tmpfs) | `/var/lib/dns-failover/state` (`StateDirectory=`) |
| Modes | none | `--check`, `--dry-run` (both change nothing) |
| Concurrency | none | `flock` |
| Verify-after | none | `resolvectl dns` read-back + a stubbed lookup warning |
| Failure exit | 0 regardless | 2 when nothing answers, 3 when a change cannot be applied |

Components in the repo:

```
dns-failover-check.sh        the logic (v2)
dns-failover.conf.example    candidate chain and timeouts (/etc/dns-failover.conf)
dns-failover.service         oneshot, StateDirectory=dns-failover
dns-failover.timer           30 s
```

Still open, deliberately: alerting on transition (issue 13), a version/build
stamp (issue 14), and installation on the four workstations (DEPLOYMENT).

Interface names per host, for reference — v2 does **not** use this table:

| Host | IP | Interface |
|---|---|---|
| Alexandria | 192.168.8.205 | `enp7s0` |
| Theophinia | 192.168.8.215 | `enp34s0` |
| Jacinda | 192.168.8.155 | `enp6s0` |
| Ferrias | 192.168.8.100 | `enp0s31f6` |

(from `agent_resources` host records, verified 2026-12-01)

## 6. Related components (facts, verified 2026-12-01)

| Component | Detail |
|---|---|
| Pi-hole | `pihole/pihole:latest`, container `pihole` on `host-truenas-freya` (192.168.8.8); `53/tcp` + `53/udp` bound to `192.168.8.8`; web UI host port `20720`; `67/udp` also published; restart policy `always`; reported `Up 2 months (healthy)` |
| Pi-hole version | `dig @192.168.8.8 version.bind chaos txt` → `"dnsmasq-pi-hole-v2.93"` |
| Pi-hole version | FTL v6.6.2; config lives in `/etc/pihole/pihole.toml`, not `setupVars.conf` |
| Pi-hole upstreams | `server=192.168.8.2`, `1.0.0.1`, `1.1.1.1`; zone forward `server=/lan.bastionestate.com/192.168.8.2` |
| Pi-hole local DNS | none — `hosts/custom.list` has no entries, so every `.lan` name is answered by Unbound, not by Pi-hole |
| Blocklists | `gravity.db` 4.9 MB, refreshed 2026-11-29; test `doubleclick.net` → `0.0.0.0` |
| Unbound | `192.168.8.2`, version `unbound 1.25.1`; authoritative for `lan.bastionestate.com` |
| DHCP | Kea on OPNsense 26.1.11, two subnets: `192.168.8.0/24` (id 1, pool `.12-.240`, lease 4000 s) and `192.168.2.0/24` (id 2). DNS option is per subnet in `option_data.domain_name_servers`; autocollect is **off** on the LAN subnet. Value `192.168.8.8,192.168.8.2` at 12:55 AEDT, to be reduced to `.8.2` only (ADR-004). Two switch reservations (`es208gp-bedroom` `.127`, `es208gp-garage` `.108`) pin their own `.8.2`. |
| Kea control agent | `http://192.168.8.2:8050`, plain HTTP, **no authentication**, talks to `kea-dhcp4` over `/var/run/kea/kea4-ctrl-socket`. Runtime only: OPNsense regenerates `kea-dhcp4.conf` from `config.xml` on Apply. Recorded in `agent_resources` as `svc-kea-ctrl-agent`. |
| Workstation resolver | `systemd-resolved` active, `/etc/resolv.conf` → stub `127.0.0.53`, link scopes from DHCP |
| Firewall/network | see `agent_resources/data/hosts/host-opnsense.yaml`; anything requiring OPNsense changes is Tier 2 |

**Caution:** the Pi-hole container also publishes `67/udp`. Kea on `.8.2` is the
real DHCP server; Pi-hole's own DHCP server must stay disabled, or the LAN gets
two DHCP servers. Do not "fix" a DHCP problem by enabling Pi-hole DHCP.

## 7. Out of scope

* Making non-Linux clients fail over (they cannot; see ADR-004).
* Running Pi-hole anywhere other than TrueNAS (the container-on-a-host failure
  mode is the whole reason for the probe).
* Replacing Unbound or Kea.
* Filtering guarantees — Pi-hole's lists are maintained separately; this repo
  only cares whether Pi-hole answers.
