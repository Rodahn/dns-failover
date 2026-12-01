# OPERATIONS — runbook

Day-to-day operation of the dns-failover unit on the four Ubuntu 26.04
workstations. Every command is safe to run read-only unless marked **(Tier 2)**
— those change state, need a checkpoint, and must be confirmed.

---

## 1. Is it working?

### On one host

```sh
systemctl is-enabled dns-failover.timer        # enabled
systemctl list-timers dns-failover.timer       # NEXT in <= 30s, LAST exit 0
journalctl -u dns-failover -n 30 --no-pager    # only transition lines, no errors
cat /run/dns-failover.state                    # up | down
resolvectl status | sed -n '1,12p'             # what the host really uses
dig doubleclick.net +short                     # 0.0.0.0 == filtered
dig @192.168.8.8 freya.lan.bastionestate.com +short   # Pi-hole path alive
```

Interpretation:

| Observation | Meaning |
|---|---|
| timer `enabled`, state `up`, global/link DNS `.8.8`, `0.0.0.0` | healthy, filtered |
| state `down`, DNS `.8.2`, real IP for `doubleclick.net` | failover engaged (Pi-hole was down; check it) |
| state `up` but DNS `.8.2` | **stale** — the switch was reverted behind the tool's back (DHCP renew, NM reapply, reboot). Known issue 5 |
| state `up`, DNS `.8.2`, journal silent | Track A not applied (issue 1/2) — the tool is a no-op |
| state file missing, timer `not-found` | not installed on this host |

### Fleet-wide (from Alexandria)

```sh
for t in cat@192.168.8.205 janet@192.168.8.215 janet@192.168.8.155 cat@192.168.8.100; do
  echo "== $t"
  ssh -i /home/cat/.ssh/cat -o BatchMode=yes -o ConnectTimeout=5 "$t" '
    printf "host=%s\n" "$(hostname)"
    printf "timer=%s\n" "$(systemctl is-enabled dns-failover.timer 2>&1)"
    printf "state=%s\n" "$(cat /run/dns-failover.state 2>/dev/null || echo none)"
    resolvectl status 2>/dev/null | grep -E "Current DNS Server|DNS Servers" | sed "s/^/  /"
  ' || echo "  unreachable (asleep? wake it first)"
done
```

Jacinda and Ferrias auto-suspend: wake them with the `wake-on-lan` skill (hosts
`jacinda`, `ferrias`) and expect ~30–35 s. On Alexandria, prefer the local
commands over the SSH hop (loopback SSH as `cat` is not guaranteed to be
authorised); otherwise the `|| echo unreachable` branch will report the machine
you are sitting on as down. Record the date and result in
`agent_resources/data/hosts/host-<name>.yaml` and in the status table in
`README.md`.

### Router side: what DHCP advertises, and who holds which lease

```sh
# the stored option (what the GUI edits)
ssh -i /home/cat/.ssh/cat root@192.168.8.2 \
  "sh -c 'grep domain_name_servers /conf/config.xml'"

# the generated Kea config (what is actually served)
ssh -i /home/cat/.ssh/cat root@192.168.8.2 \
  "sh -c 'grep -A2 domain-name-servers /usr/local/etc/kea/kea-dhcp4.conf | head'"

# live lease and server state via the Kea control agent (no auth, LAN only)
curl -s -m 5 -X POST -H 'Content-Type: application/json' \
  -d '{"command":"lease4-get","service":["dhcp4"],"arguments":{"ip-address":"192.168.8.205"}}' \
  http://192.168.8.2:8050/
curl -s -m 5 -X POST -H 'Content-Type: application/json' \
  -d '{"command":"status-get","service":["dhcp4"]}' http://192.168.8.2:8050/
```

The control agent is a **diagnostic and lease API, not a config path**: OPNsense
regenerates `kea-dhcp4.conf` from `config.xml` on every Apply, so anything set
there evaporates. Full record: `agent_resources/data/services/svc-kea-ctrl-agent.yaml`.
Order in the DNS list is load-bearing — the first entry is what
`systemd-resolved` uses as its current server.

## 2. What "normal" looks like

* Pi-hole on TrueNAS answers on `192.168.8.8:53`; the container is
  `restart: always`, so a crash recovers without intervention.
