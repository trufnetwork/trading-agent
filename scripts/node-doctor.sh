#!/usr/bin/env bash
# Is the local TN node following the chain? If not, why, and what is the safe fix?
#
#   scripts/node-doctor.sh          check only: NODE_* lines, then one VERDICT line
#   scripts/node-doctor.sh --fix    also apply the safe fix for that verdict
#   scripts/node-doctor.sh --quiet  print nothing, only log and alert on a change
#
# Exit 0 for OK or CATCHING_UP, 1 when the node needs attention, 2 when it could
# not be checked. Run it on a timer (see RUNBOOK.md, "Keep the node healthy").
#
# Why it exists: a node can keep running while it follows nothing. Restarting an
# exited kwild does not catch that, and a trading script that refuses to act on
# a stale node usually does so quietly. Orders already resting on chain stay
# live the whole time, at prices set before the stall.
#
# Verdicts, and what --fix does for each:
#   OK                lag within NODE_MAX_LAG blocks       nothing
#   CATCHING_UP       behind, but the height is moving      nothing
#   NOT_RUNNING       no kwild process                      nothing: start it as RUNBOOK.md Phase 4 does
#   STARTING          RPC silent, process young or logging  nothing
#   PEER_ID_MISMATCH  a bootnode presents a different key   refresh IDs from the published list, restart
#   NO_PEERS          stuck with zero peers                 restart (at most once per 10 min)
#   APPHASH           kwild halted on an AppHash mismatch   nothing: report version vs latest release
#   STUCK             stuck with peers, cause unknown       nothing: read the kwild log
#   UNCHECKED         the upstream height was unreadable    nothing
#
# Settings, all optional (environment or .tn-env):
#   TN_NODE_ROOT    this node's --root (default $TN_HOME/tn-node). Only the kwild
#                   started with this root is checked, and ever restarted
#   TN_UPSTREAM     a node that is known to be current, for the chain tip
#                   (default: the public gateway)
#   TN_GATEWAY      fallback for the tip when TN_UPSTREAM does not answer
#   NODE_MAX_LAG    blocks behind that still count as OK (default 20)
#   NODE_ALERT_CMD  command run with one message argument on each alert, for
#                   machines without a desktop (default: notify-send if present)
#   TN_BOOT_SRC     where the network publishes its current bootnodes
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
[ -f "$ROOT/.tn-env" ] && . "$ROOT/.tn-env"
RPC=${TN_RPC:-http://127.0.0.1:${TN_RPC_PORT:-8484}}
GATEWAY=${TN_GATEWAY:-https://gateway.mainnet.truf.network}
UPSTREAM=${TN_UPSTREAM:-$GATEWAY}
HOME_DIR=${TN_HOME:-$ROOT}
STATE="$HOME_DIR/.node-doctor.state"
OUT="$HOME_DIR/node-doctor.log"
MAX_LAG=${NODE_MAX_LAG:-20}
BOOT_SRC=${TN_BOOT_SRC:-https://raw.githubusercontent.com/trufnetwork/node/main/docs/node-operator-guide.md}

FIX=0; QUIET=0
for a in "$@"; do case $a in --fix) FIX=1 ;; --quiet) QUIET=1 ;; *) echo "unknown flag $a"; exit 2 ;; esac; done

# One run at a time: a manual --fix during a timer run would restart kwild twice.
if command -v flock >/dev/null; then
  exec 9> "$STATE.lock"
  flock -n 9 || { [ $QUIET = 1 ] || echo "another node-doctor run is in progress"; exit 2; }
fi

say(){ [ $QUIET = 1 ] || echo "$*"; }
note(){ echo "$(date '+%F %H:%M %Z')  $*" >> "$OUT"; say "$*"; }
height(){ curl -s -m 15 -X POST -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"user.chain_info","params":{}}' "$1/rpc/v1" 2>/dev/null \
  | grep -oE '"block_height":[0-9]+' | grep -oE '[0-9]+$'; }
