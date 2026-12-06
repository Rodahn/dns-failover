---
title: "DEPLOYMENT — install, verify, roll back"
project: dns-failover
type: spec
status: draft
created: 2026-12-01
updated: 2026-12-01
author: [opencode]
source: ai-agent
original_path: "docs/DEPLOYMENT.md"
needs_review: true
---

# DEPLOYMENT — install, verify, roll back

Target hosts: the four Ubuntu 26.04 workstations. Verified 2026-12-01 unless
marked **unverified**.

---

## 0. Read this first

The repo now ships **v2** (`dns-failover-check.sh`): it sets the *link* resolver
with `resolvectl`, validates answers, reconciles every run, and never edits
`resolved.conf` or restarts `systemd-resolved`. The v1 approach (the `sed`
routine quoted in `PROVENANCE.md`) cannot work on these hosts — see
`KNOWN-ISSUES.md` 1–2. Track A, which worked around it with
`ipv4.ignore-auto-dns`, is obsolete and removed.

The policy is two-part and both parts matter:

1. **DHCP advertises `192.168.8.2` only** — the always-working, unfiltered floor.
2. **This unit promotes each host to `192.168.8.8`** while that resolver answers,
   and demotes it back when it does not.

So the failure mode of a missing or broken unit is *unfiltered*, never *no DNS*.
That is why the DHCP change (§2) comes before installation but is not urgent on
its own.

Changes here touch LAN-wide DHCP or a host's resolver: Tier 2. Take a checkpoint,
apply, verify, and record the result.

## 1. Prerequisites and access

| Host | Address | Interface | SSH user | Key | sudo |
|---|---|---|---|---|---|
| Alexandria | 192.168.8.205 | `enp7s0` | `cat` (local) | n/a | `cat` NOPASSWD; `opencode-agent` exists |
| Theophinia | 192.168.8.215 | `enp34s0` | `janet` | `/home/cat/.ssh/cat` from Alexandria | `janet` is **prompted** |
| Jacinda | 192.168.8.155 | `enp6s0` | `janet` | same key | `janet` NOPASSWD |
| Ferrias | 192.168.8.100 | `enp0s31f6` | `cat` | same key | `cat` is **prompted** |

* `dig` must exist (`bind9-dnsutils`): `command -v dig`.
* Jacinda and Ferrias auto-suspend; wake them first (skill `wake-on-lan`, hosts
  `jacinda` / `ferrias`), expect ~30 s.
* Installation is safe over SSH: v2 never reconfigures the link, so the session
  is not at risk.

## 2. DHCP baseline on OPNsense (Tier 2 — whole LAN)

Goal: the LAN subnet advertises **`192.168.8.2` only**. Currently it advertises
`192.168.8.8,192.168.8.2`, which is what we are undoing (ADR-004 explains why
dual advertisement does not work in practice).

GUI: **Services → Kea DHCP → Kea DHCPv4 → Subnets** → edit `192.168.8.0/24`:

1. **DHCP option data** → *Auto collect option data* must stay **unticked**
   (otherwise OPNsense overwrites DNS with the interface address on every Apply).
2. **DNS servers** → remove both tokens, add `192.168.8.2` only.
3. **Routers (gateway)** → `192.168.8.2` — **required**; empty means clients get
   no default gateway.
4. Leave Domain name / Domain search / NTP as they are.
5. Save, then **Apply**.

CLI equivalent (root, after a config backup):

```sh
configctl template reload OPNsense/Kea && configctl kea restart
```

Verify on the router:

```sh
grep domain_name_servers /conf/config.xml                      # want: 192.168.8.2 for the LAN subnet
grep -A2 domain-name-servers /usr/local/etc/kea/kea-dhcp4.conf # want: "data": "192.168.8.2"
pluginctl -s kea-dhcp status
```

Two reservations pin their own DNS and are unaffected: `es208gp-bedroom`
(192.168.8.127) and `es208gp-garage` (192.168.8.108). Managed switches; leave
them on `.8.2`.

Clients adopt this at T1/T2 of their lease (`valid-lifetime` 4000 s → up to
~33 min) or immediately with `sudo nmcli con up <profile>`.

## 3. Install on a host

