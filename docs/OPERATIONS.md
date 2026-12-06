---
title: "OPERATIONS — runbook"
project: dns-failover
type: spec
status: draft
created: 2026-12-01
updated: 2026-12-01
author: [opencode]
source: ai-agent
original_path: "docs/OPERATIONS.md"
needs_review: true
---

# OPERATIONS — runbook

Day-to-day operation of the dns-failover unit on the four Ubuntu 26.04
workstations. Commands are read-only unless marked **(Tier 2)** — those change
state, need a checkpoint, and must be confirmed.

---

## 1. Is it working?

### On one host

```sh
systemctl is-enabled dns-failover.timer        # enabled
systemctl list-timers dns-failover.timer       # NEXT <= 30s, LAST exit 0
journalctl -u dns-failover -n 30 --no-pager    # transitions only, no errors
cat /var/lib/dns-failover/state                # 192.168.8.8 (last decision)
resolvectl dns <iface>                         # exactly one server
dig doubleclick.net +short                     # 0.0.0.0 == filtered
sudo /usr/local/bin/dns-failover-check.sh --check
```

Interpretation:

| Observation | Meaning |
|---|---|
| state `192.168.8.8`, link DNS `.8.8` only, `0.0.0.0` | healthy and filtered |
| state `192.168.8.2`, link DNS `.8.2` | demoted: Pi-hole did not answer; check it |
| link DNS has **two** servers | the unit has not run since DHCP set them (not installed / timer stopped / just renewed) |
| pull: link DNS `.8.2` and Pi-hole answers `--check` fine | the unit is not running; start/enable the timer |
| `--check` exits 2 | no candidate answered: Pi-hole *and* Unbound are down, or this host has no route |
| state file absent, timer `not-found` | not installed on this host |

`--check` never changes anything; `--dry-run` also prints the action it *would*
take. Use them before and after any maintenance.

### Fleet-wide (from Alexandria)

```sh
for t in cat@192.168.8.205 janet@192.168.8.215 janet@192.168.8.155 cat@192.168.8.100; do
  echo "== $t"
  ssh -i /home/cat/.ssh/cat -o BatchMode=yes -o ConnectTimeout=5 "$t" '
    printf "host=%s\n" "$(hostname)"
    printf "timer=%s\n" "$(systemctl is-enabled dns-failover.timer 2>&1)"
    printf "state=%s\n" "$(cat /var/lib/dns-failover/state 2>/dev/null || echo none)"
    resolvectl dns 2>/dev/null | grep -v ": *$" | sed "s/^/  /"
    printf "filter=%s\n" "$(dig +short doubleclick.net | head -1)"
  ' || echo "  unreachable (asleep? wake it first)"
done
```

Jacinda and Ferrias auto-suspend: wake them first (`wake-on-lan` skill, hosts
`jacinda`, `ferrias`), expect ~30–35 s. On Alexandria prefer the local commands
over the SSH hop — loopback SSH as `cat` is not guaranteed to be authorised.
Record results in `agent_resources/data/hosts/host-<name>.yaml` and the status
table in `README.md`.

## 2. Router side: what DHCP says, and leases

```sh
# the stored option (what the GUI edits)
ssh -i /home/cat/.ssh/cat root@192.168.8.2 \
  "sh -c 'grep domain_name_servers /conf/config.xml'"

# the generated Kea config (what is actually served)
ssh -i /home/cat/.ssh/cat root@192.168.8.2 \
  "sh -c 'grep -A2 domain-name-servers /usr/local/etc/kea/kea-dhcp4.conf | head'"

# lease and server state via the Kea control agent (no auth, LAN only)
curl -s -m 5 -X POST -H 'Content-Type: application/json' \
  -d '{"command":"lease4-get","service":["dhcp4"],"arguments":{"ip-address":"192.168.8.205"}}' \
  http://192.168.8.2:8050/
curl -s -m 5 -X POST -H 'Content-Type: application/json' \
  -d '{"command":"status-get","service":["dhcp4"]}' http://192.168.8.2:8050/
```

The control agent is a **diagnostic and lease API, not a config path**: OPNsense
regenerates `kea-dhcp4.conf` from `config.xml` on every Apply, so anything set
there evaporates. Full record: `agent_resources/data/services/svc-kea-ctrl-agent.yaml`.

What the LAN advertises should be **one** server, `192.168.8.2`. Two servers was
tried and abandoned: resolvers pick one and keep it, so which one a host uses is
not predictable (see ADR-004).

## 3. What normal looks like

* Pi-hole on TrueNAS answers on `192.168.8.8:53`; the container is
  `restart: always` and the NAS has been up for months.
* DHCP hands out `.8.2`; every workstation with this unit is promoted to `.8.8`
  and blocks ads (`doubleclick.net` → `0.0.0.0`).
* The journal is silent apart from transition lines. A transition means
  something actually broke or recovered — read it, do not ignore it.
* A host *without* the unit is simply unfiltered. That is a supported state.

## 4. Testing a failover safely

### A. Decision-only, no system change (always safe)

```sh
sudo /usr/local/bin/dns-failover-check.sh --check      # what would be chosen
sudo /usr/local/bin/dns-failover-check.sh --dry-run    # + the action
```

To exercise the chain (dead first candidate, no LAN impact), point the script at
a scratch config:

