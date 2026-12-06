---
title: "KNOWN-ISSUES — defects in the shipped v1 script"
project: dns-failover
type: spec
status: draft
created: 2026-12-01
updated: 2026-12-01
author: [opencode]
source: ai-agent
original_path: "docs/KNOWN-ISSUES.md"
needs_review: true
---

# KNOWN-ISSUES — defects in the shipped v1 script

Everything here was tested on `host-alexandria`, Ubuntu 26.04.1, on 2026-12-01.
Severity is about *consequence*, not effort: **Critical** means the tool reports
success while doing nothing, or cannot work at all on the current baseline.

Line numbers refer to `dns-failover-check.sh` as committed.

**Status:** this list describes the **v1** script (2026-04). It is kept as the
record of why v2 exists — v1 is preserved verbatim in `PROVENANCE.md`. v2 fixes
issues 1, 2, 3, 5, 6, 7, 8, 9, 10, 11 and 12 (per-link target, answer
validation, reconcile, state path, locking, no `systemd-resolved` restart,
interface discovery). Still open in v2: 4 (the probe still depends on Unbound —
accepted by design, see `ARCHITECTURE.md` §3), 13 (no alerting), 14 (no version
stamp), 15 (informational).

---

## 1. Critical — `sed` silently matches nothing unless `DNS=` is uncommented

```sh
RESOLVED_CONF="/etc/systemd/resolved.conf"
sed -i "s/^DNS=.*/DNS=$FALLBACK/" "$RESOLVED_CONF"
```

Ubuntu ships `/etc/systemd/resolved.conf` with the line **commented**
(`#DNS=`). `^DNS=` does not match `#DNS=`, so the substitution is a no-op. The
script then restarts `systemd-resolved`, writes `down` to the state file, and
logs *"Pi-hole DOWN. Switched DNS to 192.168.8.2"* — a false success.

Verified: Alexandria's `/etc/systemd/resolved.conf` contains only `#DNS=` and
`/etc/systemd/resolved.conf.d/` is empty. Reproduced 2026-12-01 with the
scratch-copy method in `OPERATIONS.md` §3A: after the "down" branch ran, the
copy still contained **zero** `^DNS=` lines — the switch was a no-op while the
script reported a switch.

Consequence: after a fresh install, the unit installs cleanly, runs every 30 s,
and never changes DNS. Combined with issue 2, the tool can look healthy forever
while doing nothing.

Fix (either):
* uncomment `DNS=192.168.8.8` in the `[Resolve]` section, or
* add `/etc/systemd/resolved.conf.d/10-dns-failover.conf` with `[Resolve]` +
  `DNS=192.168.8.8` (preferred), and
* make the script fail loudly when the pattern does not match
  (`grep -q '^DNS=' before applying, else exit non-zero`).

## 2. Critical — a global `DNS=` change cannot beat per-link DHCP DNS

`resolved.conf(5)`, as installed on these hosts, says:

> Using `DNS=` configures global DNS servers and does not suppress link-specific
> configuration. Parallel requests will be sent to per-link DNS servers
> configured automatically by systemd-networkd.service(8), NetworkManager(8), or
> similar management services…

On a default Ubuntu 26.04 desktop the link gets its DNS from DHCP. Alexandria,
Theophinia, Jacinda and Ferrias are all DHCP clients of Kea, which advertises
`.8.8` and `.8.2` (per-subnet option data in `/usr/local/etc/kea/kea-dhcp4.conf`;
stored as `.8.2,192.168.8.8`, i.e. unfiltered first, as of 2026-12-01).
`resolvectl status` confirms link-scoped servers with `+DefaultRoute` and
`Current DNS Server: 192.168.8.2`.

Consequence: even with issue 1 fixed, the link's DHCP server wins for normal
queries; the global value is only a fallback when no link has a default-route
DNS server. The shipped mechanism therefore cannot switch DNS on a DHCP host.

Fix: apply the change **per link** (`resolvectl dns <iface> <server>`) or remove
link DNS from the equation altogether (`ipv4.ignore-auto-dns=yes` with
`ipv4.dns` empty, which makes the global `DNS=` authoritative). Both are
documented in `DEPLOYMENT.md` §2–§3.

## 3. High — the probe tests only the exit code, so `SERVFAIL` counts as healthy

```sh
if dig @"$PIHOLE" "$TEST_DOMAIN" +short +timeout=$TIMEOUT &>/dev/null; then
```

Measured `dig` exit codes on this LAN:

| Situation | `dig` rc | v1 verdict |
|---|---|---|
| Answer returned | 0 | up |
| `NXDOMAIN` | 0 | up |
| `SERVFAIL` (Pi-hole up, upstream/DB broken) | 0 | **up** — wrong |
| Connection refused (container stopped) | 9 | down |
| Timeout (no reply) | 9 | down |

`+short` output is discarded, so a reply with *no* address, or the wrong
address, is still "up". Fix: capture the answer and validate it
(`[ "$(dig +short …)" = "$EXPECTED_IP" ]`), never the exit status alone.

## 4. Medium — the probe name is resolved by the fallback server, not by Pi-hole

`TEST_DOMAIN="freya.lan.bastionestate.com"` is not in Pi-hole's local DNS
(`hosts/custom.list` has no entries); Pi-hole forwards the whole
`lan.bastionestate.com` zone to Unbound on `.8.2`
(`server=/lan.bastionestate.com/192.168.8.2`). The probe therefore measures
**Pi-hole + Unbound**, not Pi-hole.

Consequences:
* If Unbound is down but Pi-hole is fine (case 2 in the taxonomy), the probe
  reports "Pi-hole down" and switches the host to `.8.2` — the server that is
  already broken.
