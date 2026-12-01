# glass-webrtc

**A [glass](https://github.com/modus-lisp/glass) desktop in a plain browser, over WebRTC.**
iPhone Safari included: no plugins, no Tor, no port forward. The gateway carries RFB over the
org's from-scratch WebRTC data-channel stack ([webrtc-data](https://github.com/modus-lisp/webrtc-data):
ICE → DTLS 1.2 → SCTP/DCEP). **noVNC** in the browser is the RFB client, **glass** is the RFB
server, and the gateway only carries bytes between them. It is transparent to RFB.

```
browser (noVNC on an RTCDataChannel)
   │   SDP offer/answer: POST /signal (LAN)  or  gift-wrapped Nostr DMs (anywhere)
   ▼
glass-webrtc gateway  ──TCP or socket file──▶  glass RFB server
   (ICE · DTLS 1.2 · SCTP/DCEP, VP8 video and G.711 audio beside it)
```

There are two gateways. They share the session code and differ in how the browser finds them:

- **`gateway.lisp`, the HTTP gateway.** cl-transport/http-server serves the page, the vendored
  noVNC and one `POST /signal` for the SDP exchange. Use it on a LAN: no keys, no relays, no build
  step. This is the quickest way to see the stack work.
- **`gateway-nostr.lisp`, the Nostr gateway.** It serves the live desktop. The box makes only
  outbound connections. A phone loads the client from an nsite, gift-wraps its SDP offer to the box's
  npub over public relays, and the data channel then runs peer to peer, through TURN when it has to.
  [RUNBOOK.md](RUNBOOK.md) explains how it fits together and how to stand it up from an empty
  machine. [DEPLOY.md](DEPLOY.md) covers publishing the browser client.

Research code, not audited. MIT licensed (see [LICENSE](LICENSE)). The vendored noVNC in `novnc/`
is MPL 2.0.

## Systems

| system | what it is |
|---|---|
| `glass-webrtc` | the HTTP gateway: noVNC, `POST /signal`, the session bridge to glass |
| `glass-webrtc/media` | the half both gateways share: audio/video hooks and the VP8 bandwidth ladder |
| `glass-webrtc/nostr` | the gateway signalled over Nostr, with media |
| `glass-webrtc/nostr-lean` | the Nostr gateway with only the RFB data channel, for a board such as a Pi Zero |
| `glass-webrtc/dial` | the other end: dial a box the way the phone does, with RFB as a byte stream (glass's Remote window uses it) |
| `glass-webrtc/tools` | the commands below |
| `glass-webrtc/test` | what `bin/test` runs |

Every dependency is a sibling repo in the org. ASDF finds them when this checkout sits beside them:
`kiln sync` lays out a workspace like that, and the `bin/` commands point ASDF at the checkout's
parent directory.

## Quick start: the HTTP gateway on a LAN

1. Start a glass RFB server on :5900, for example `(glass-term:run :port 5900)`.
2. In a Lisp whose ASDF can see the sibling repos, start the gateway:
   ```lisp
   (asdf:load-system "glass-webrtc")
   (webrtc-data::start-gateway)            ; parks; :park nil returns the server
   ```
3. Open `http://<host>:8765/` in a browser. noVNC uses the data channel as its transport
   (`new RFB(el, dataChannel)`; noVNC 1.7 accepts an RTCDataChannel).

Environment: `GW_PORT` (8765), `GLASS_HOST` (127.0.0.1, or `unix:/path` for a socket file),
`GLASS_PORT` (5900), `NOVNC_DIR` (default: the vendored `novnc/`), and `ICE_LOCAL_IP` to pin the
advertised host candidate on a multi-homed machine.

For the Nostr gateway, see "The full path" in [RUNBOOK.md](RUNBOOK.md).

## Tests

```sh
bin/test            # about 10 s
```

`bin/test` runs `(asdf:test-system "glass-webrtc")`. It checks the commands' argument handling in
the image, then runs the standalone `*-test.lisp` scripts four at a time, each in its own `$LISP`
with a time limit. Those scripts cover the HTTP gateway's routes and a real offer dialled through
`POST /signal`, the session bridge to a stand-in desktop, the warp and pointer channels, and the
choice between sharp (RFB) and fuzzy (video) modes. It touches nothing beyond 127.0.0.1. The
gateway HTTP test also uses `python3` and `curl` as independent clients. `test/suite.lisp` lists
the scripts and those known to fail today, which are printed on every run. Run one script alone with
`test/script.lisp FILE`.

These need more than one machine can offer offline, so you run them by hand:

- `t/signin.sh` and `t/linkcond.sh`: build the real client and drive it in headless Chromium (node,
  playwright, and shuttle's bundler).
- `t/dial-e2e.py`: a relay, TURN, and a whole card, dialled from Lisp as the phone does
  (`t/dial-e2e.lisp`, `t/remote-app-e2e.lisp`).
- `hosted-card/card-site-test.sh` and `hosted-card/card-apps-test.lisp`: a hosted card, and its apps
  with a voice model.
- `netsim/`: the transport under emulated bad links (Linux network namespaces; see its README).
- `inspect/routes.lisp`: which network routes the gateway can actually use from this machine.

## Commands

Each is a Lisp file that runs on `$LISP` (default `sbcl`) and prints its usage with `--help`.

### `bin/nsite-url`

```
usage: nsite-url <box-npub | 64-hex | name@domain>
```

Prints the shareable URL for a box. The box's npub goes in the URL's `#fragment`, which the nsite
gateway never sees. A NIP-05 address is resolved to its pubkey first. `NSITE_NPUB` picks the hosting
nsite. (`./nsite-url` at the top of the repo still works for anything linked to it.)

### `bin/check-deploy`

```
usage: check-deploy [NSITE-INDEX.HTML]
```

Answers "what is actually on the phone?". It walks the deployment's four hops (the local build,
Blossom, the relays' manifests, and the nsite.run and nsite.lol gateways) and prints what each holds,
so the first mismatch names the broken hop. It is read-only and needs no secret. See
[DEPLOY.md](DEPLOY.md).

Building and publishing the client (`tools/mkbundle.lisp`, `tools/mksplit.lisp`, `publish.lisp`) and
minting a login link (`login-link.lisp`) are covered in [DEPLOY.md](DEPLOY.md) and
[RUNBOOK.md](RUNBOOK.md).

## How the HTTP gateway works

- `POST /signal` carries the browser's offer SDP. The gateway sets up an ICE-lite answerer, runs
  DTLS and then SCTP, and returns the answer SDP.
- When DCEP opens the channel, the gateway connects to glass and pumps bytes both ways.
- Verified end to end against headless Chromium: the framebuffer renders and typed keystrokes reach
  the shell.

## Monitoring

- **Browser HUD** (top right): the live rendered FPS (from noVNC's `FramebufferUpdate` completion),
  inbound KB/s and messages/s, and the data channel's `bufferedAmount` (backpressure). `buf 0 KB`
  means the transport is keeping up.
- **Server side**: the gateway logs an SCTP health line every 2 s (out/in KB/s, retransmit count
  and %, drops, cwnd, rwnd, flight, send-queue depth, rto). `GET /stats` returns the same counters
  as JSON. Any code can take a snapshot with `sctp-stats`.
- **Loss test**: `GET /drop?rate=0.15`, or set `webrtc-data::*sctp-drop-rate*`, drops that
  fraction of outbound packets. The desktop still renders correctly, which shows that
  retransmission recovers.