* Workstations sit on `.8.8` and block ads (`doubleclick.net` → `0.0.0.0`).
* The journal is silent apart from rare transition lines. A transition line
  means something actually broke and recovered — read it, don't ignore it.

## 3. Testing a failover safely

Three levels, increasing realism. Prefer A, then C in a window; do not skip
straight to C on a working day.

### A. Decision-only test (no system change) — always safe

Run a scratch copy with the probe pointed at an unroutable address and every
side effect redirected to `/tmp`:

```sh
# 1. scratch copy of the script with every side effect redirected to /tmp
sed -e 's#^PIHOLE=.*#PIHOLE=192.0.2.1#' \
    -e 's#^RESOLVED_CONF=.*#RESOLVED_CONF=/tmp/df-resolved.conf#' \
    -e 's#^STATE_FILE=.*#STATE_FILE=/tmp/df.state#' \
    -e 's#^\(\s*\)systemctl restart systemd-resolved#\1echo "DRY: would restart systemd-resolved"#' \
    /usr/local/bin/dns-failover-check.sh > /tmp/df-dry.sh
chmod +x /tmp/df-dry.sh

# 2. scratch config; uncomment DNS= so the script has a line to match
cp /etc/systemd/resolved.conf /tmp/df-resolved.conf
sed -i 's/^#DNS=.*/DNS=192.168.8.8/' /tmp/df-resolved.conf

# 3. simulate "down": unroutable probe, expect a switch to the fallback
rm -f /tmp/df.state
/tmp/df-dry.sh; echo "state=$(cat /tmp/df.state)"; grep '^DNS=' /tmp/df-resolved.conf
# expect: DRY line, state=down, DNS=192.168.8.2 — in /tmp only

# 4. simulate "up": real probe, state starts down, expect a switch back
sed -i 's#^PIHOLE=.*#PIHOLE=192.168.8.8#' /tmp/df-dry.sh
echo down > /tmp/df.state
/tmp/df-dry.sh; echo "state=$(cat /tmp/df.state)"; grep '^DNS=' /tmp/df-resolved.conf
# expect: DRY line, state=up, DNS=192.168.8.8

rm -f /tmp/df-dry.sh /tmp/df-resolved.conf /tmp/df.state
```

`192.0.2.1` is TEST-NET-1; it never answers, so the "down" branch is exercised
without touching the LAN. Measured runtime for the down case: ~6 s (three
`dig` tries at `+timeout=2` — see `KNOWN-ISSUES.md` 7).

If you skip step 2, the "down" run leaves `grep '^DNS='` empty on a stock
`resolved.conf`: that is not a broken dry run, it is `KNOWN-ISSUES.md` 1
reproduced in front of you. Worth doing once.

### B. Host-local outage simulation (Tier 2, self-reverting)

Block *this host's* DNS traffic to Pi-hole for one timer interval. Only works if
`ufw` is active (`sudo ufw status`); otherwise skip to C.

```sh
sudo ufw deny out to 192.168.8.8 port 53 proto udp
sudo ufw deny out to 192.168.8.8 port 53 proto tcp
sleep 45          # > one 30 s tick + probe timeout
resolvectl status | sed -n '1,12p'    # expect .8.2
sudo ufw delete deny out to 192.168.8.8 port 53 proto udp
sudo ufw delete deny out to 192.168.8.8 port 53 proto tcp
sleep 45
resolvectl status | sed -n '1,12p'    # back to .8.8
```

Record the journal lines from both transitions:
`journalctl -u dns-failover --since "5 min ago"`.

### C. Real outage (Tier 2, whole LAN — maintenance window only)

```sh
# stop the filtering container (DNS for the whole LAN is affected)
ssh -i /home/cat/.ssh/cat -p 49000 root@192.168.8.8 'docker stop pihole'
sleep 60
# on each workstation: expect .8.2 and a "Pi-hole DOWN" line
ssh -i /home/cat/.ssh/cat -p 49000 root@192.168.8.8 'docker start pihole'
sleep 60
# expect .8.8 and a "Pi-hole UP" line
```

Expects: clients *with* this tool keep resolving (unfiltered); clients without it
(phones, TVs) lose DNS until Pi-hole returns. Keep the window short and say so
in advance.

### Do not

