#!/bin/bash
# card.sh TAG IMPL DESKPORT -- the Zero card's software, hosted: its desktop (card-desk.lisp) on
# 127.0.0.1:DESKPORT and its gateway (card-gateway.lisp) in front of it, the gateway under IMPL
# (sbcl | path to a modus binary).  When the gateway is ready it DMs OWNER a one-time login link;
# this waits for that, prints the PIDs, and leaves both running.  Secrets go into the gateway's
# environment from their files and are never printed.
#
# Required:
#   OWNER        npub the box admits and DMs (its allowlist) -- here or in TAG.env, below
#   MODUS_ROOT   source tree, one directory per system (glass, glass-webrtc, cl-nostr ...)
#   CARD_CONFIG  a shell file setting TURN_ICE="turn:HOST:PORT USER PASS" (keep it mode 600)
# Optional:
#   CARD_DIR     logs and stores (default ./card-run)
#   DESK_IMPL    sbcl (default) or a modus binary for the desktop
#   CARD_NSEC_FILE  the box's secret key, kept across runs (made 0600 on first use); unset, a
#                fresh identity per run
#   CARD_DESK    lean: glass's lean desk instead of the window manager
#   CARD_ONE_PROCESS=1  ONE Lisp, IMPL: the gateway is the desktop too (the window manager; not
#                with CARD_DESK=lean), so no separate desktop is started and DESK_IMPL is unused
#   CARD_VIDEO=1 the desktop as a VP8 stream on a bandwidth ladder the phone picks from (the full
#                gateway; SBCL) -- see card-gateway.lisp
#   CARD_CONTROL=1 evaluate Lisp in the running card: a UNIX socket at $CARD_DIR/TAG.control, 0600,
#                this uid only -- `hosted-card/card-eval $CARD_DIR/TAG.control '(+ 1 2)'` (one process)
#   CARD_SITE=1  the card publishes its own client page (glass/site, as the McCLIM desktop did):
#                its links name what it last published (~/.glass/site-url outranks LOGIN_URL_BASE),
#                and with CARD_CONTROL=1 (one process) it publishes on request --
#                `SITE_VERSION=k52 CARD_DIR=$CARD_DIR CARD_TAG=TAG $LISP --script ../publish.lisp PAGE`
#                or card-eval ... '(glass:publish-site-file "/abs/nsite-index.html" :version "k52")'.
#                The site key is ~/.glass/site-key (or GLASS_SITE_KEY=file), read per publish into
#                gossamer memory and wiped after; GLASS_SITE_SEC / SITE_SEC are NOT passed to the card
#                (a variable lives as long as the process and every terminal's shell inherits it).
#                Off by default: the gateway and the desktop are one internet-facing process here.
#   CARD_APPS=files,browser,podcasts,voice (or all) the McCLIM desktop's apps on the window
#                manager's menu, with GLASS_VOICE / GLASS_EARS for the voice -- see card-apps.lisp
#   WARP_CHANNEL=1 the phone's ⊞ apps over the warp channel: enrolled terminals, and with
#                WARP_FILES=1 a file browser, WARP_MEDIA=1 a media player -- see warp-channel.lisp
#   LOGIN_URL_BASE, NOSTR_RELAYS, PAYLOAD_FILE, QUICKLISP_SOFTWARE
#   CARD_LOGIN_TTL, CARD_ONE_THREAD, CARD_TRACE, CARD_ADMDIAG, CARD_TS, CARD_SYMDUMP -- see
#   card-gateway.lisp
# $CARD_DIR/TAG.env, if it exists, is the card's own settings: KEY=VALUE lines, OWNER and
# NOSTR_RELAYS beside it (who the box admits, and where it listens for them), anything else from
# the lists above.  The environment wins over the file.  Not for secrets: those have their files.
# Stop: kill the two PIDs it prints (also in $CARD_DIR/TAG.pids).
set -u
TAG=${1:?usage: card.sh TAG IMPL DESKPORT}; IMPL=${2:?IMPL}; DPORT=${3:?DESKPORT}
HERE=$(cd "$(dirname "$0")" && pwd)
CARD_DIR=${CARD_DIR:-$PWD/card-run}; mkdir -p "$CARD_DIR"
if [ -f "$CARD_DIR/$TAG.env" ]; then
  while IFS= read -r line; do
    case "$line" in [A-Z_]*=*) k=${line%%=*}; [ -z "${!k:-}" ] && export "$k=${line#*=}";; esac
  done < "$CARD_DIR/$TAG.env"