```sh
# from a checkout of this repo on the host
sudo install -m 0755 dns-failover-check.sh /usr/local/bin/dns-failover-check.sh
sudo install -m 0644 dns-failover.service dns-failover.timer /etc/systemd/system/
sudo install -m 0644 dns-failover.conf.example /etc/dns-failover.conf   # optional; defaults match
sudo systemctl daemon-reload
sudo systemctl enable --now dns-failover.timer

# exercise it before trusting it
sudo /usr/local/bin/dns-failover-check.sh --check      # probes, changes nothing
sudo /usr/local/bin/dns-failover-check.sh --dry-run    # shows the decision
sudo systemctl start dns-failover.service              # apply once now
journalctl -u dns-failover -n 20 --no-pager
```

Expected first run on a healthy host: `switched enp7s0 from 192.168.8.2 to
192.168.8.8 (probe freya.lan.bastionestate.com answered)`.

The unit runs as root, needs no extra privileges beyond `resolvectl`, and stores
state in `/var/lib/dns-failover/state` (`StateDirectory=` in the unit).

## 4. Verification checklist

```sh
systemctl is-enabled dns-failover.timer        # enabled
systemctl list-timers dns-failover.timer       # NEXT <= 30 s, LAST exit 0
cat /var/lib/dns-failover/state                # 192.168.8.8
resolvectl dns <iface>                         # exactly one server: 192.168.8.8
dig doubleclick.net +short                     # 0.0.0.0  (filtered)
dig google.com +short                          # an address
sudo /usr/local/bin/dns-failover-check.sh --check   # "best reachable candidate: 192.168.8.8"
```

Transition test — do it once per host, in a window, with the container:

```sh
ssh -i /home/cat/.ssh/cat -p 49000 root@192.168.8.8 'docker stop pihole'
sleep 40
resolvectl dns <iface>        # 192.168.8.2
journalctl -u dns-failover -n 5 --no-pager
ssh -i /home/cat/.ssh/cat -p 49000 root@192.168.8.8 'docker start pihole'
sleep 40
resolvectl dns <iface>        # back to 192.168.8.8
```

Impact during the test: the LAN loses filtering for the duration; clients on the
`.8.2` floor are unaffected, and hosts running this unit are demoted within
~32 s. Nobody loses DNS. Do not extend the window.

No-LAN-impact alternative: run `--check` with a scratch config whose first
candidate is unroutable (`OPERATIONS.md` §3).

## 5. Uninstall / roll back

```sh
sudo systemctl disable --now dns-failover.timer
sudo rm -f /etc/systemd/system/dns-failover.service \
           /etc/systemd/system/dns-failover.timer \
           /usr/local/bin/dns-failover-check.sh \
           /etc/dns-failover.conf
sudo rm -rf /var/lib/dns-failover
sudo systemctl daemon-reload && sudo systemctl reset-failed
sudo resolvectl dns <iface> 192.168.8.2     # back to the DHCP floor, unfiltered
```

Nothing else is left behind: v2 creates no drop-ins, edits no config files and
does not touch `systemd-resolved`'s own configuration.

## 6. Post-reinstall checklist

1. `command -v dig` — install `bind9-dnsutils` if missing.
2. `/usr/local/bin/dns-failover-check.sh` present and matches the repo copy
   (`sha256sum`).
3. `/etc/systemd/system/dns-failover.{service,timer}` present.
4. `systemctl is-enabled dns-failover.timer` → `enabled`; `list-timers` shows a
   next run.
5. `sudo dns-failover-check.sh --dry-run` prints a sensible decision.
6. Verification checklist (§4) passes.
7. Update `agent_resources/data/hosts/host-<name>.yaml` with the date and result,
   and the status table in `README.md`.

## 7. Fleet pass

Waking and installing all four is the whole job; there is no per-host tuning.
Interfaces are discovered from the routing table, so the only per-host input is
the SSH user and whether sudo prompts.

```sh
for t in janet@192.168.8.215 janet@192.168.8.155 cat@192.168.8.100; do
  echo "== $t"
  ssh -i /home/cat/.ssh/cat "$t" 'sudo -n true 2>/dev/null && echo "sudo ok (nopasswd)" || echo "sudo prompts — needs a human"'
done
```

## 8. What this does not do

* No alerting on transitions (open issue 13) — check the journal or add a
  `notify` hook.
* No filtering for clients without the unit (phones, cameras, TVs). They keep the
  DHCP floor; they are heading to their own VLANs.
* No handling of other subnets/VLANs. Each VLAN's DHCP scope needs its own
  decision, and any hosts there need their own copy of this unit.