* stop the TrueNAS host or its network to test failover;
* leave a host pointed at `192.0.2.1` or `.8.2` "temporarily";
* use `systemctl restart systemd-resolved` as a first response (it flushes the
  cache and interrupts lookups; `resolvectl dns` + `resolvectl flush-caches`
  does the job with less disturbance);
* disable the timer to "stop the flapping" — find the flap instead (see §4).

## 4. Incident matrix

| Symptom | Most likely | Check | Action |
|---|---|---|---|
| Ads reappear on **one** host while another is still filtered | that host's `resolved` chose the second (unfiltered) server from the DHCP list | `resolvectl status` on that host | `sudo systemctl restart systemd-resolved` or `sudo nmcli con up <profile>` resets the choice temporarily; the durable fix is a single advertised server (DEPLOYMENT §2a) |
| Ads reappear; `dig doubleclick.net` returns a real IP | host on `.8.2` | `resolvectl status`, `/run/dns-failover.state`, journal | if Pi-hole is healthy, restore `.8.8` (restart resolved on Track A; let v2 reconcile). If state says `down`, Pi-hole is genuinely down — §4 next row |
| One host cannot resolve anything; others fine | that host's resolver | `resolvectl status`, `resolvectl dns` | emergency: `sudo resolvectl dns <iface> 192.168.8.2 && sudo resolvectl flush-caches`; then investigate |
| `dig @192.168.8.8` → connection refused | `pihole` container stopped | `docker ps` on TrueNAS | `docker start pihole` (Tier 2); the unit recovers on its own within 30 s |
| `dig @192.168.8.8` → `SERVFAIL`, container up | Pi-hole upstream/DB broken | `docker logs pihole`, Pi-hole web UI `http://192.168.8.8:20720` | restart the container; v1 will **not** detect this (known issue 3) — check hosts manually |
| `*.lan.bastionestate.com` fails but internet names work | Unbound `.8.2` down or Pi-hole's zone forward broken | `dig @192.168.8.2 <lan-name>` | fix Unbound on OPNsense (Tier 2); **do not** fail hosts over to `.8.2` — it is the broken one |
| All DNS dead on all hosts | both resolvers down, or DHCP/network | ping `.8.8`, `.8.2`; `resolvectl status` | OPNsense/TrueNAS incident. Temporary last resort on a host: `resolvectl dns <iface> 1.1.1.1` — record it and revert |
| Host has no DNS after reboot | Track A host with the timer not running (no link DNS, global only) | `systemctl is-enabled dns-failover.timer` | start/enable the timer, or temporarily `ipv4.ignore-auto-dns no` |
| Journal shows 30 s flapping | probe marginal, or Pi-hole restarting, or network loss to `.8.8` | `journalctl -u dns-failover -f`, `dig @192.168.8.8` timing | stop flapping by disabling the timer, fix the cause, re-enable (Tier 2); add hysteresis in v2 |

## 5. Emergency one-liners

```sh
IF=$(ip route show default | awk '/default/ {print $5; exit}')

# force unfiltered but working DNS, immediately
sudo resolvectl dns "$IF" 192.168.8.2 && sudo resolvectl flush-caches

# force filtered DNS again
sudo resolvectl dns "$IF" 192.168.8.8 && sudo resolvectl flush-caches

# temporarily ignore DHCP's DNS (Track A rollback), then back
sudo nmcli con mod "$(nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$IF" '$2==d{print $1}')" ipv4.ignore-auto-dns no
sudo systemctl restart systemd-resolved
```

`resolvectl dns` is runtime-only: it does not edit files and is undone by
`systemctl restart systemd-resolved` or a reboot. That makes it the right
emergency tool *and* the wrong way to make a permanent change.

## 6. After an incident

1. `journalctl -u dns-failover --since "<window>"` and save the transition lines.
2. Note which server each host ended on (`resolvectl status`), and whether the
   state file agrees. Disagreement is a bug (issue 5), not a fluke.
3. If Pi-hole needed a manual restart, find out why (`docker logs pihole`,
   TrueNAS app events, `docker inspect pihole --format '{{.State.OOMKilled}}'`).
4. Update `agent_resources/data/hosts/host-truenas-freya.yaml` (Pi-hole facts) or
   the affected workstation record, with `last_verified`.
5. If the incident exposed a design gap, add it to `docs/KNOWN-ISSUES.md` rather
   than fixing it silently in a shell session.