```sh
cat > /tmp/df-test.conf <<'EOF'
CANDIDATES=(
    "192.0.2.1|freya.lan.bastionestate.com|192.168.8.8"
    "192.168.8.2|freya.lan.bastionestate.com|192.168.8.8"
)
EOF
sudo DNS_FAILOVER_CONF=/tmp/df-test.conf /usr/local/bin/dns-failover-check.sh --check
# expect: "best reachable candidate: 192.168.8.2"; nothing is changed
rm -f /tmp/df-test.conf
```

`192.0.2.1` is TEST-NET-1 and never answers. Replacing the expected answer with
a wrong address proves the probe validates content rather than accepting any
reply.

### B. Host-local outage simulation (Tier 2, self-reverting)

Block *this host's* DNS traffic to Pi-hole for one interval. Needs `ufw` active
(`sudo ufw status`); otherwise skip to C.

```sh
sudo ufw deny out to 192.168.8.8 port 53 proto udp
sudo ufw deny out to 192.168.8.8 port 53 proto tcp
sleep 40
resolvectl dns <iface>          # expect 192.168.8.2
sudo ufw delete deny out to 192.168.8.8 port 53 proto udp
sudo ufw delete deny out to 192.168.8.8 port 53 proto tcp
sleep 40
resolvectl dns <iface>          # expect 192.168.8.8
```

### C. Real outage (Tier 2, whole LAN — maintenance window only)

```sh
ssh -i /home/cat/.ssh/cat -p 49000 root@192.168.8.8 'docker stop pihole'
sleep 40      # expect "switched ... to 192.168.8.2" and link DNS .8.2
ssh -i /home/cat/.ssh/cat -p 49000 root@192.168.8.8 'docker start pihole'
sleep 40      # expect "switched ... to 192.168.8.8"
```

Impact: filtering is lost LAN-wide for the duration. Clients on the `.8.2` floor
are unaffected; hosts with this unit are demoted within ~32 s; nobody loses DNS.

### Do not

* stop the TrueNAS host or its network to test failover;
* change the DHCP option to include `.8.8` "as a backup" — that reintroduces the
  drift problem ADR-004 documents;
* edit `/etc/resolv.conf` (it is the `systemd-resolved` stub);
* delete leases expecting clients to pick up new DNS — a client adopts DNS only
  at renewal or `nmcli con up`.

## 5. Incident matrix

| Symptom | Most likely | Check | Action |
|---|---|---|---|
| Ads reappear on one host | that host's unit demoted, or is not installed | `resolvectl dns`, state file, `--check` | if `--check` sees `.8.8`, the timer is not running — start/enable it. If it exits 2, see the next row |
| `--check` exits 2 on every host | Pi-hole and/or Unbound down | `dig @192.168.8.8`, `dig @192.168.8.2` | container or router incident; the unit correctly changes nothing |
| `dig @192.168.8.8` → connection refused | `pihole` container stopped | `docker ps` on TrueNAS | `docker start pihole` (Tier 2); hosts recover within ~32 s |
| `dig @192.168.8.8` → `SERVFAIL`, container up | Pi-hole upstream/DB broken | `docker logs pihole`, UI `:20720` | restart the container; v2 demotes because the answer is invalid |
| `*.lan` names fail, internet works | Unbound `.8.2` down, or Pi-hole's zone forward broken | `dig @192.168.8.2 <lan-name>` | fix Unbound on OPNsense (Tier 2). Hosts stay on `.8.8` and keep resolving the internet — do not "fail over" to `.8.2` |
| All DNS dead on all hosts | both resolvers down, or the gateway is gone | ping `.8.8`, `.8.2`, gateway | OPNsense/TrueNAS incident; temporary last resort on a host: `resolvectl dns <iface> 1.1.1.1`, record it, revert |
| Host has no DNS after reboot | link came up before the timer, or timer disabled | `resolvectl dns`, `systemctl list-timers` | wait ≤30 s; if the timer is disabled, enable it |
| Journal shows flapping every 30 s | probe marginal (packet loss) or Pi-hole restarting | `journalctl -f -u dns-failover`, `dig @192.168.8.8` timing | stop the timer, fix the cause, re-enable (Tier 2) |
| Link has **two** servers | DHCP still advertises both, or the unit has not run | `resolvectl dns`, Kea config | apply the DHCP baseline (DEPLOYMENT §2), then force a run |

## 6. Emergency one-liners

```sh
IF=$(ip -4 route get 192.168.8.8 | sed -n 's/.* dev \([^ ]*\).*/\1/p')

# force the floor (unfiltered but working) right now
sudo resolvectl dns "$IF" 192.168.8.2 && sudo resolvectl flush-caches

# force filtering back
sudo resolvectl dns "$IF" 192.168.8.8 && sudo resolvectl flush-caches
```

**The timer will undo either one within 30 s** if the unit is running and the
network state disagrees with your choice — that is the reconcile design working.
To make a manual override stick, stop the timer first and remember to restart it.

## 7. After an incident

1. `journalctl -u dns-failover --since "<window>"`; save the transition lines.
2. Note the state file and the actual link DNS; disagreement means the unit is
   not running or cannot apply (exit 3 in the journal).
3. If Pi-hole needed a manual restart, find out why (`docker logs pihole`,
   `docker inspect pihole --format '{{.State.OOMKilled}}'`, TrueNAS app events).
4. Update `agent_resources` (host or service record, `last_verified`).
5. If the incident exposed a design gap, add it to `docs/KNOWN-ISSUES.md` rather
   than fixing it silently in a shell session.
