---
title: "AGENTS.md — operating manual for agents on `dns-failover`"
project: dns-failover
type: policy
status: draft
created: 2026-12-01
updated: 2026-12-01
author: [opencode]
source: ai-agent
original_path: "AGENTS.md"
needs_review: true
---

# AGENTS.md — operating manual for agents on `dns-failover`

Read this before touching anything. It tells you what this repo is, what is
true right now, how to verify it, and what you may change without asking.

Companion docs: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) (how/why),
[`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) (install/restore),
[`docs/OPERATIONS.md`](docs/OPERATIONS.md) (runbook),
[`docs/KNOWN-ISSUES.md`](docs/KNOWN-ISSUES.md) (what is broken and why).

---

## 1. What this is, in one paragraph

Four Ubuntu 26.04 workstations should resolve through Pi-hole at
`192.168.8.8` (Docker container on TrueNAS, filters ads/trackers) and fall back
to Unbound at `192.168.8.2` (OPNsense, unfiltered but authoritative for
`lan.bastionestate.com`) when Pi-hole stops answering. `systemd-resolved` cannot
be trusted to notice, because Pi-hole is a container on a NAS that keeps
answering on its IP. This unit probes Pi-hole with a real DNS query and switches
the host's resolver. The trade is explicit: **filtered → functional → broken**.

## 2. Current state (2026-12-01)

| Fact | Value |
|---|---|
| Installed on any workstation | **No** — lost in the reinstall; verified absent on Alexandria and Theophinia |
| Script in the repo | **v2** — candidate chain, per-link `resolvectl`, validated answers, reconcile every run |
| DHCP advertised DNS | `192.168.8.8,192.168.8.2` (transitional); the target is **`.8.2` only**, the floor |
| Policy | floor `.8.2` always works; the unit promotes a host to `.8.8` while it resolves |
| Filtering today | host-dependent — Alexandria filtered, Theophinia not |
| Jacinda / Ferrias | auto-suspend; wake them before asserting anything about them |

If you are asked "why am I seeing ads", establish first whether the host is
promoted (`resolvectl dns`), then whether the unit is running
(`systemctl list-timers`), then whether Pi-hole answers (`--check`). Do not assume
the unit exists — it does not, anywhere, yet.

## 3. Facts and how to re-verify them

Never re-derive these from memory; run the command. If more than 90 days have
passed since the date above, re-verify before acting and update this file.

```sh
# what is the filtering resolver, and is it alive?
dig @192.168.8.8 version.bind chaos txt +short          # "dnsmasq-pi-hole-v2.93"
dig @192.168.8.8 doubleclick.net +short +tries=1        # 0.0.0.0  (filtering works)

# what is the authority?
dig @192.168.8.2 version.bind chaos txt +short          # "unbound 1.25.1"

# what does this host actually use?
resolvectl dns "$(ip -4 route get 192.168.8.8 | sed -n 's/.* dev \([^ ]*\).*/\1/p')"

# what does DHCP hand out?
ssh -i /home/cat/.ssh/cat root@192.168.8.2 \
  "sh -c 'grep -A3 domain-name-servers /usr/local/etc/kea/kea-dhcp4.conf | head -8'"

# is the unit installed, running, and what does it decide?
systemctl is-enabled dns-failover.timer; systemctl list-timers dns-failover.timer
sudo /usr/local/bin/dns-failover-check.sh --check
cat /var/lib/dns-failover/state 2>/dev/null
```

Authoritative host facts (IPs, interfaces, SSH users, sudo rights) live in the
`agent_resources` project — `/mnt/freya_Z2/gits/cat/opencode/agent_resources`
on Alexandria, i.e. `data/hosts/<id>.yaml` inside it. Use them, don't guess.
`host-truenas-freya` covers `.8.8`, `host-opnsense` covers `.8.2`, and the four
workstations have their own records. If a fact here disagrees with
`agent_resources`, the host record wins and this file should be corrected.

## 4. What you may change

| Tier | Examples | Gate |
|---|---|---|
| 0 — observe | `dig`, `resolvectl status`, `journalctl`, `systemctl list-timers`, reading this repo, reading `agent_resources` | none |
| 1 — low risk, reversible, local | fixing a typo in these docs, adding a known issue with evidence, correcting a verified fact in this repo, `git commit` in this repo | none, but commit with reason |
| 2 — changes resolution or the LAN | installing/removing the unit, `resolvectl dns`, changing the Kea DNS option, stopping/starting the `pihole` container, editing `/etc/dns-failover.conf`, restarting `systemd-resolved` | **human confirm + checkpoint + verify-after** |
| 3 — destructive | TrueNAS dataset/pool operations, deleting snapshots or backups, anything that removes the ability to roll back, rewriting this repo's history | refused; human, out of band |

Tier 2 is not a wall — it is a snapshot/backup, a confirmation, and a check
afterwards. Treat DNS as critical infrastructure for every other task: if you
break it, backups, updates and SSH-by-name all start failing.

## 5. Hard rules

1. **The `.8.2` floor is a supported state, not an outage.** Hosts without the
   unit live on it (unfiltered). What is *not* allowed is pointing a host
   statically at `.8.8`, or adding `.8.8` back into DHCP "as a backup" — that
   reintroduces the drift ADR-004 documents.
2. **Never edit `/etc/resolv.conf`** on these hosts. It is a symlink to the
   `systemd-resolved` stub. Use `resolvectl`.
3. **Always use IPs, not hostnames**, when working over SSH during DNS work.
4. **Do not enable Pi-hole's DHCP server.** Kea on `.8.2` is the DHCP server; the
   container also publishes `67/udp`, so enabling it would create two.
5. **Do not stop the `pihole` container to "test"** outside a maintenance window
   — the whole LAN loses filtering.
6. **Do not disable the timer to stop flapping.** Find the flap (OPERATIONS §5);
   a disabled timer silently leaves the host unfiltered.
7. **The installed copy is not the repo copy.** `/usr/local/bin/dns-failover-check.sh`
   executes; `dns-failover-check.sh` here is the source. After any change on a
   host, mirror it back here in one commit and note the host and hash.
8. **No secrets.** The Pi-hole `cli_pw` and any credentials stay on their hosts;
   record paths only. Never read them out.
9. **Never rewrite history** in this repo — commits are the audit trail. New
   commits, no force-push.
10. **Do not silently "improve" the script.** If behaviour changes, change the
    docs in the same commit and say which known issues it fixes.
11. **A manual `resolvectl dns` override is temporary by design.** The timer
    reconciles within 30 s and will undo it. To hold an override, stop the timer
    first — and say so out loud, because that is now an unmanaged host.

## 6. If asked to "fix DNS" / "restore the failover"

Do these in order; stop at the first step that explains the symptom.

1. Diagnose, don't change: `dig @192.168.8.8 …`, `dig @192.168.8.2 …`,
   `resolvectl dns <iface>`, `dns-failover-check.sh --check`,
   `systemctl is-enabled dns-failover.timer`, Kea's `domain-name-servers`.
2. Decide which state you are in:
   * **not installed** (expected today) → DEPLOYMENT §0–§3;
   * **installed, `--check` picks `.8.8`, link on `.8.2`** → the timer is not
     running, or the last apply failed (exit 3 in the journal);
   * **installed and on `.8.8`** → working; investigate the actual complaint (a
     blocked site, a client, the blocklists);
   * **`--check` exits 2** → neither resolver answers; that is the gateway/NAS
     incident, not a host problem.
3. Before changing anything: say what you will run, what it affects (this host /
   whole LAN), and how to undo it.
4. Apply, then verify with the checklist in DEPLOYMENT §4, then record the result
   in `agent_resources` (host record, `last_verified`) and in `README.md` §Status.
5. If a step cannot be confirmed, say so and stop — do not claim success because
   a command returned 0. This project's history is full of exactly that
   (`sed` no-op, silent DHCP override).

## 7. Traps that have already bitten us

| Trap | Consequence | Where |
|---|---|---|
| `sed 's/^DNS=/'` with a commented `#DNS=` | no-op, logged as success | KNOWN-ISSUES 1 |
| Editing global `DNS=` on a DHCP host | link DNS wins, nothing changes | KNOWN-ISSUES 2 |
| Trusting `dig`'s exit code | `SERVFAIL`/`NXDOMAIN` read as healthy | KNOWN-ISSUES 3 |
| Advertising two DNS servers from DHCP | clients pick and keep one; filtering becomes a coin toss | ADR-004 |
| Appending to the Kea DNS token field | the new server lands **second**, not first | DEPLOYMENT §2 |
| Trusting the state file alone | state and reality diverge after renew/reboot | KNOWN-ISSUES 5 |
| Assuming the reinstall kept anything | units, script, DNS baseline were all lost | DEPLOYMENT §6 |

## 8. Conventions when editing these docs

* Every factual claim carries a date and, where possible, the command that
  produced it. Unverified claims are marked **unverified**.
* Numbers (IPs, ports, versions) come from `agent_resources` or from a command
  run today — never from prose in this repo alone.
* Keep the status table in `README.md` honest even when it is bad news; a stale
  "all good" is worse than a known outage.
* One topic per file; if a section outgrows its file, split it and update the map
  in `README.md`.