fi
: "${OWNER:?set OWNER to the npub to admit (or in \$CARD_DIR/$TAG.env)}" "${MODUS_ROOT:?set MODUS_ROOT}" "${CARD_CONFIG:?set CARD_CONFIG}"
ss -ltn | grep -q ":$DPORT\b" && { echo "desk port $DPORT busy"; exit 1; }
ss -ltn | grep -q ":$((DPORT+1))\b" && { echo "admission port $((DPORT+1)) busy"; exit 1; }
run () { if [ "$1" = sbcl ]; then echo "${LISP:-sbcl} --dynamic-space-size 4096 --script"; else echo "$1 --script"; fi; }
if [ "${CARD_ONE_PROCESS:-}" = 1 ]; then
  [ "${CARD_DESK:-}" = lean ] && { echo "CARD_ONE_PROCESS runs the window manager, not CARD_DESK=lean"; exit 1; }
  DESK_PID=
else
  ( export MODUS_ROOT MODUS_RFB_PORT=$DPORT CARD_DESK=${CARD_DESK:-}
    [ -n "${CARD_SYMDUMP:-}" ] && export CARD_SYMDUMP=$CARD_SYMDUMP.desk
    exec setsid $(run "${DESK_IMPL:-sbcl}") "$HERE/card-desk.lisp" ) > "$CARD_DIR/desk-$TAG.log" 2>&1 < /dev/null &
  DESK_PID=$!
  for i in $(seq 300); do grep -q 'serving on' "$CARD_DIR/desk-$TAG.log" 2>/dev/null && break; kill -0 $DESK_PID 2>/dev/null || break; sleep 1; done
  grep -q 'serving on' "$CARD_DIR/desk-$TAG.log" || { echo "desktop did not start (see $CARD_DIR/desk-$TAG.log)"; exit 1; }
fi
STORE=$CARD_DIR/store-$TAG; rm -rf "$STORE"; mkdir -p "$STORE"; chmod 700 "$STORE"
T0=$(date +%s)
( set +x; source "$CARD_CONFIG"
  # the site key goes to the card by FILE only (card-site.lisp): never as an environment variable
  unset GLASS_SITE_SEC SITE_SEC
  read -r srv user pass <<< "$TURN_ICE"
  export TURN_ICE TURN_SERVER=${srv#turn:} TURN_SERVER_URL=$srv TURN_USER=$user TURN_PASS=$pass
  # a fresh box identity per run
  # CARD_NSEC_FILE keeps the box's identity across runs: created 0600 on first use, then reused.
  if [ -n "${CARD_NSEC_FILE:-}" ]; then
    [ -s "$CARD_NSEC_FILE" ] || ( umask 077; od -An -N32 -tx1 /dev/urandom | tr -d " \n" > "$CARD_NSEC_FILE" )
    export NOSTR_SEC=$(cat "$CARD_NSEC_FILE")
  else
    export NOSTR_SEC=$(od -An -N32 -tx1 /dev/urandom | tr -d " \n")
  fi && export GLASS_NOSTR_SEC=$NOSTR_SEC
  export GLASS_NOSTR_ALLOW=$OWNER GLASS_HOST=127.0.0.1 GLASS_PORT=$DPORT
  [ "${CARD_VIDEO:-}" = 1 ] && export VIDEO_PRIMARY=1
  export CARD_CONTROL_PATH=$CARD_DIR/$TAG.control
  export GLASS_ADMISSION_HOST=127.0.0.1 GLASS_ADMISSION_PORT=$((DPORT+1)) CARD_STORE=$STORE MODUS_ROOT
  export NOSTR_RELAYS=${NOSTR_RELAYS:-wss://relay.snort.social,wss://nostr.oxtr.dev,wss://relay.primal.net}
  export PAYLOAD_CHANNEL=1 PAYLOAD_FILE=${PAYLOAD_FILE:-$HERE/../payload.js}
  export GLASS_LOGIN_URL_BASE=${LOGIN_URL_BASE:-https://npub1ajvjnhgcmdxkng22lzsh22qvl63es78gk6p9mwksepju974teguq4l4evc.nsite.lol/}
  [ "$IMPL" = sbcl ] || ulimit -c unlimited
  exec setsid $(run "$IMPL") "$HERE/card-gateway.lisp" ) > "$CARD_DIR/gw-$TAG.log" 2>&1 < /dev/null &
GW_PID=$!
[ -n "$DESK_PID" ] || DESK_PID=$GW_PID     # one process: it is the desktop too
echo "$GW_PID $DESK_PID" > "$CARD_DIR/$TAG.pids"
for i in $(seq 450); do grep -aq "ready: answering" "$CARD_DIR/gw-$TAG.log" && break; kill -0 $GW_PID 2>/dev/null || break; sleep 2; done
grep -aq "ready: answering" "$CARD_DIR/gw-$TAG.log" || { echo "gateway not ready after $(( $(date +%s)-T0 )) s (see $CARD_DIR/gw-$TAG.log)"; exit 1; }
echo "gateway ready after $(( $(date +%s)-T0 )) s"
for i in $(seq 60); do grep -aq "link: DM'd" "$CARD_DIR/gw-$TAG.log" && break; sleep 2; done
grep -a "link: DM'd" "$CARD_DIR/gw-$TAG.log" | head -1
echo "pids: gateway $GW_PID desktop $DESK_PID"