# This node's kwild: the executable is named kwild (or kwild-<version>) and its
# --root is NODE_ROOT. Matched by executable because a bare "kwild start"
# pattern also matches any shell whose command line mentions it, and a kill then
# lands on the shell. Matched by root so another node on the machine is left alone.
NODE_ROOT=$(readlink -m "${TN_NODE_ROOT:-$HOME_DIR/tn-node}")
kroot(){ tr '\0' '\n' < "/proc/$1/cmdline" 2>/dev/null \
  | awk '/^--root=/{sub(/^--root=/,""); print; exit} p{print; exit} $0=="--root"||$0=="-r"{p=1}'; }
kpid(){ for p in $(pgrep -f '^[^ ]*kwild[^ /]* start'); do
    case "$(basename "$(readlink -f "/proc/$p/exe" 2>/dev/null)")" in kwild*) ;; *) continue ;; esac
    r=$(kroot "$p"); r=${r:-$HOME/.kwild}
    case $r in /*) ;; *) r="$(readlink -f "/proc/$p/cwd")/$r" ;; esac
    [ "$(readlink -m "$r")" = "$NODE_ROOT" ] && { echo "$p"; return; }
  done; }
get(){ grep -E "^$1=" "$STATE" 2>/dev/null | tail -1 | cut -d= -f2-; }
put(){ { grep -vE "^$1=" "$STATE" 2>/dev/null; echo "$1=$2"; } > "$STATE.tmp"; mv "$STATE.tmp" "$STATE"; }

# Read the running node's own binary and the file its output goes to. Fall back
# to the runbook's layout when it is not running.
PID=$(kpid)
KWILD=$(command -v kwild); LOGF="$HOME_DIR/kwild-run.log"; START=
if [ -n "$PID" ]; then
  KWILD=$(readlink -f "/proc/$PID/exe")
  o=$(readlink -f "/proc/$PID/fd/1" 2>/dev/null)
  [ -f "$o" ] && LOGF=$o
  START=$(date -d "$(ps -o lstart= -p "$PID")" '+%F %T' 2>/dev/null)
fi
CONF="$NODE_ROOT/config.toml"

# The log lines written by the running process. A supervisor that appends every
# run to one file keeps the errors of earlier runs, and those must not be read
# as the cause of this stall.
runlog(){ tail -n 20000 "$LOGF" 2>/dev/null \
  | awk -v s="$START" '/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] /{ if (($1" "$2) >= s) print }' | tail -n 2000; }
# kwild exits on an AppHash mismatch. While it is down the halt is in the end of
# the log. Once it runs again only this run's lines count, so a node restarted
# on a fixed binary is not reported by the halt of the run before.
halted(){ { if [ -n "$PID" ]; then runlog; else tail -n 400 "$LOGF" 2>/dev/null; fi; } \
  | grep -qiE 'apphash mismatch|wrong app ?hash|consensus failure'; }

verdict(){
  if [ -z "$PID" ]; then V=NOT_RUNNING; halted && V=APPHASH; return; fi
  L=$(height "$RPC"); U=$(height "$UPSTREAM")
  [ -n "$U" ] || [ "$UPSTREAM" = "$GATEWAY" ] || U=$(height "$GATEWAY")
  say "NODE_PID=$PID"; say "NODE_LOCAL=${L:-?}"; say "NODE_TIP=${U:-?}"
  if [ -z "$L" ]; then
    up=$(ps -o etimes= -p "$PID" | tr -d ' ')
    # The RPC can stay silent for a long time during a first sync. A log that
    # is still being written means kwild is working, not stuck.
    age=$(( $(date +%s) - $(stat -c %Y "$LOGF" 2>/dev/null || echo 0) ))
    if [ "${up:-0}" -lt 600 ] || [ "$age" -lt 120 ]; then V=STARTING; else V=STUCK; fi
    halted && V=APPHASH; return
  fi
  if [ -z "$U" ]; then V=UNCHECKED; return; fi
  LAG=$((U - L)); say "NODE_BEHIND=$LAG"
  if [ "$LAG" -le "$MAX_LAG" ]; then V=OK; return; fi
  # Moving? Compare with the last run, or sample twice if there is no recent one.
  pl=$(get height); pt=$(get time); now=$(date +%s)
  if [ -z "$pl" ] || [ $((now - ${pt:-0})) -gt 900 ]; then
    pl=$L; pt=$now; sleep 20; L=$(height "$RPC"); now=$(date +%s); L=${L:-$pl}
  fi
  if [ "$L" -gt "$pl" ]; then
    rate=$(awk -v d=$((L - pl)) -v t=$((now - pt)) 'BEGIN{printf "%.1f", d/(t>0?t:1)}')
    say "NODE_RATE=${rate}/s"; V=CATCHING_UP; return
  fi
  if runlog | grep -q 'peer id mismatch'; then V=PEER_ID_MISMATCH
  elif halted; then V=APPHASH
  elif tail -50 "$LOGF" 2>/dev/null | grep -q 'No connected peers'; then V=NO_PEERS
  else V=STUCK; fi
}

# Stop kwild by its exact PID. If a supervisor (systemd, a watchdog) starts it
# again within a minute, leave it to that. Otherwise start it the way the
# runbook does, with a fresh log, so the next check reads only the new run.
restart_kwild(){
  note "restarting kwild (pid $PID)"
  kill -TERM "$PID"
  for _ in $(seq 60); do kill -0 "$PID" 2>/dev/null || break; sleep 2; done
  if kill -0 "$PID" 2>/dev/null; then note "kwild did not stop within 2 min, leaving it"; return 1; fi
  for _ in $(seq 20); do [ -n "$(kpid)" ] && { note "kwild started again by its supervisor"; put restarted "$(date +%s)"; return 0; }; sleep 3; done
  mv "$LOGF" "${LOGF%.log}.$(date +%Y%m%d-%H%M%S).log" 2>/dev/null
  # systemd kills what a unit leaves behind when the unit ends, setsid or not.
  # Run from a unit (the timer), kwild therefore goes into a scope of its own.
  scope=
  if [ -n "${INVOCATION_ID:-}" ] && command -v systemd-run >/dev/null; then scope="systemd-run --user --scope --quiet"; fi
  # shellcheck disable=SC2086
  setsid nohup $scope "$KWILD" start --root "$NODE_ROOT" > "$LOGF" 2>&1 < /dev/null 9>&- &
  put restarted "$(date +%s)"
  for _ in $(seq 10); do sleep 1; new=$(kpid); [ -n "$new" ] && break; done
  if [ -z "${new:-}" ]; then note "kwild did NOT start again. Start it as RUNBOOK.md Phase 4 does, and read $LOGF"; return 1; fi
  note "started kwild again (pid $new), log $LOGF"
}

# Swap each configured bootnode whose host now presents a different key for the
# published entry of that host, but only if the published key derives to exactly
# the peer ID the host presented. Anything else is refused: a key that matches
# neither the config nor the published list is not one to trust.
refresh_bootnodes(){
  pub=$(curl -s -m 20 "$BOOT_SRC" | grep -oE '[0-9a-f]{64,66}#(ed25519|secp256k1)@[A-Za-z0-9.-]+:[0-9]+' | sort -u)
  [ -n "$pub" ] || { echo "could not read the published bootnodes from $BOOT_SRC"; return 1; }
  seen=$(runlog | grep 'peer id mismatch' | grep -oE '@[A-Za-z0-9.-]+:[0-9]+: all dials failed.*remote key matches [1-9A-HJ-NP-Za-km-z]+' \
         | sed -E 's/^@([^:]+:[0-9]+).*remote key matches ([1-9A-HJ-NP-Za-km-z]+).*/\1 \2/' | sort -u)
  python3 - "$CONF" "$pub" "$seen" <<'EOF' || return 1