* If Pi-hole is down and Unbound is fine, the probe correctly reports down.
* A probe of a public name would instead pass via Pi-hole's Cloudflare upstreams
  while local names are broken.

Fix: give the probe a name Pi-hole answers *itself* — e.g. a local A record in
Pi-hole (`failover-probe.bastionestate.com → 192.168.8.8`) — and validate the
returned address. That isolates the Pi-hole service from both Unbound and
Cloudflare.

Severity is medium rather than high because of an explicit design stance
(2026-12-01): Unbound is co-resident with the WAN gateway, and clients are blind
by design if it dies, so "Unbound down while the gateway is up" is not an
expected state. The residual harm is confined to that unlikely case, where v1
would move a host off a Pi-hole that still reaches the internet and onto the
dead authority.

## 5. Medium — edge-triggered state can diverge from reality

The script acts only when `LAST_STATE != CURRENT_STATE`, where `LAST_STATE`
comes from `/var/run/dns-failover.state`. Anything that changes the resolver
behind its back — a NetworkManager reapply after DHCP renewal, a `netplan
apply`, a reboot, or a human — leaves the state file saying `down` while the
host is back on `.8.8` (or vice versa). The script then does nothing until the
*next* transition, so the wrong server can persist indefinitely.

Fix: reconcile every run — compute the desired server, read the actual link
server, act on the difference. Keep the state file only for logging transitions
(and for alert-once behaviour).

## 6. Medium — no verification that the switch worked

After `sed` + `systemctl restart`, the script logs success without checking that
`resolvectl dns` now reports the intended server or that a query resolves. Any
of issues 1, 2 or 5 therefore look like success in the journal.

Fix: read back the state (`resolvectl dns <iface>`) and perform one query through
the local stub; log failure loudly and exit non-zero so the unit is marked failed.

## 7. Low — up to 6 s per probe, not 2 s

`+timeout=$TIMEOUT` is set but `+tries` is not, so `dig` retries 3 times:
`+timeout=2` with the default `+tries=3` can block ~6 s on a dead server (measured
2.01 s for a single timeout with `+tries=1`, and **6.05 s** for the unmodified
script against an unroutable probe on 2026-12-01). With a 30 s timer this only
delays detection; it also means the unit can overlap its own interval on a slow
network (systemd serialises the same unit, so runs queue rather than race).

Fix: `+tries=1` (and keep the timeout deliberately short).

## 8. Low — state file in `/var/run` (tmpfs)

`/var/run` is `/run`, cleared on boot. The default `LAST_STATE="up"` then
force-applies the "up" branch on first run after boot, which is harmless because
the value it writes is the same, but the history of what happened before a
reboot is lost. Use `/var/lib/dns-failover/state` (and create the directory in
the unit via `StateDirectory=`).

## 9. Low — no locking

The unit is serialised by systemd, but a manual run (`sudo
/usr/local/bin/dns-failover-check.sh`) can race the timer: both can read
`up`, both apply, and the two `systemctl restart systemd-resolved` calls
interleave. Wrap the body in `flock -n /run/dns-failover.lock` (or
`flock /run/lock/dns-failover.lock`).

## 10. Low — restarting `systemd-resolved` is heavier than needed

`systemctl restart systemd-resolved` drops the whole DNS cache and briefly
interrupts in-flight lookups on every transition. `resolvectl dns` +
`resolvectl flush-caches` achieves the same with a much smaller blast radius.

## 11. Low — `Persistent=true` does nothing here

`Persistent=` only has meaning for calendar timers (`OnCalendar=`). With
`OnBootSec=`/`OnUnitActiveSec=` it is accepted and ignored. Harmless, but it
suggests a behaviour that does not exist.

## 12. Low — no awareness of which link is in use

The script edits a global file. The workstations are multi-homed in practice
(Alexandria has `enp7s0`, `wlp5s0`, `docker0`, `tailscale0`, `nordlynx`), and
the interface that carries the default route can change (Wi-Fi vs Ethernet,
VPN). A v2 must resolve the default-route interface per run
(`ip route show default`) and apply the change there.

## 13. Low — no alerting

Nothing tells anyone that the LAN has been unfiltered for hours; discovery is a
user noticing ads or a browser error. The `logger` line is the only signal.
Consider a journal-watching alert or a `notify` hook for transitions.

## 14. Info — the repo copy can drift from the installed copy

The unit executes `/usr/local/bin/dns-failover-check.sh`; the repo holds
`dns-failover-check.sh`. There is no installer, no version stamp and no checksum
check, so "the source of truth" is whatever is on the host. A v2 should carry a
version string and record the installed hash in the deployment checklist.

## 15. Info — Pi-hole publishes `67/udp`

The container maps `0.0.0.0:67->67/udp`. Kea on `.8.2` is the DHCP server for
this LAN. Pi-hole's own DHCP server must remain disabled; do not enable it to
"fix" a DHCP problem. This is informational for anyone debugging DNS/DHCP
confusion during an outage.

---

## Reproduction commands

```sh
# issue 1: does the pattern exist?
grep -n '^DNS=' /etc/systemd/resolved.conf; echo "rc=$?"

# issue 2: what actually answers?
resolvectl status | sed -n '1,12p'

# issue 3: exit-code semantics
dig @192.168.8.8 doesnotexist.invalid +short >/dev/null 2>&1; echo "nxdomain rc=$?"   # 0
dig @192.168.8.205 freya.lan.bastionestate.com +short >/dev/null 2>&1; echo "refused rc=$?"  # 9

# issue 4: who answers the probe name?
dig @192.168.8.8 freya.lan.bastionestate.com +short   # forwarded to Unbound
```
