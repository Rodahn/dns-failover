# DEPLOYMENT — restore, install, roll back

Target hosts: the four Ubuntu 26.04 workstations.
All facts verified 2026-12-01 unless marked **unverified**.

---

## 0. Read this before installing

The shipped v1 script does **not** work on the current baseline, and installing
it as-is produces a unit that looks healthy while changing nothing
(`KNOWN-ISSUES.md` 1–2). Two paths:

| Track | What it is | Code changes | Outcome |
|---|---|---|---|
| **A — minimal restore (v1, no code change)** | Remove DNS from the DHCP link so the global `DNS=` line becomes authoritative, then install the existing unit | none | Behaviour as originally designed, with the v1 weaknesses (SERVFAIL blind, probe conflates Unbound, cache flush on each switch) |
| **B — v2 (recommended)** | Script switches the *link* server with `resolvectl`, validates answers, reconciles every run | script rewrite | Deterministic failover, no file edits, no `resolved` restart; survives DHCP renewals |

Track A is the fastest way to get filtering back on all four desktops today.
Track B is the correct long-term fix but must be implemented and reviewed first
— it is **not in this repo yet**; do not improvise an installer for it.

Both tracks require a baseline decision (§2). Track A additionally makes the
host dependent on the timer: with no link DNS, a stopped unit plus a dead
Pi-hole means no DNS at all. Say so out loud before choosing it.

Note that §2a (DHCP → `.8.8`) is worth doing **on its own**, independently of
either track: it is the only change that restores filtering for clients that
cannot run this tool, and it costs one subnet edit on the router.

**Checkpoint first (Tier 2):** every change below touches DNS resolution on a
remote host. Before starting, from Alexandria:

```sh
# snapshot the config you are about to change (per host)
sudo cp -a /etc/systemd/resolved.conf /etc/systemd/resolved.conf.bak-$(date +%F)
nmcli con show <profile> > /tmp/nmcli-<host>-$(date +%F).txt
resolvectl status > /tmp/resolvectl-<host>-$(date +%F).txt
```

Do DNS work over **IP addresses**, never hostnames: if you break resolution you
still want your SSH session back.

## 1. Prerequisites and access

| Host | Address | Interface | SSH user | Key | sudo |
|---|---|---|---|---|---|
| Alexandria | 192.168.8.205 | `enp7s0` | `cat` (local) | n/a | `cat` NOPASSWD; `opencode-agent` exists |
| Theophinia | 192.168.8.215 | `enp34s0` | `janet` | `/home/cat/.ssh/cat` from Alexandria | `janet` is **prompted** |
| Jacinda | 192.168.8.155 | `enp6s0` | `janet` | same key | `janet` NOPASSWD |
| Ferrias | 192.168.8.100 | `enp0s31f6` | `cat` | same key | `cat` is **prompted** |

* Jacinda and Ferrias auto-suspend; wake them first (skill `wake-on-lan`, hosts
  `jacinda` / `ferrias`) and expect ~30 s.
* Interfaces are DHCP via NetworkManager; the active profile is named
  `netplan-<iface>`. Confirm with `nmcli -t -f NAME,DEVICE con show --active`.
* `dig` must exist (`bind9-dnsutils`). Check with `command -v dig`; on a missing
  package: `sudo apt-get install -y bind9-dnsutils`.

## 2. Choose the DNS baseline (Tier 2 — changes the whole LAN)

Since 2026-12-01 12:55 Kea advertises `192.168.8.8,192.168.8.2` on
`192.168.8.0/24` (autocollect off). That is option 2b below, and it has been
measured to be **not deterministic**: see the note at the end of 2b.

Options, in order of preference for a deterministic result:

**2a — Kea advertises `192.168.8.8` only (recommended).**

There is **no global DNS field** in OPNsense's Kea plugin: option data is stored
per subnet, and the LAN subnet has *Auto collect option data* ticked. That is why
the DNS field is greyed out and why it always reads `192.168.8.2` — on every
Apply, `KeaDhcpv4::setNodes()` overwrites `routers`, `domain-name-servers` and
`ntp-servers` with the interface address whenever autocollect is on.

GUI: **Services → Kea DHCP → Kea DHCPv4 → Subnets** tab → edit the
`192.168.8.0/24` row:

1. **DHCP option data** → untick **Auto collect option data** (the Routers /
   DNS / NTP fields become editable).
2. **DNS servers** → `192.168.8.8` (type it and press Enter; it is a token
   field, `allownew` is on). **Order is preserved** — see the caveat below.
3. **Routers (gateway)** → `192.168.8.2` — **required**. With autocollect off,
   an empty routers field means clients get **no default gateway**.
4. **NTP servers** → `192.168.8.2` (autocollect was supplying it).
5. Leave **Domain name** (`lan.bastionestate.com`) and **Domain search**
   (`lan,lan.bastionestate.com`) as they are.
6. Save, then **Apply** at the top of the page.

CLI equivalent (root, Tier 2, after a config backup):

```sh
configctl template reload OPNsense/Kea && configctl kea restart
```