import re, shutil, sys, time
conf, pub, seen = sys.argv[1], sys.argv[2].split(), [l.split() for l in sys.argv[3].splitlines() if l.strip()]
A = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz'
def peer_id(entry):
    key, typ = entry.split('@')[0].split('#')
    k = bytes.fromhex(key)
    pb = bytes([8, 1 if typ == 'ed25519' else 2, 0x12, len(k)]) + k   # libp2p PublicKey protobuf
    b = bytes([0, len(pb)]) + pb                                        # identity multihash
    n, s = int.from_bytes(b, 'big'), ''
    while n:
        n, r = divmod(n, 58); s = A[r] + s
    return '1' * (len(b) - len(b.lstrip(b'\0'))) + s
by_host = {e.split('@')[1]: e for e in pub}
text = open(conf).read()
changed = 0
for host, presented in seen:
    new = by_host.get(host)
    if not new:
        print(f"REFUSED {host}: not in the published list"); continue
    if peer_id(new) != presented:
        print(f"REFUSED {host}: presents {presented}, published key derives to {peer_id(new)}"); continue
    for old in set(re.findall(r'[0-9a-f]{64,66}#(?:ed25519|secp256k1)@' + re.escape(host), text)):
        if old != new:
            text = text.replace(old, new); changed += 1
            print(f"UPDATED {host}: {old[:12]}... -> {new[:12]}... (= {presented})")
