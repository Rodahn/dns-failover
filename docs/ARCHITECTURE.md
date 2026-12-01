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

## 2. Behaviour

```
probe: dig @192.168.8.8 <probe-name>   →  answer valid?  ── yes ──► state=up
                                                          └ no ───► state=down

state changed?  no  → do nothing
                yes → up   : set resolver to 192.168.8.8, flush cache, log
                    → down : set resolver to 192.168.8.2, flush cache, log
```

The state machine only has two states; the file `/var/run/dns-failover.state`
(v1) exists solely to avoid rewriting config on every 30 s tick.

Latency budget: one probe (`+timeout=2`, default `+tries=3` → up to ~6 s) plus
up to 30 s timer interval. Worst case ≈ 36 s before a host stops using a dead
Pi-hole.

## 3. Failure taxonomy

| # | Failure | Symptom | Does an address check see it? | Does a real query see it? | Correct response |
|---|---|---|---|---|---|
| 1 | `pihole` container stopped / crashed | Port 53 refused; everything else on `.8.8` fine | **No** | **Yes** (connection refused, `dig` rc 9) | fail over to `.8.2` |
| 2 | Pi-hole up, Unbound `.8.2` down | `.lan` names fail; internet names still resolve via Pi-hole's Cloudflare upstreams | No | `.lan` probe fails, internet probe passes | **do not** fail over to `.8.2`; it is the dead one (v1 does exactly this) |
| 3 | Pi-hole up, Cloudflare upstreams unreachable, Unbound fine | Internet names resolve via `.8.2`; mostly invisible | No | No | nothing |
| 4 | Unbound `.8.2` down and Pi-hole also down | All DNS fails | n/a | Yes | nothing to switch to; fix Unbound |
| 5 | TrueNAS `.8.8` down entirely | Nothing answers on `.8.8` | **Yes** | Yes | fail over to `.8.2` |
| 6 | Pi-hole answering `SERVFAIL` (broken DB/upstream) | Lookups fail but the server replies | No | **Not with v1** (`dig` rc 0) | fail over to `.8.2` |
| 7 | Workstation network down | Nothing works | n/a | n/a | not this tool's job |

**Accepted assumption (stated by the operator, 2026-12-01):** Unbound is
co-resident with the default gateway, so "Unbound down while the WAN gateway is
up" is not an expected state, and clients are blind by design when Unbound is
down — the fallback is not meant to rescue that case. That is what makes a
`.lan` probe acceptable. The residual is case 2: if Unbound does die, v1 moves a
host from a Pi-hole that can still resolve the internet (via Cloudflare) to an
address that resolves nothing, i.e. the failover makes that outage worse. Low
likelihood, wrong direction; a Pi-hole-local probe name removes it.

Case 2 is why the *choice of probe name* matters and why the shipped probe
(`freya.lan.bastionestate.com`, a name Pi-hole does not hold locally and forwards
to Unbound) conflates two failures: it reports "Pi-hole down" when the authority
is down, and then switches the host to the authority that is already broken. See
`KNOWN-ISSUES.md` 4.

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

**ADR-003 — Edge-triggered state, two states only.**
Avoids rewriting config 2,880 times a day. `STATE_FILE` records the last
decision so only transitions are applied and logged.
*Implementer's note:* edge-triggering alone is fragile — DHCP renewals, Network
Manager reapplying its profile, or a reboot can silently restore the "wrong"
server while the state file still says otherwise. A v2 should reconcile toward
the desired state on every tick and use the state file only for transition
logging (see `KNOWN-ISSUES.md` 5 and `DEPLOYMENT.md` §0).

**ADR-004 — Dual advertisement from DHCP; deterministic switch on the host.**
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

**Revised again 2026-12-01 13:00, after measurement.** With the order corrected
to `.8.8,192.168.8.2` on both hosts, Alexandria used `.8.8` (filtered) but
Theophinia kept using `.8.2` (unfiltered) — and stayed there after
`resolvectl flush-caches` and fresh queries. Same DHCP data, different choice.
`8.8` is also ~58 ms/uncached query vs ~10 ms for `.8.2` (Pi-hole adds a hop to
Unbound), which makes the unfiltered server the more attractive one to a resolver
that tracks latency. Conclusion: **dual advertisement cannot guarantee
filtering.** A single advertised server is the deterministic design, and the
fallback belongs to this unit. That is the recommended end state, with the
prerequisite that the unit is actually deployed and reconciles every run
(ADR-003) — otherwise a single server means a hard outage instead of a silent
bypass. Non-Linux clients then have no fallback; accepted given Pi-hole's
uptime (NAS up 77 days, container `restart: always`).

**ADR-005 — Apply per link, not globally.**
Because link DNS from DHCP takes precedence over global `DNS=`, the working
mechanism is `resolvectl dns <iface> <server>` (runtime, immediate, no file
edit, no `systemd-resolved` restart) or a NetworkManager `ipv4.dns` +
`ipv4.ignore-auto-dns=yes` setting (persistent). The shipped v1 edits
`/etc/systemd/resolved.conf`, which cannot win on these hosts. `resolvectl` is
preferred for the switch because it does not disturb connections or the cache
beyond an explicit `resolvectl flush-caches`.

**ADR-006 — No third fallback by default.**
If Pi-hole and Unbound are both down, the host keeps whatever it had and fails
loudly. Adding `1.1.1.1` would keep the internet working but silently bypass
both the filter and local authority, and would mask exactly the incident an
operator needs to see. Available as an explicit opt-in.

**ADR-007 — 30 s timer, oneshot service.**
A timer rather than a daemon: no long-running process, survives upgrades,
logs to the journal, trivial to disable. Same-unit execution serialises runs, so
overlapping probes are not a concern (manual runs are — see `KNOWN-ISSUES.md` 7).

## 5. What v2 needs to change (summary)

| Area | v1 | Required |
|---|---|---|
| Target of the switch | `sed` on global `DNS=` in `resolved.conf` | `resolvectl dns <iface> <server>` on the default-route link |
| Decision | edge-triggered only | level-triggered reconcile + state file for logging |
| Probe | `dig` exit code, name resolved via Unbound | validated answer for a name Pi-hole answers itself |
| Interface | hard-coded assumptions | resolve the default-route interface per run |
| State | `/var/run` (tmpfs) | `/var/lib/dns-failover/state` |
| Failure modes | none | `--dry-run`, `--check`, `flock`, post-switch verification, optional alert |

The interface names, per host, are:

| Host | IP | Interface |
|---|---|---|
| Alexandria | 192.168.8.205 | `enp7s0` |
| Theophinia | 192.168.8.215 | `enp34s0` |
| Jacinda | 192.168.8.155 | `enp6s0` |
| Ferrias | 192.168.8.100 | `enp0s31f6` |

(Interfaces from `agent_resources` host records, verified 2026-12-01; a v2
should not depend on this table — it should ask the routing table.)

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
| DHCP | Kea on OPNsense 26.1.11, two subnets: `192.168.8.0/24` (id 1, pool `.12-.240`, lease 4000 s) and `192.168.2.0/24` (id 2). DNS option is per subnet in `option_data.domain_name_servers`; autocollect is now **off** on the LAN subnet, value `192.168.8.2,192.168.8.8` as of 2026-12-01 12:35 AEDT (unfiltered first — see ADR-004). Two switch reservations (`es208gp-bedroom` `.127`, `es208gp-garage` `.108`) pin their own `.8.2`. |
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