Verify on the router:

```sh
grep -A3 domain-name-servers /usr/local/etc/kea/kea-dhcp4.conf   # 192.168.8.8 for 192.168.8.0/24
configctl -s kea-dhcp status                                     # or: pluginctl -s kea-dhcp status
```

Two reservations carry their **own** option data and will keep `.8.2` regardless
of the subnet: `es208gp-bedroom` (192.168.8.127) and `es208gp-garage`
(192.168.8.108). They are managed switches; leaving them on `.8.2` is harmless,
but if you want them to follow the subnet, clear *DNS servers* in their
reservation (Kea → Kea DHCPv4 → Reservations) rather than duplicating the value.

**Order matters, and the token field appends rather than prepends.** The value is
stored as a comma-separated list in insertion order and copied verbatim into
`kea-dhcp4.conf`. Adding `.8.8` to a field that already held `.8.2` produces
`192.168.8.2,192.168.8.8` — the **unfiltered** server first, which is what
happened on 2026-12-01. To put the filter first, remove both tokens (the `×` on
each) and add them in the wanted order, then confirm:

```sh
grep domain_name_servers /conf/config.xml   # want: 192.168.8.8,192.168.8.2
```

Verified client behaviour with the wrong order (Alexandria, after
`nmcli con up`): `Current DNS Server: 192.168.8.2`,
`DNS Servers: 192.168.8.2 192.168.8.8`, and `doubleclick.net` resolved to a real
address. `systemd-resolved` takes the first entry as its current server.

Clients adopt it on their next DISCOVER, or at T1/T2 of the current lease —
`valid-lifetime` is 4000 s, so up to ~33 min on a plain renewal. To force it on
a desktop: `sudo nmcli con up <profile>` (brief re-DHCP).

Caveat: with autocollect off, a future change to the router's LAN address no
longer propagates into DHCP option data; update that subnet by hand.