if changed:
    shutil.copy2(conf, conf + '.bak-' + time.strftime('%Y%m%d-%H%M%S'))
    open(conf, 'w').write(text)
sys.exit(0 if changed else 1)
EOF
}

alert(){
  last=$(get verdict); lt=$(get alerted)
  # Alert on any change, and again hourly while it persists.
  if [ "$V" != "$last" ] || { [ "$V" != OK ] && [ "$V" != CATCHING_UP ] && [ $(( $(date +%s) - ${lt:-0} )) -gt 3600 ]; }; then
    note "VERDICT $V (local ${L:-?}, tip ${U:-?})"
    if [ "$V" != OK ] && [ "$V" != CATCHING_UP ]; then
      msg="TN node: $V (local ${L:-?}, tip ${U:-?}). Resting orders are unmanaged while it is stale. Run scripts/node-doctor.sh"
      if [ -n "${NODE_ALERT_CMD:-}" ]; then $NODE_ALERT_CMD "$msg"
      elif command -v notify-send >/dev/null; then notify-send -u critical "TN node: $V" "$msg" 2>/dev/null; fi
    fi
    put alerted "$(date +%s)"
  fi
  put verdict "$V"
}

verdict
say "VERDICT $V"
alert
[ -n "${L:-}" ] && { put height "$L"; put time "$(date +%s)"; }

case $V in
  OK|CATCHING_UP) exit 0 ;;
  UNCHECKED) exit 2 ;;
esac
[ $FIX = 1 ] || { say "NEXT: run with --fix, or see FIELD-MANUAL.md 'Node stalled'"; exit 1; }

case $V in
  PEER_ID_MISMATCH)
    if r=$(refresh_bootnodes); then note "$r"; restart_kwild
    else note "bootnode refresh made no change: ${r:-no output}"; fi ;;
  NO_PEERS)
    rs=$(get restarted)
    if [ $(( $(date +%s) - ${rs:-0} )) -ge 600 ]; then restart_kwild
    else note "NO_PEERS: restarted under 10 min ago, waiting"; fi ;;
  APPHASH)
    # From v2.6.9 on, kwild reports the TN release. An older build reports the
    # kwil-db version (0.10.x), which cannot be compared with a release, so the
    # file date is shown beside the latest release's date as well.
    have=$("$KWILD" version --output json 2>/dev/null | grep -oE '"version": *"[^"]+"' | cut -d'"' -f4)
    built=$(date -r "$KWILD" '+%F' 2>/dev/null)
    rel=$(curl -s -m 15 https://api.github.com/repos/trufnetwork/node/releases/latest)
    want=$(printf '%s' "$rel" | grep -oE '"tag_name": *"[^"]+"' | cut -d'"' -f4)
    wdate=$(printf '%s' "$rel" | grep -oE '"published_at": *"[^"]+"' | cut -d'"' -f4 | cut -c1-10)
    note "APPHASH: binary ${KWILD:-kwild (not on PATH)} reports version ${have:-?}, file dated ${built:-?}. Latest TN release ${want:-?}, published ${wdate:-?}. A version of 0.x is the kwil-db library's, from a build before v2.6.9. If the binary is older than that release, install it (RUNBOOK.md 'Track node releases'). Not automatic." ;;
  *) note "$V: no automatic fix. Read the end of $LOGF." ;;
esac
exit 1