Effect: with a *single* `.8.8`, filtering returns fleet-wide (phones, TVs,
consoles included) **without touching the workstations**, and the failover unit
(not the DHCP list) becomes the only fallback. It does not by itself restore
failover — the unit still cannot switch a DHCP-supplied link server (issue 2),
so Track B (or Track A's per-host `ignore-auto-dns`) is still needed for that.

**2b — Kea advertises both, filtered first (`.8.8, .8.2`) — chosen 2026-12-01.**
Currently stored the other way round (`.8.2, .8.8`), so this is the state to fix,
not to keep. What dual advertisement actually means to clients:

* there is **no health check**: the client asks the first server and only tries
  the second after that query has timed out or been refused;
* `systemd-resolved` treats `SERVFAIL` as a completed transaction, so a
  half-broken Pi-hole is still "alive" and is not skipped;
* each failure costs a full client timeout (seconds) on the query that hits it;
* preference is by list order, so whichever server is first is what the LAN
  actually uses.

It is a reasonable belt-and-braces for clients that cannot run this tool, but it
is *not* the deterministic failover this project exists for: with the filter
first, a dead Pi-hole means every lookup stalls before falling through, and the
unit is still what makes the switch clean (Track B).

**Measured, 2026-12-01 13:00** — order corrected to `.8.8,192.168.8.2` on both
hosts and DNS renewed:

| Host | `Current DNS Server` | `dig doubleclick.net` |
|---|---|---|
| Alexandria | `192.168.8.8` | `0.0.0.0` (filtered) |
| Theophinia | `192.168.8.2` | real address (unfiltered), unchanged after `resolvectl flush-caches` |

Same DHCP data, different result, and it persists. Uncached query cost measured
on Theophinia: ~58 ms via `.8.8` vs ~10 ms via `.8.2` (Pi-hole forwards to
Unbound, so it is inherently slower) — a resolver that tracks latency has a
reason to prefer the unfiltered server. **Do not rely on dual advertisement for
filtering.** Prefer a single `.8.8` (2a) once the unit is deployed; keep 2b only
if native fallback for non-Linux clients matters more than host-dependent
filtering.

**2c — leave the unfiltered server only (`192.168.8.2`).** No filtering anywhere;
this project is then pointless. Listed so the option is visible, not recommended.

Track A works with 2a/2b plus a per-host change (§3). Track B is designed for 2a.

## 3. Track A — minimal restore of v1 (no code change)

Per host, as root, in this order.

```sh
# 0. Set the interface for this host (see the table in §1).
IF=enp7s0
PROFILE=$(nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$IF" '$2==d{print $1}')

# 1. Take DNS away from the DHCP link so the global DNS= is authoritative.
sudo nmcli con mod "$PROFILE" ipv4.ignore-auto-dns yes
sudo nmcli con mod "$PROFILE" ipv4.dns ""
sudo nmcli device reapply "$IF"        # prefer this; 'con up' also works but re-DHCPs

# 2. Give systemd-resolved a global server. Drop-in, not a file edit.
sudo mkdir -p /etc/systemd/resolved.conf.d
printf '[Resolve]\nDNS=192.168.8.8\n' | sudo tee /etc/systemd/resolved.conf.d/10-dns-failover.conf
sudo systemctl restart systemd-resolved

# 3. Confirm the global server is in use and filtering is on.
resolvectl status | sed -n '1,12p'      # Global DNS Servers: 192.168.8.8
dig doubleclick.net +short             # 0.0.0.0
```

Only when step 3 passes, install the unit:

```sh
# from a checkout of this repo on the host
sudo install -m 0755 dns-failover-check.sh /usr/local/bin/dns-failover-check.sh
sudo install -m 0644 dns-failover.service dns-failover.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now dns-failover.timer
```

Why this works: with no link-scoped DNS servers, `systemd-resolved` falls back to
the global `[Resolve] DNS=` value, which is exactly the file v1 edits
(`KNOWN-ISSUES.md` 2). Nothing else in the path is changed.

Caveat to record in the handover: the host now has a **single** authoritative
resolver. If the timer is stopped and Pi-hole dies, the host has no DNS. Do not
disable the timer without restoring `ignore-auto-dns no` first.

### Remote-connection risk

`nmcli device reapply` and `systemctl restart systemd-resolved` do not touch
routing or SSH, so a dropped session is unlikely; `nmcli con up` re-DHCPs and
can blip. If the session dies, reconnect by IP.

## 4. Verification checklist

Run on each host; all must pass before declaring the host done.

```sh
systemctl is-enabled dns-failover.timer      # enabled
systemctl list-timers dns-failover.timer     # NEXT in <=30s
journalctl -u dns-failover -n 20 --no-pager  # no errors
cat /var/run/dns-failover.state              # up
resolvectl status | sed -n '1,12p'           # matches the chosen track
dig @192.168.8.8 freya.lan.bastionestate.com +short   # an address (Pi-hole path works)
dig doubleclick.net +short                   # 0.0.0.0  (filtering in effect)
dig google.com +short                        # an address (resolution works)
sudo systemctl stop dns-failover.timer       # (only in a maintenance window)
#   ... controlled failure test, see OPERATIONS.md §3 ...
sudo systemctl start dns-failover.timer
```

Then a transition test (Track A, in a window): stop the `pihole` container on
TrueNAS, wait ≤60 s, confirm `resolvectl status` shows `.8.2` and the journal
line *"Pi-hole DOWN"*, start the container, wait ≤60 s, confirm `.8.8` and
*"Pi-hole UP"*. See `OPERATIONS.md` §3 for the safe variants.

## 5. Uninstall / rollback

```sh
sudo systemctl disable --now dns-failover.timer
sudo rm -f /etc/systemd/system/dns-failover.service \
           /etc/systemd/system/dns-failover.timer \
           /usr/local/bin/dns-failover-check.sh \
           /var/run/dns-failover.state
sudo systemctl daemon-reload && sudo systemctl reset-failed

# put DNS back under DHCP control
IF=enp7s0    # this host's interface
PROFILE=$(nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$IF" '$2==d{print $1}')
sudo rm -f /etc/systemd/resolved.conf.d/10-dns-failover.conf
sudo nmcli con mod "$PROFILE" ipv4.ignore-auto-dns no
sudo systemctl restart systemd-resolved
resolvectl status | sed -n '1,12p'   # back to 192.168.8.2 from DHCP
```

## 6. Post-reinstall checklist (the thing that was missed)

After any OS reinstall or major upgrade of a workstation, in order:

1. `command -v dig` — install `bind9-dnsutils` if missing.
2. Baseline (§2) unchanged? `resolvectl status` — is DNS `.8.2` (unfiltered) or
   `.8.8` (filtered)?
3. `/usr/local/bin/dns-failover-check.sh` present and matches the repo copy
   (`sha256sum`).
4. `/etc/systemd/system/dns-failover.{service,timer}` present.
5. `systemctl is-enabled dns-failover.timer` → `enabled`; `list-timers` shows a
   next run.
6. Track A only: `ipv4.ignore-auto-dns yes`, drop-in present.
7. Verification checklist (§4) passes.
8. Update `agent_resources/data/hosts/host-<name>.yaml` notes with the date and
   result, and this repo's status table in `README.md`.

## 7. Track B — v2 (planned, not implemented)

Nothing here is installable yet. The required behaviour is specified in
`ARCHITECTURE.md` §5 and `KNOWN-ISSUES.md`. When it lands it should:

* probe a name Pi-hole answers itself and validate the address;
* read the default-route interface per run (`ip route show default`);
* apply with `resolvectl dns <iface> <server>` + `resolvectl flush-caches`;
* reconcile every tick, not only on transitions;
* keep state in `/var/lib/dns-failover/state` via `StateDirectory=`;
* support `--check` (probe only) and `--dry-run` (print the decision, change
  nothing), so an operator can test without touching DNS;
* exit non-zero when the intended change cannot be confirmed.

Do not hand-roll an installer for v2; it will be reviewed like any other change
to this repo (Tier 2, with a tested rollback).
