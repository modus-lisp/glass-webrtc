;;;; gateway-nostr.lisp — serve glass over WebRTC, signaled by NIP-59 gift-wrapped Nostr DMs.
;;;;
;;;; No HTTP, no tunnel, no port-forward, NOTHING inbound: the box only makes OUTBOUND
;;;; connections (to public Nostr relays + STUN).  A phone (loaded from an nsite, or any
;;;; https page) gift-wraps an SDP OFFER to the box's npub; we unwrap it, run the webrtc-data
;;;; answerer (ICE srflx + full-agent checks → DTLS → SCTP), bridge the data channel to glass,
;;;; and gift-wrap the ANSWER back to the phone.  The WebRTC data channel itself is direct P2P
;;;; (the box's home NAT is cone, so srflx works); Nostr carries only the signaling.
;;;;
;;;;   GLASS_PORT=5902 NOSTR_SEC=<64hex> $LISP --load gateway-nostr.lisp
;;;;   (NOSTR_SEC fixes the box's identity so its npub is stable; omit for a dev key.)

#-modus (require :asdf)
#+sbcl (setf (sb-ext:bytes-consed-between-gcs) (* 256 1024 1024))   ; fewer GCs on the send path
;; The lean gateway's dependencies are its system's :depends-on, installed by whatever built the
;; image (a board's core installs them from tarballs, with no ASDF to call): load nothing here.
(unless (member :glass-webrtc-lean *features*)
 (handler-bind ((warning #'muffle-warning))
  (asdf:load-system "webrtc-data")
  ;; the media half -- not in GLASS-WEBRTC/NOSTR-LEAN (lean-feature.lisp, media-hooks.lisp; a
  ;; run-time test, since both systems share this file's fasl)
  (unless (member :glass-webrtc-lean *features*)
    (asdf:load-system "webrtc-media/rtc")     ; SRTP audio (G.711 both ways) over the same transport
    (asdf:load-system "glass/audio-stream")   ; the DESKTOP's mix, over a socket — we listen on it
    (asdf:load-system "glass/mic-stream"))    ; ...and the phone's microphone, back the other way
  ;; ...and WHO MAY OPEN IT AT ALL.  Same relationship as the two above and the same argument:
  ;; the desktop owns its identity, its enrolled terminals and its login tokens, and this
  ;; process ASKS.  Loading the system gets the client half (ADMISSION-ADMIT and friends) —
  ;; it starts nothing, subscribes to nothing, and listens on nothing.
  (asdf:load-system "glass/nostr")
  (asdf:load-system "cl-nostr")))
;; glass-capture (the VP8 video path) and video-profiles are ASDF COMPONENTS, not
;; hand-loaded siblings.  They used to be (load (merge-pathnames ... *load-pathname*)),
;; which works when this file is LOADed as source and breaks the moment it is
;; COMPILE-FILEd: under ASDF *load-pathname* is the output cache, so the sibling is
;; looked for in .cache/... and is not there.  video-profiles is a component of
;; "glass-webrtc/media"; glass-capture is one of this system's.

(in-package #:webrtc-data)

(defparameter *glass-host* (or (uiop:getenv "GLASS_HOST") "127.0.0.1")
  "Where the desktop is, in either form.

A hostname beside GLASS_PORT — `127.0.0.1', which is what it has always been and still is by
default — or a SOCKET FILE: `unix:/home/claude/.glass/run/seat-0.rfb', or a bare absolute path.

The second form is worth having because 127.0.0.1 IS NOT A BOUNDARY: every process of every uid
on the box can open a loopback port, so `the gateway and the desktop are both on this machine'
was the whole of the access control on the screen, the mix, the microphone and admission.  A
socket file at mode 0600 is owner-only, decided by the kernel on connect(), and the desktop can
additionally ask WHO connected (SO_PEERCRED) — which is this gateway, by pid, with no key
material anywhere.  Nothing in glass or here changes what a TCP configuration does.")
(defparameter *glass-port* (or (ignore-errors (parse-integer (uiop:getenv "GLASS_PORT"))) 5900))

(defparameter *glass-path*
  (multiple-value-bind (kind host port path) (glass:parse-endpoint *glass-host* *glass-port*)
    (declare (ignore host port))
    (and (eq kind :unix) path))
  "The desktop's RFB SOCKET FILE, or NIL when GLASS_HOST names a port.")

(defun glass-endpoint (env type port)
  "Where one of the desktop's other three sockets is, as a HOST for GLASS:OPEN-CONNECTION.

ENV (GLASS_AUDIO_HOST and friends) wins if it is set — an operator who has put the sockets
somewhere unusual must be able to say so.  Otherwise it FOLLOWS THE SCREEN, which is what it has
always done and the only thing that keeps four endpoints from drifting apart in two files:

  a port -> the same host, PORT beside it        (5903 -> 5913 / 5914 / 5915, unchanged)
  a path -> the name beside it in the same directory  (seat-0.rfb -> seat-0.audio / .mic / .admit)

GLASS:SOCKET-SIBLING is that second derivation, and it lives in glass rather than here for the
reason both ends of glass-audio/1 already do: a convention with a copy on each side of the wire
is a convention that drifts."
  (declare (ignorable port))
  (let ((e (uiop:getenv env)))
    (cond ((and e (plusp (length e))) e)
          (*glass-path* (format nil "unix:~a" (glass:socket-sibling *glass-path* type)))
          (t *glass-host*))))
(defparameter *relays*
  (let ((e (uiop:getenv "NOSTR_RELAYS")))
    (if e (remove "" (uiop:split-string e :separator ",") :test #'string=)
        '("wss://relay.snort.social" "wss://nostr.oxtr.dev" "wss://relay.primal.net"))))
;; The box's identity.  REQUIRED — there is deliberately no fallback.
;;
;; There used to be one: "a fixed secret so the box's npub is stable (bake it into the page),
;; NOSTR_SEC overrides".  A dev convenience meant to be overridden, which never was — so this
;; gateway ran for months on a secret committed to a PUBLIC repo.  That is not merely an identity
;; leak, because the same secret is the HMAC key for login tokens (login-token.lisp): anyone who
;; read the repo could mint a code, and a valid code authorises INDEPENDENTLY of the allowlist and
;; then enrols the caller as a device for 24h.  Full desktop access, from a git clone.
;;
;; So it refuses, the way publish.lisp already refuses without a site key.  Note the consequence
;; and accept it: gw-keepalive.sh respawns on exit, so a missing NOSTR_SEC is a restart loop that
;; prints this message every three seconds.  That is the correct failure — a box with no identity
;; of its own must not serve, and a loud loop is easier to diagnose than a gateway quietly running
;; as somebody else.
(defun %read-box-secret ()
  "NOSTR_SEC, checked: 64 hex chars, or the gateway refuses (see above)."
  (let ((s (uiop:getenv "NOSTR_SEC")))
    (unless (and s (= (length s) 64) (every (lambda (c) (digit-char-p c 16)) s))
      (format *error-output*
              "~&@@ FATAL: NOSTR_SEC unset or not 64 hex chars.~@
                 @@ This box has no identity of its own and will not serve.~@
                 @@   openssl rand -hex 32   -> export NOSTR_SEC=... in gw-keepalive.sh~@
                 @@ Rotating it changes the box npub: every issued login link and every enrolled~@
                 @@ device is invalidated, and the client's baked fallback pubkey needs updating.~%")
      (finish-output *error-output*)
      ;; the lean gateway runs inside a board's image: refuse, do not end the image
      (if (%lean-p)
          (error "NOSTR_SEC unset or not 64 hex chars: no box identity")
          (sb-ext:exit :code 2)))
    s))

;; Read when the file LOADS for the desktop gateway (loading it is starting it, below).  The lean
;; gateway is built into a board's core ahead of time, so its identity is read when it STARTS --
;; set *BOX-SECRET* (or NOSTR_SEC) before START-NOSTR-GATEWAY; a key baked into a core would be
;; every board's key.
(defparameter *box-secret* (if (%lean-p) nil (%read-box-secret)))

;; ---- pubkey auth: NOSTR_ALLOW is the DESKTOP's list now ----------------------
;; The allowlist, the enrolment store and the login-token key all moved to glass with the command
;; surface, and admission moved with them: this process no longer decides who may open the desktop,
;; it ASKS the desktop.  See ASK-ADMISSION below for what that costs and what it buys.
;;
;; NOSTR_ALLOW is read by the desktop launcher instead (GLASS_NOSTR_ALLOW falls back to it, so a
;; launcher that already exports it needs no change) — and there it can be re-read at run time,
;; where here it was resolved once at start inside IGNORE-ERRORS and failed open-to-empty on a
;; transient DNS failure.

;; ---- the DM command surface is NOT HERE ANY MORE -----------------------------
;; `link', `devices', `revoke' and `help' used to be answered by this file.  They are answered by
;; the DESKTOP now — glass's :glass/nostr system, src/nostr.lisp — for the same reason the audio
;; mixer is the desktop's and not this file's: WHO MAY OPEN THIS DESKTOP is a property of the
;; desktop, not of whichever wire somebody arrived on.  Three costs made it worth moving:
;;
;;   * THE DIAGNOSTIC CHANNEL DIED WITH THE THING BEING DIAGNOSED.  gw-keepalive.sh restarts this
;;     process on every config change and respawns it on every crash, and a missing NOSTR_SEC is a
;;     deliberate crashloop — so in exactly the situation where somebody would DM the box to ask
;;     what is wrong, nothing was listening.  The desktop stays up for days.
;;   * IT DID NOT SURVIVE A SECOND TRANSPORT.  The LAN gateway.lisp path, a native client, or a
;;     second gateway would each have needed the box secret and its own copy of the enrolment
;;     store: two writers to one file synchronised by mtime.
;;   * warp WANTED IT.  warp-channel.lisp's device manager ran in here only because the data did.
;;
;; THIS IS A SWAP AND NOT AN ADDITION.  Both processes subscribe to the same box pubkey for the
;; same kind, so if this file went on answering commands every DM would get TWO replies, from two
;; processes, with two different tokens in them.  The halves are disjoint by construction: a
;; command is a DM of 80 characters or fewer, and an SDP offer is thousands.  This file answers
;; offers; the desktop answers commands; neither can see the other's traffic as its own.
;;
;; (LINK-REQUEST-P went with them.  It was dead code — nothing had called it since the command
;; parser replaced it — and leaving a dead command matcher behind in the file that no longer has a
;; command surface is exactly the kind of thing that reads as a live feature a year from now.)

(defun %unix-now () (- (get-universal-time) (encode-universal-time 0 0 0 1 1 1970 0)))

(defparameter *nsite-npub*
  (or (uiop:getenv "NSITE_NPUB")
      "npub1ajvjnhgcmdxkng22lzsh22qvl63es78gk6p9mwksepju974teguq4l4evc"))
;; LOGIN_URL_BASE and LINK_TTL went with the `link' command and with the mint.  The desktop reads
;; both now (GLASS_LOGIN_URL_BASE / GLASS_LOGIN_TTL, each falling back to the old name, so a
;; launcher that already exports them needs no change), and it is the desktop that mints the
;; renewal token riding back with every ANSWER — this process only copies it into the envelope.

;; ---- who may open the desktop: the DESKTOP's answer, over a socket -----------
;; The enrolment store used to be here — a hash table, a file, an mtime check and a lock — and it
;; is glass's now (:glass/nostr, glass/src/nostr.lisp).  This process keeps NO copy of it, on
;; purpose: a second copy is a second writer to a file synchronised by mtime, which is exactly the
;; arrangement that stops working the moment there are two transports.
;;
;; So one call replaces all of it.  ADMISSION-ADMIT hands the desktop a pubkey and whatever code
;; came in the offer envelope, and the desktop decides (code / allowlist / device, first match),
;; enrols or renews the terminal, and mints the renewal token that rides back with the answer —
;; one round trip on loopback, once per offer.
;;
;; IT FAILS CLOSED, and that is a decision worth writing down rather than a default.
;;
;; The alternative would be to keep a local store as a fallback and log loudly when it is used.
;; It is rejected because THE DESKTOP IS ALREADY A HARD DEPENDENCY OF THIS PROCESS, and demonstrably
;; so: RUN-SESSION's channel callback opens (GLASS-CONNECT) with no IGNORE-ERRORS around it, so a
;; session admitted while the desktop is down dies the instant its data channel opens.  Everything
;; a peer connects FOR — the screen on :5903, the mix on :5913, the microphone on :5914 — is that
;; process.  Admitting somebody to a desktop that is not there does not give them access; it gives
;; them a session that fails a second later, with a denial that never happened to explain it.
;;
;; So the fallback would buy nothing real, and it would cost the whole point of the move: a second
;; store, drifting, with two writers.  Fail closed, count it, and say so in a line that names the
;; port — because "no answer" and "no" arrive differently on this protocol, which is the property
;; that makes a closed failure diagnosable instead of mysterious.
;;
;; The one case it genuinely costs: a desktop running WITHOUT :glass/nostr answers nothing, and
;; then nobody can connect at all.  That is the same posture as a gateway with no NOSTR_SEC, which
;; already crashloops rather than serve as nobody, and it is visible in one line at startup.

(defparameter *admission-port* (or (ignore-errors (parse-integer (uiop:getenv "GLASS_ADMISSION_PORT")))
                                   (+ *glass-port* 12))
  "Where the desktop answers admission questions.  Beside the screen by the same convention the
audio ports follow: 5903 -> 5913 mix out, 5914 microphone in, 5915 who may open any of it.

DERIVED, because the convention is arithmetic and a constant is only the convention's answer for
one display.  It read 5915 — right for display 3, and off by two for the display 1 that everything
actually runs on, so on a PORT-mounted screen this asked the wrong door and admission looked
unreachable.  The socket path never had the bug: SOCKET-SIBLING derives from the screen's name.")
(defparameter *admission-host* (glass-endpoint "GLASS_ADMISSION_HOST" "admit" *admission-port*)
  "...and on which host, or in which socket file.  A socket file is worth most HERE: this is the
question `may this person open the desktop', and on a loopback port the qualification to ask it —
including to ask it as somebody else — was a process on this machine.")

;; Live pipeline stats, written as data rather than only logged, so a UI can present them instead of
;; a human grepping the log.  Same file-as-source-of-truth arrangement as the device store: any
;; process can read it, no IPC.
(defparameter *stats-file* (or (uiop:getenv "STATS_FILE") "/tmp/glass-stats.sexp"))
(defun write-stats (plist)
  (handler-case
      (with-open-file (s *stats-file* :direction :output :if-exists :supersede
                                      :if-does-not-exist :create)
        (let ((*print-readably* nil) (*print-pretty* nil))
          (prin1 plist s) (terpri s)))
    (error () nil)))

;; What the desktop last told us, so the stats file and the monitor still have the number they had
;; when this process owned the store.  A COUNT and not a copy: it is read from the admission reply
;; and never consulted for a decision.
(defvar *devices-known* 0)
(defvar *admission-refusals* 0 "Offers refused because the desktop could not be asked.")

;; IN-PROCESS WHEN THE DESKTOP IS HERE.  The admission protocol is a loopback round trip because
;; the desktop and the gateway were two processes; on a board they are one image, and every offer
;; cost the desktop a client THREAD -- and modus never gives an exited thread's slot back, so a
;; handful of offers used up the board.  When this image runs the service, the question goes to
;; the same ADMISSION-SERVE the socket would have reached, through the same line format both ways
;; (so the answer is exactly the one the wire would carry).  Otherwise it is the socket as before.
(defun %local-admission ()
  (and (boundp 'glass::*session-admission-service*) glass::*session-admission-service*))

(defun %admission-ask (verb &rest params)
  "(values STATUS PLIST) like GLASS::ADMISSION-REQUEST, without a socket when the service is here."
  (let ((srv (%local-admission)))
    (if (null srv)
        (apply #'glass::admission-request verb :host *admission-host* :port *admission-port* params)
        (handler-case
            (multiple-value-bind (v p) (glass::%net-params (apply #'glass::%net-line verb params))
              (let ((reply (glass::admission-serve (or v "") p)))
                (multiple-value-bind (status plist) (glass::%net-params reply)
                  (sb-thread:with-mutex ((glass::admission-service-lock srv))
                    (incf (glass::admission-service-served srv))
                    (when (eq verb :admit)
                      (if (equal status "ok")
                          (incf (glass::admission-service-admitted srv))
                          (incf (glass::admission-service-denied srv)))))
                  (values (intern (string-upcase (or status "err")) :keyword) plist))))
          (serious-condition (e) (values :err (list :reason (princ-to-string e))))))))

(defun %admission-admit (pubkey code)
  "GLASS:ADMISSION-ADMIT's three values, asked through %ADMISSION-ASK."
  (multiple-value-bind (status plist) (%admission-ask :admit :pub pubkey :code code)
    (case status
      (:ok (values (intern (string-upcase (or (getf plist :via) "device")) :keyword)
                   (getf plist :token) plist))
      (:unreachable (values nil :unreachable plist))
      (t (values nil (intern (string-upcase (or (getf plist :reason) "denied")) :keyword) plist)))))

(defun %admission-mint (pubkey)
  (multiple-value-bind (status plist) (%admission-ask :mint :pub pubkey)
    (and (eq status :ok) (getf plist :token))))

(defun ask-admission (pubkey code)
  "Ask the desktop whether PUBKEY, holding CODE, may connect.  Returns (values VIA TOKEN EXPIRES):

  VIA      :code / :allowlist / :device, or NIL — and NIL is the only thing this function's caller
           is allowed to act on, whether the desktop said no or said nothing at all.
  TOKEN    the renewal code to put in the answer envelope, or NIL.
  EXPIRES  when the desktop says this peer's ENROLMENT runs out, unix, or NIL from a desktop that
           does not send one.  It rides the same envelope for the same reason the token does — the
           browser has no other channel to learn it on, because a DENIAL IS ANSWERED WITH SILENCE.
           Without it a client holding a lapsed device key can only offer into the dark and
           conclude by timeout; with it, its next cold load shows the ways back in immediately and
           still offers, because a prediction must never pre-empt a working credential.

           COPIED, NOT COMPUTED.  This process does not know *ENROLMENT-TTL*, does not hold the
           store, and must not guess: the desktop decides and this repeats what it said.

FAILS CLOSED.  A service that cannot be reached refuses the offer and says so loudly, naming the
port, because a silent refusal here would be diagnosed for an hour in the wrong process."
  (multiple-value-bind (via token plist)
      (%admission-admit pubkey code)
    (let ((n (and plist (ignore-errors (parse-integer (getf plist :devices))))))
      (when n (setf *devices-known* n)))
    (when (eq token :unreachable)
      (incf *admission-refusals*)
      (setf *last-error* (format nil "admission service ~a unreachable"
                                (glass:endpoint-string :host *admission-host* :port *admission-port*)))
      (format t "~&@@ ADMISSION UNREACHABLE at ~a — refusing ~a... (FAIL CLOSED).~@
                 @@   The desktop owns the enrolment store; this gateway keeps no copy on purpose.~@
                 @@   Start it there:  (glass:start-session-nostr)  — or load :glass/nostr in the~@
                 @@   desktop launcher.  Nothing this peer wants (screen, audio, mic) is up either.~%"
              (glass:endpoint-string :host *admission-host* :port *admission-port*)
              (subseq pubkey 0 8))
      (finish-output))
    ;; ---- and one top-up, for the allowlist only ------------------------------------------------
    ;; ADMIT-PEER mints a renewal for :code and :device and deliberately not for :allowlist — "an
    ;; owner has a signer and does not need a bearer credential pushed at them".  That is true of
    ;; the OWNER and false of the BROWSER they are sitting in front of, and the gap is what sends
    ;; somebody back to their signer on every cold load:
    ;;
    ;;   the browser signs offers with a DEVICE key it generates and keeps in localStorage; the
    ;;   signer signs as the owner's real npub.  An allowlist admission therefore enrols the NPUB
    ;;   — which the browser will never present again, because the next load has no signer in it
    ;;   unless somebody taps for one.  The device key stays unenrolled, the enrolment it needed
    ;;   was granted to a pubkey it does not hold, and the whole exchange leaves it exactly where
    ;;   it started.
    ;;
    ;; A login token closes it because IT IS NOT BOUND TO A PUBKEY: the MAC is over
    ;; "glass-login|nonce|exp" and nothing else (glass's %TOKEN-MAC), so it is a bearer credential
    ;; the browser can present under its OWN device key on the next load — where it is admitted
    ;; :code and the device key is enrolled for *ENROLMENT-TTL*, renewed by use from then on.  So
    ;; one signature buys a durable terminal, which is what signing in is supposed to mean.
    ;;
    ;; MINTED ON THE PEER'S AUTHORITY and not the device's, because the peer's pubkey is the only
    ;; one this process has ever seen — the device key is never on the wire — and `mint' is
    ;; allowlist-or-enrolled, which an admitted allowlist peer is by construction.
    ;;
    ;; GUARDED, and NIL-safe: ADMISSION-MINT never signals and answers NIL when refused or
    ;; unreachable, IGNORE-ERRORS covers the rest, and a NIL leaves TOKEN exactly as ADMIT-PEER
    ;; left it — i.e. today's behaviour.  This is a supervised process; a new failure mode here is
    ;; a crashloop, not a missing feature.  It costs one extra loopback round trip on allowlist
    ;; admissions only, which are the owner's own logins and rare.
    (when (and (eq via :allowlist) (not (stringp token)))
      (let ((minted (ignore-errors
                     (%admission-mint pubkey))))
        (when (stringp minted)
          (setf token minted)
          (format t "~&@@ allowlist ~a... — minted a device credential to ride the answer~%"
                  (subseq pubkey 0 8))
          (finish-output))))
    ;; PARSED HERE AND NOWHERE ELSE, and NIL-safe both ways: an older desktop sends no `expires' and
    ;; a garbled one sends something that is not a number.  Both answer NIL, the envelope leaves the
    ;; field out, and the client falls back to the heuristic it had before this existed.
    ;; A DENIAL KEEPS ITS REASON.  For a refusal TOKEN is the reason (:bad / :expired / :absent /
    ;; :unreachable), which the caller prints on its DENIED line; filtering it like a renewal code
    ;; turned every one of them into "DENIED … — nil".
    (values via (if via (and (stringp token) token) token)
            (and plist (ignore-errors (parse-integer (getf plist :expires)))))))

(defun parse-offer (payload)
  "An offer PAYLOAD is either a {\"sdp\",\"code\"} JSON envelope or a bare SDP string.
Return (values SDP CODE).  (Uses IF, not OR: OR would keep only the primary value and
silently drop CODE.)"
  (let ((j (ignore-errors (json-simple:parse payload))))
    (if (and (hash-table-p j) (gethash "sdp" j))
        (values (gethash "sdp" j) (gethash "code" j))
        (values payload nil))))

(defvar *glass-seat-port-fn* nil
  "A function of a peer's key returning the desktop port of THAT peer's seat, or NIL for one
desktop port shared by every session.  Set by a host whose desktop runs in this process and has
seats (hosted-card/card-gateway.lisp, glass.wm:WM-SEAT-PORT): each device then gets its own pointer,
focus, window arrangement, menus, clipboard and screen size over the same running apps.")

;;; GLASS IN THIS PROCESS.  Where the desktop runs in the gateway's own process with no socket
;;; between them (a bare-metal desk: the ThinkPad's, vessel src/zero-rfbs.lisp RFBS-ATTACH), the
;;; session reaches it through two functions instead of a connection.  *GLASS-IN-PROCESS* is a
;;; function of SEND (one byte vector, for the viewer) and READY-P (may SEND take more now?) that
;;; attaches a viewer and returns (values INPUT CLOSE): INPUT takes what the viewer sent, CLOSE
;;; ends it.  The desktop sends on its own clock -- it asks READY-P first, which is the
;;; backpressure the socket's unwatched read gives a connected desktop.
(defvar *glass-in-process* nil
  "NIL, or a function (SEND READY-P) -> (values INPUT CLOSE): the desktop in this process.")

(defstruct (local-glass (:constructor make-local-glass (input close)))
  input close)

(defun %glass-send (glass bytes)
  "What the viewer sent, to the desktop: down GLASS's socket, or to its INPUT in this process."
  (if (local-glass-p glass)
      (funcall (local-glass-input glass) bytes)
      (sb-bsd-sockets:socket-send glass bytes (length bytes))))

(defun %glass-socket (glass)
  "GLASS when it is a socket to watch, else NIL."
  (and glass (not (local-glass-p glass)) glass))

(defun glass-connect (&optional key)
  ;; GLASS:OPEN-CONNECTION takes the endpoint in either form and sets TCP_NODELAY where there is
  ;; a Nagle to disable (there is none on a socket file, and it ignores the ENOPROTOOPT).  No
  ;; Nagle on the tiny FBUR/input path is the same reason it always was.
  (let ((port (or (and key *glass-seat-port-fn*
                       (handler-case (funcall *glass-seat-port-fn* key)
                         (error (e) (format *error-output* "~&[gw-nostr] no seat for ~a: ~a -- the shared one~%"
                                            (subseq key 0 (min 8 (length key))) e)
                           nil)))
                  *glass-port*)))
    (values (glass:open-connection :host *glass-host* :port port))))

;; video-profiles.lisp's (the media half) owns *VIDEO-PAUSED*; the video source below reads it.
;; Proclaimed special here, unbound, so this file compiles on its own (unix-socket-test.lisp
;; compiles it without the media half) and a lean build that never makes a video source is fine.
(defvar *video-paused*)
;; ...and *DESKTOP-MODE* (:VIDEO, :RFB or NIL), the same way: the viewer moves it on the control
;; channel; this file sets each session's default and obeys it below.
(defvar *desktop-mode*)
(defvar *desktop-auto*)
(defparameter *desktop-auto-default* (not (equal (uiop:getenv "DESKTOP_AUTO") "0"))
  "Whether a video-capable session starts with the box choosing sharp or fuzzy (AUTO-TICK).  It
starts SHARP: a good link should get the sharp desktop at once, and a link that cannot carry it is
noticed within seconds.  DESKTOP_AUTO=0: start fuzzy and stay there unless the viewer moves it.")
(defun %desktop-mode () (and (boundp '*desktop-mode*) *desktop-mode*))
(defun %auto-step (auto assoc started out-kbs srtt-ms flight)
  "One tick of the box's own choice between the sharp and fuzzy desktop: act on AUTO-TICK's verdict
and tell the viewer at once, on the control stream, rather than at its next poll."
  (let ((secs (/ (float (- (get-internal-real-time) (or started 0)) 1d0) internal-time-units-per-second)))
    (multiple-value-bind (to rung) (auto-tick auto *desktop-mode* secs out-kbs srtt-ms flight)
      (when to
        (case to
          (:video (ignore-errors (apply-video-rung rung :why "auto: the link cannot carry the sharp desktop"))
                  (%set-opt-val "WEBRTC-MEDIA" "*FORCE-KEYFRAME*" t))
          (:rfb nil))
        (setf *desktop-mode* to)
        (format *error-output* "~&[auto] desktop -> ~:[SHARP (probing: ~*the link may carry it now)~;FUZZY at ~a kbps (srtt ~,0f ms, ~,1f KB/s)~]~%"
                (eq to :video) rung (or srtt-ms 0) out-kbs)
        (finish-output *error-output*)
        (ignore-errors (sctp-send-string assoc +control-stream-id+ (video-profile-status)))))))

(defun %glass-send-lag ()
  "glass's GLASS:*SEND-LAG* (ms, an EWMA of how long a change waited to be sent) when glass's RFB
server runs in this process, else 0."
  (let ((s (find-symbol "*SEND-LAG*" "GLASS")))
    (if (and s (boundp s)) (float (symbol-value s) 1d0) 0d0)))
(defvar *last-assoc* nil)

;; Connection health, counted rather than only logged.  These ride the stats file, so the pipeline
;; monitor shows them: a failed session should be visible in the UI instead of buried in a log nobody
;; is tailing at the moment it happens.
(defvar *sessions-ok* 0)
(defvar *sessions-failed* 0)
(defvar *last-error* nil)
(defvar *no-relay-count* 0)
;; VP8 payload type the browser assigned in its offer (dynamic, varies) — bound per session.
(defvar *video-pt* nil)
;; VIDEO_PRIMARY=1 -> the desktop is delivered as VP8 video, and the RFB data channel is used for
;; INPUT ONLY: we swallow the browser's FramebufferUpdateRequests so glass never sends pixels down
;; the SCTP path.  Otherwise both paths would carry the same screen and compete for bandwidth.
(defparameter *video-primary* (and (uiop:getenv "VIDEO_PRIMARY") t))
(defparameter *video-qi* (or (ignore-errors (parse-integer (uiop:getenv "VIDEO_QI"))) 12))
(defparameter *video-fps* (or (ignore-errors (parse-integer (uiop:getenv "VIDEO_FPS"))) 4))
;; quality adapts between VIDEO_QI (sharpest) and VIDEO_MAX_QI, steering toward VIDEO_TARGET_KBS;
;; once the screen is quiet, coarsely-coded macroblocks are re-coded at VIDEO_QI.
(defparameter *video-max-qi* (or (ignore-errors (parse-integer (uiop:getenv "VIDEO_MAX_QI"))) 44))
(defparameter *video-target-kbs* (or (ignore-errors (parse-integer (uiop:getenv "VIDEO_TARGET_KBS"))) 150))
;; VIDEO_TARGET_KBS is not only a rate: the sender paces a big frame's packets at that rate, and
;; the pacing sleeps in the encode loop — so it also bounds how often the screen is looked at at
;; all.  Set too low, a scroll is answered by fewer, larger jumps and the viewer falls behind.
;; VIDEO_MAX_FRAME_KB bounds a SINGLE frame (latency, not average rate); macroblocks that do not
;; fit are carried into the next one.  VIDEO_CLEANUP_MS is how long the screen must be quiet
;; before coarsely-coded macroblocks are re-coded at VIDEO_QI.
(defparameter *video-max-frame-kb* (or (ignore-errors (parse-integer (uiop:getenv "VIDEO_MAX_FRAME_KB"))) 32))
(defparameter *video-cleanup-ms* (or (ignore-errors (parse-integer (uiop:getenv "VIDEO_CLEANUP_MS"))) 700))

;; ---- the warp channel: the device manager, on a third data channel ------------
;; Loaded HERE and not at the top because it reads this file's device store and this file's
;; allowlist predicate, and putting it after their definitions is what keeps the load silent.
;;
;; It is INERT unless WARP_CHANNEL is set: with the variable unset the warp systems are never
;; loaded, no projection is built and no thread is started, and WARP-SID-P answers NIL from a
;; single comparison — so the one branch it adds to the session dispatch below cannot be taken.
;; See warp-channel.lisp's header for the whole of the argument.
;;
;; GUARDED, unlike the VIDEO-PROFILES load above it, and for a reason that is about the
;; supervisor rather than about this feature: gw-keepalive.sh respawns the gateway on exit, so
;; an unguarded failure here is not a missing terminal list — it is a crashloop, with no remote
;; desktop at all, until somebody reaches a shell.  A feature nobody has used yet does not get
;; to take the desktop down with it.
;;
;; THE PATH IS ASDF-RELATIVE, NOT *LOAD-PATHNAME*-RELATIVE.  These two stay LOADs rather
;; than components on purpose -- the handler-case below is the whole point, and a component
;; that fails to compile fails the system.  But (merge-pathnames X *load-pathname*) resolves
;; against the OUTPUT CACHE under compile-file, so once this repo became an ASDF system both
;; loads failed EVERY time and took the degraded path silently: the phone got no payload
;; channel and no warp panel, with one "@@ ... unavailable" line as the only sign.
;; The fallbacks keep the four names the session dispatch calls, and keep stream 102 CLAIMED.
;; Dropping a frame the phone sends is correct; letting 102 fall through to the RFB branch would
;; hand glass a JSON blob as desktop input (0x7B is not an RFB message type).  The literal 102 is
;; deliberate — +WARP-STREAM-ID+ is exactly what we may not have.
(handler-case
    (load (asdf:system-relative-pathname "glass-webrtc" "warp-channel.lisp"))
  (error (e)
    (format *error-output* "~&@@ warp: channel unavailable (~a) — serving without it~%" e)
    (finish-output *error-output*)
    (defparameter *warp-channel-enabled* nil)
    (defun warp-sid-p (sid) (eql sid 102))
    (defun warp-on-message (state assoc sid payload pub)
      (declare (ignore assoc sid payload pub))
      state)
    (defun warp-close (state) (declare (ignore state)) nil)))

;; ---- the payload channel: the browser client, on the connection it is the client for ----------
;; Guarded exactly like the warp load above it, and for exactly the same reason: gw-keepalive.sh
;; respawns this process on exit, so an unguarded failure here is not a client that fails to load —
;; it is a crashloop with no remote desktop at all until somebody reaches a shell.
;;
;; The fallbacks keep the four names the session dispatch calls, and keep stream 104 CLAIMED.  The
;; literal 104 is deliberate: +PAYLOAD-STREAM-ID+ is exactly what we may not have.  Letting 104 fall
;; through to the RFB branch would hand glass `{"t":"hello",...}` as desktop input.
;;
;; INERT unless PAYLOAD_CHANNEL is set: no file is read, no thread is started, and a phone that asks
;; is answered `none` so it can say so and offer Retry.  See payload-channel.lisp.
;; ALREADY LOADED is the lean system's case (payload-channel is its component): loading it
;; again by path fails on a board, and the stubs below would then replace the real thing.
(unless (fboundp 'payload-on-message)
(handler-case
    (load (asdf:system-relative-pathname "glass-webrtc" "payload-channel.lisp"))
  (error (e)
    (format *error-output* "~&@@ payload: channel unavailable (~a) — serving without it~%" e)
    (finish-output *error-output*)
    (defparameter *payload-channel-enabled* nil)
    (defun payload-sid-p (sid) (eql sid 104))
    (defun payload-on-message (state assoc sid payload pub)
      (declare (ignore assoc sid payload pub))
      state)
    (defun payload-close (state) (declare (ignore state)) nil))))

;; ---- the pointer channel: moves that never wait for a lost packet ------------------------------
;; Guarded like the two above.  The stubs keep stream 106 CLAIMED (dropping what arrives) and count
;; nothing: a payload that sends moves there gets a desktop that ignores them until this loads, which
;; is a worse pointer and nothing else.  See pointer-channel.lisp.
(unless (fboundp 'pointer-on-message)
(handler-case
    (load (asdf:system-relative-pathname "glass-webrtc" "pointer-channel.lisp"))
  (error (e)
    (format *error-output* "~&@@ pointer: channel unavailable (~a) — moves ride RFB only~%" e)
    (finish-output *error-output*)
    (defun pointer-sid-p (sid) (eql sid 106))
    (defun make-pointer-state () nil)
    (defun pointer-on-message (state payload) (declare (ignore state payload)) nil)
    (defun pointer-note-rfb (state bytes) (declare (ignore state bytes)) nil)
    (defun pointer-stats (state) (declare (ignore state)) 0))))

;;; ---- one live session per terminal ------------------------------------------
;; A phone never says goodbye.  It locks its screen, changes network, or just reloads the page and
;; offers again — and nothing in WebRTC tells the answerer the old session died.  Sessions used to run
;; to their full DURATION regardless, so every reconnect STACKED another live one: another TURN
;; allocation (coturn enforces a per-user quota over a finite relay-port range), another RFB
;; connection to glass, and another VP8 encoder pumping frames at a peer that stopped listening.
;; Three reconnects in, we are competing with ourselves for the bandwidth we are trying to measure.
;;
;; So: at most one session per terminal, enforced two ways.  A new offer retires that pubkey's
;; previous session before answering, and every session also dies on its own once the peer goes quiet
;; — which is the case a registry cannot catch, the phone that leaves and never comes back.
;;
;; A DUPLICATE OFFER IS NOT A RECONNECT, and telling them apart is what makes any of this safe.  We
;; subscribe to three relays, so one published offer reaches us three-plus times; retiring on each
;; copy closes the very agent the phone is completing checks against, and the connection dies with
;; "ice failed / no pair" while the box logs a perfectly healthy answer.  The ICE ufrag is the
;; discriminator: it is minted per PeerConnection, so copies of one offer share it and a genuine new
;; offer never does.  Same ufrag => re-send the SAME answer and touch nothing, which is also the
;; right response to a phone that simply missed the first one.

(defstruct (sess (:conc-name sess-)) ufrag agent answer (at 0))

(defvar *live* (make-hash-table :test 'equal))     ; phone pubkey -> its live SESS
(defvar *live-lock* (bt:make-lock))
(defparameter *peer-silence-limit*
  (or (ignore-errors (let ((e (uiop:getenv "PEER_SILENCE_LIMIT")))
                       (and e (float (parse-integer e) 1.0))))
      120.0)
  "Seconds of peer silence before a session is closed.

RFC 7675 says 30s, and that is right for a browser that is actively sending consent checks — but
iOS SUSPENDS a backgrounded tab, so it sends nothing while the user reads a message.  At 30s,
switching apps for half a minute reaps the session, and the phone's auto-reconnect papers over it
with a full page reload every time.  That is worse than the leak it fixes.  120s survives an app
switch; a phone that is really gone still goes, and superseding already covers the reconnect case.

AND THIS NUMBER ONLY MEANS ANYTHING BECAUSE OF THE ICE FIX THAT ARRIVED WITH IT (webrtc-data
299aa98, %NOTE-PEER-ALIVE): LAST-RX used to be stamped at the SOCKET, so the Refresh replies coturn
sends for the allocation WE keep alive counted as the far end being present.  A relayed peer that
vanished looked alive forever, no teardown could fire, and abandoned sessions kept their threads —
one gateway log reached 7.7M lines of stats from peers long gone.  Raising a limit that never
expired would have been decoration; the stamp had to start meaning `the peer sent something' first.")

;; ...AND THE SAME NUMBER IS WRONG FOR A PEER THAT SAID GOODBYE.  RFC 7675 is about a peer that has
;; VANISHED: consent to keep sending expires 30s after it stops answering, so nobody can be tricked
;; into blasting packets at a third party forever.  That reasoning is exactly right for silence we
;; cannot explain, and exactly wrong for silence we ASKED FOR: the client sends {"away":1} on the
;; control channel when the tab is hidden -- a phone locking its screen -- and this process already
;; parses that hint and files the ending as :AWAY, voluntary, excluded from route health.  It then
;; tore the session down on the same 30s timer as an unexplained disappearance.
;;
;; MEASURED, on this box: sessions ending `AWAY ... silent 30s' after 35, 71, 226 and 348 seconds.
;; Put the phone down for half a minute and the desktop is gone -- a fresh offer, a fresh answer, a
;; fresh ICE gather and a fresh TURN allocation to get back to what was already running.
;;
;; So an ANNOUNCED departure gets a longer rope than an unexplained one.  It is not a weaker consent
;; rule, it is a different question: the peer is not unresponsive, it TOLD US it was going and is
;; expected back.  The cost is bounded and real -- a held TURN allocation for a phone that may never
;; return -- which is why this is minutes and not unbounded, and why a peer that never said anything
;; is still judged at 30s.
(defparameter *away-grace*
  (or (ignore-errors (float (parse-integer (sb-ext:posix-getenv "GLASS_AWAY_GRACE")) 1.0))
      300.0)
  "How long a peer that ANNOUNCED it was going away may stay silent before its session is closed,
seconds.  Five minutes: long enough to answer a message and come back, short enough that a phone
that walked out of range is not holding a relay allocation for the afternoon.")

;;; Which link belongs to which agent -- so ON-READY's bridge can close the link it serves, and
;;; RETIRE-SESSION (which knows only the agent) can end a session properly rather than only
;;; pulling its socket out from under it.
(defvar *links* (make-hash-table :test 'eq))
(defun %current-link (agent) (gethash agent *links*))
(defun %forget-link (agent link) (when (eq (gethash agent *links*) link) (remhash agent *links*)))


(defun forget-session (pub agent)
  "Drop PUB's registry entry, but only if it is still AGENT — a reconnect may already have replaced it."
  (bt:with-lock-held (*live-lock*)
    (let ((s (gethash pub *live*)))
      (when (and s (eq agent (sess-agent s))) (remhash pub *live*)))))

(defun retire-session (pub &key (why "superseded"))
  "Close PUB's live session, if any.  Closing the ICE agent is what ends it: the session loop's
ALIVE-P sees the agent stopped and unwinds, which is what releases the TURN allocation."
  (let ((old (bt:with-lock-held (*live-lock*)
               (prog1 (gethash pub *live*) (remhash pub *live*)))))
    (when old
      (format t "~&@@ retiring previous session for ~a... (~a)~%" (subseq pub 0 8) why)
      (finish-output)
      ;; through the link when there is one, so its ON-CLOSE runs (record, glass, timers, agent)
      (let ((link (%current-link (sess-agent old))))
        (if link
            (webrtc-close-on-loop link why)
            (ignore-errors (ice-close (sess-agent old))))))))

(defun peer-alive-p (agent &key away)
  "NIL once the agent is closed or the peer has been silent past the limit that applies to it.

AWAY is the client's own hint that it was going away -- non-NIL means this silence was ANNOUNCED,
and it is judged against *AWAY-GRACE* instead of *PEER-SILENCE-LIMIT*.  The caller clears it the
moment anything arrives, so the longer rope covers one announced absence and is not a permanent
upgrade earned by backgrounding the tab once."
  (and (not (ice-agent-stop agent))
       (let ((quiet (ice-silent-secs agent)))
         (or (null quiet)
             (< quiet (if away *away-grace* *peer-silence-limit*))))))

;; ---- the desktop's sound -----------------------------------------------------
;; What the peer hears is what the DESKTOP is playing, and the desktop is a different process:
;; glass runs one mixer beside its framebuffer, in the image its applications live in, and serves
;; it on a socket (:glass/audio-stream).  A mixer in HERE could only ever carry what this gateway
;; itself decided to play — which is a demo, not the box's sound — and the next listener would
;; build a second one.  So this file is a LISTENER: one connection per session, which is one
;; MIXER-SUBSCRIBE on the far side, which is that peer's own cursor and its own 48k->8k
;; conversion.  Two phones dialed in hear the same desktop and neither advances the other's mix.
;;
;; The tap never blocks the sender: a reader thread fills a small queue, the source thunk pops
;; one frame, and an empty queue is silence — so a desktop that is down, restarting, or simply
;; not running audio costs a quiet stream and nothing else.

(defparameter *audio-port*
  (or (ignore-errors (parse-integer (uiop:getenv "GLASS_AUDIO_PORT"))) (+ *glass-port* 10))
  "Where the glass desktop serves its mix.  Beside the VNC port by convention (5903 -> 5913) —
computed from the screen's port rather than written down, since a written-down convention is the
one display it was written for.  5913 was display 3's answer, and the desktop is on display 1.")
(defparameter *audio-host* (glass-endpoint "GLASS_AUDIO_HOST" "audio" *audio-port*)
  "...and on which host, or in which socket file — see GLASS-ENDPOINT.")
(defparameter *mic-port*
  (or (ignore-errors (parse-integer (uiop:getenv "GLASS_MIC_PORT"))) (+ *glass-port* 11))
  "Where the glass desktop takes a peer's MICROPHONE — the other direction, one port past the mix.

The phone's audio has been decoded on the receive path since webrtc-media grew :ON-RX-PCM, and
until now it was measured for a level meter and dropped on the floor.  It goes to the desktop for
the same reason the mix comes FROM the desktop: what would listen to it — the ear, an application,
anything — lives in the image the desktop's applications live in, and a microphone consumed in
here could only ever be heard by this gateway.")
(defparameter *mic-host* (glass-endpoint "GLASS_MIC_HOST" "mic" *mic-port*)
  "...and on which host, or in which socket file — see GLASS-ENDPOINT.")

(defparameter *audio-gain*
  (or (ignore-errors (let ((e (uiop:getenv "AUDIO_GAIN"))) (and e (float (read-from-string e) 1d0))))
      1.0d0)
  "This listener's gain, applied by the desktop in OUR sink — it changes what this peer hears,
not what the desktop is playing to everyone else.")

(defun %connect-tone-then (tap)
  "880 Hz for 120 ms, then the desktop's mix.

A peer that hears nothing cannot tell 'the desktop is quiet' from 'this stream is not carrying
audio at all', and those want very different debugging.  One beep at the start answers it.  It is
LOCAL to this peer deliberately: playing it into the session mix would beep at every listener for
a connection that is not theirs, and would put a sound on the desktop that the desktop did not
make."
  (let ((intro (%opt-call "REED" "MAKE-BUFFER-SOURCE"
                          (%opt-call "GLASS" "AUDIO-TONE" 880 0.12 :rate 8000) :frame-samples 160)))
    (lambda () (or (funcall intro) (%opt-call "GLASS" "TAP-NEXT-FRAME" tap)))))

;; ---- route attribution: which route a session used, and how it ended -------------------------
;;
;; THE QUESTION THIS EXISTS TO ANSWER is "do some routes die more often than others", and it was
;; unanswerable — not for want of data, but because the two halves lived apart.  The box knew the
;; selected peer (ICE-AGENT-PEER) and it knew a session had ended ("peer silent 30s" in the log),
;; and nothing ever wrote the two down together, so no amount of grepping could turn a pile of
;; closes into "relay sessions last four minutes and direct ones last an hour".  One record per
;; session with the route AND the ending in it makes that a group-by instead of an investigation.
;;
;; THE CONFOUNDER, stated up front because it will otherwise dominate every number here: from this
;; end, a phone whose screen locked is INDISTINGUISHABLE from a route that broke.  Both are silence
;; and both end as "peer silent 30s".  The client is on a phone, so ordinary backgrounding is by a
;; wide margin the commonest cause of silence, and charging it to whatever route happened to be
;; selected would make relay look terrible on cellular purely because people put their phones down
;; outdoors.  So the client sends a best-effort hint before it goes quiet (see CONTROL-AWAY-P), and
;; a close that follows one is recorded as :AWAY.
;;
;; ITS ABSENCE PROVES NOTHING, and the naming is deliberate about that.  A phone that is genuinely
;; cut off — the exact case we are trying to count — cannot send the hint either.  So the two
;; outcomes are :AWAY (voluntary, excludable) and :SILENT (UNEXPLAINED), never "voluntary" versus
;; "route died".  Any analysis that reads :SILENT as "the route broke" has reintroduced the bug
;; this comment exists to prevent; :SILENT is the CANDIDATE POOL for route failure, not evidence.
(defvar *last-video-stats* nil
  "The most recent video stats, kept so the stats file can be rewritten at session close — when the
video sender has already stopped and will never call ON-STATS again.  Without this the one write
that matters most, the one carrying the finished session's record, would carry no video at all.")
(defparameter *session-log-max* 24)
(defvar *session-log* '() "Most recent session records, newest first.")
(defvar *session-log-lock* (bt:make-lock "session-log"))

(defun note-session (record)
  "Add RECORD to the bounded ring of finished sessions."
  (bt:with-lock-held (*session-log-lock*)
    (push record *session-log*)
    (let ((tail (nthcdr (1- *session-log-max*) *session-log*)))
      (when tail (setf (cdr tail) nil)))))

(defun session-log ()
  (bt:with-lock-held (*session-log-lock*) (copy-list *session-log*)))

(defun stats-plist ()
  "The whole stats file as one form.  Factored out of the video ON-STATS callback because the
session record has to be written at CLOSE, which is after the video sender that used to be the
only caller has stopped.

Note :ICE and not :PATH.  This file already has a :PATH — inside :GLASS, where it means the glass
socket — and a second one meaning an ICE route would make the two impossible to tell apart in the
one place they would both be read."
  (list :video *last-video-stats*
        :sessions-ok *sessions-ok*
        :sessions-failed *sessions-failed*
        :no-relay *no-relay-count*
        :last-error *last-error*
        :devices *devices-known*
        :glass (list :host *glass-host* :port *glass-port* :path *glass-path*)
        :ice (list :sessions (session-log))
        :qi-base *video-qi* :target-kbs *video-target-kbs*))

(defun control-away-p (payload)
  "T if this control message is the client's best-effort \"I am going away\" hint.

Matched as a substring rather than parsed: this runs on the receive thread for every control
message, the hint carries no arguments, and a false positive costs one session recorded as
voluntary — which is the SAFE direction to be wrong, because the failure mode we are protecting
is over-counting route deaths, not under-counting them."
  (handler-case
      (let ((s (if (stringp payload) payload (map 'string #'code-char (as-u8vec payload)))))
        (and (search "\"away\"" s) t))
    (error () nil)))

(defun control-away-final-p (payload)
  "T if the client's away hint says it is NOT coming back to this session.

THE CLIENT ALREADY TELLS US WHICH KIND OF DEPARTURE THIS IS and we were throwing it away.
SENDAWAY carries a reason: `hidden' from visibilitychange, which is a pocketed phone that intends
to return, and `pagehide' from the unload path, which is a REFRESH, a navigation or a closed tab.
Those want opposite treatment and had been getting the same.

WHY IT MATTERS MORE SINCE THE GRACE WINDOW: an abandoned session holds its relay allocation until
its silence limit expires, and *AWAY-GRACE* took that from 30s to 300s.  Superseding covers the
ordinary refresh -- PROCESS-OFFER retires the previous session for the same pubkey before it
allocates -- but that is keyed on the phone's pubkey, so a browser that mints a fresh device key
comes back as a DIFFERENT peer and supersedes nothing.  Then every reload leaves a session sitting
on a TURN allocation, and the grace window multiplies how long by ten.  A page that has unloaded is
never coming back to this session, so it gets no grace at all.

Substring-matched for the same reason its sibling is: this runs on the receive thread, and being
wrong costs a session the long rope rather than anything structural."
  (handler-case
      (let ((s (if (stringp payload) payload (map 'string #'code-char (as-u8vec payload)))))
        (and (search "\"away\"" s) (search "pagehide" s) t))
    (error () nil)))

(defun session-record (agent &key established-at away err)
  "One session as a plist: the route it used AND how it ended, in the same form.

CAUSE is the single most important field and it is ordered most-specific-first:
  :NEVER-SELECTED  ICE never picked a pair — an establishment failure, no route to blame.
  :ERROR           the session threw (the string is in :ERR).
  :AWAY            the client said it was going away: VOLUNTARY, exclude from route health.
  :SILENT          the peer went quiet past the consent limit with NO hint.  UNEXPLAINED.
  :CLOSED          ended without any of the above (ran its duration, or a clean teardown)."
  (let* ((now (get-internal-real-time))
         (quiet (ice-silent-secs agent))
         (life (when established-at
                 (/ (float (- now established-at)) internal-time-units-per-second)))
         (cause (cond ((null (ice-agent-selected-at agent)) :never-selected)
                      (err :error)
                      (away :away)
                      ((and quiet (>= quiet *peer-silence-limit*)) :silent)
                      (t :closed))))
    (list :at (get-universal-time)
          :outcome (if established-at :ok :failed)
          ;; the group-by key: "relay/relay", "direct/srflx", … or NIL when nothing was selected
          :route (ice-route-label agent (ice-agent-selected-first agent))
          ;; and where it ENDED, which differs from :ROUTE exactly when the peer re-paired
          :route-end (ice-route-label agent)
          :route-changes (ice-agent-route-changes agent)
          ;; what the peer said it could be reached at — the other half of attributing a failure
          :offered (ice-offered-counts agent)
          :select-s (let ((s (ice-selection-secs agent))) (when s (float s 1.0)))
          :life-s (when life (float life 1.0))
          :cause cause
          ;; T only when the hint actually arrived.  NIL is NOT evidence of the opposite.
          :hinted (and away t)
          :silent-s (when quiet (float quiet 1.0))
          :err err)))

;;; ---- a session, on the network loop ------------------------------------------
;;;
;;; ONE THREAD FOR EVERY SESSION.  This used to be a session thread per phone (DTLS, then the
;;; datachannel loop), plus glass->ch and stats threads per open channel, plus the ICE receive and
;;; check threads and a thread per TURN ChannelBind -- about six a session.  On a board with twelve
;;; thread slots, all on core 0, that bought no parallelism, fitted one session, and leaked: modus
;;; cannot destroy a thread, so every one had to notice its own end, and the ones parked in a read
;;; did not.  Now a session is callbacks on *NET-LOOP* (cl-transport/loop): webrtc-data's
;;; WEBRTC-START-ON-LOOP drives ICE, DTLS and SCTP; the glass socket is a WATCH; stats is a timer.
;;; Ending it is ON-CLOSE: cancel, unwatch, close.  Nothing is left to notice.
;;;
;;; Media (audio, mic, VP8) still runs its own threads where it is loaded -- the desktop gateway,
;;; not a board -- started once the handshake completes, stopped in ON-CLOSE.

(defvar *net-loop* nil
  "The CL-TRANSPORT.LOOP:EVENT-LOOP every session runs on.  START-NOSTR-GATEWAY makes one (and a
thread to turn it, or not: *NET-LOOP-THREAD*) unless the host already did.")

(defparameter *net-loop-thread* #-modus t #+modus nil
  "Whether ENSURE-NET-LOOP gives the loop a thread of its own.  Not on modus, whose threads share
no state: a hosted modus thread's objects live in its own heap, and the loop's thread storing
its sessions into the loop and the gateway's tables -- made by the thread that started the
gateway -- is refused.  There the relays' thread turns the loop: every wait in cl-nostr is a call
to its pump (CL-NOSTR.UTIL::*PUMP*, through WAIT-STEP), and the pump installed here alternates a
pass over the relays with a turn of the loop.  On a board that is what it was before, one core
taking turns, less a thread slot (which modus never frees).")

(defun %turn-net-loop (lp seconds)
  "One turn of LP waiting at most SECONDS -- unless this is already inside one of LP's callbacks
(a callback that waits on the relays), where a turn would run callbacks inside a callback."
  (if (eq cl-transport.loop:*event-loop* lp)
      (when (plusp seconds) (sleep seconds))
      (cl-transport.loop:run-once lp :max-wait seconds)))

(defun %pump-and-turn (lp seconds)
  "Service the relays and turn LP for SECONDS: a pass over the relays, then a turn that waits up
to 5 ms if they had nothing.  The number of relay messages handled."
  (let ((end (+ (get-internal-real-time) (round (* seconds internal-time-units-per-second))))
        (n 0))
    (loop
      (let ((got (cl-nostr.relay:pump 0)))
        (incf n got)
        ;; a pass of no time (a desk's frame calling the gateway's step) does not wait either
        (%turn-net-loop lp (if (or (plusp got) (not (plusp seconds))) 0 0.005))
        (when (>= (get-internal-real-time) end) (return n))))))

(defun ensure-net-loop ()
  (unless *net-loop*
    (setf *net-loop* (cl-transport.loop:make-event-loop))
    (let ((lp *net-loop*))
      (if *net-loop-thread*
          (bt:make-thread (lambda () (cl-transport.loop:run lp)) :name "net-loop")
          (setf cl-nostr.util::*pump* (lambda (seconds) (%pump-and-turn lp seconds))))))
  *net-loop*)

(defun %start-media (conn agent pub)
  "Audio, microphone and video for this peer, when the media half is loaded.  Returns a function
that stops all of it."
  (let ((tap nil) (mic nil) (audio-stop nil) (video-stop nil) (cap nil))
    (progn
               (setf tap (ignore-errors
                          (%opt-call "GLASS" "MAKE-AUDIO-TAP"
                           :host *audio-host* :port *audio-port*
                           :name (if pub (subseq pub 0 8) "peer")
                           :rate 8000 :frame-samples 160 :prime 2 :gain *audio-gain*
                           :log (lambda (m) (format *error-output* "~&[audio] ~a~%" m)))))
               ;; ...and the microphone the other way.  MIC-SEND is called from ON-RX-PCM, which
               ;; runs on the thread that decrypts every inbound packet — audio AND video — so it
               ;; may not block for anything: it copies into a bounded ring and returns, a writer
               ;; thread owns the socket, and a desktop that is down, restarting, or simply not
               ;; reading costs dropped frames and nothing else.  Made even when the desktop has
               ;; no ear: the microphone arriving is not this file's business to have an opinion
               ;; about, and a port with nobody behind it is exactly the silence case above.
               (setf mic (ignore-errors
                          (%opt-call "GLASS" "MAKE-MIC-SENDER"
                           :host *mic-host* :port *mic-port*
                           :name (if pub (subseq pub 0 8) "peer")
                           :rate 8000 :frame-samples 160
                           :log (lambda (m) (format *error-output* "~&[mic] ~a~%" m)))))
               ;; audio + video: only when the media half is loaded (media-hooks.lisp) -- a
               ;; lean gateway carries the RFB data channel alone
               (when (%media-p)
               (multiple-value-bind (astop ctx)
                   (ignore-errors
                     (%opt-call "WEBRTC-MEDIA" "START-AUDIO"
                      agent (dtls-conn-session conn)
                      :source (and tap (%connect-tone-then tap))
                      ;; the samples first — the meter is derived from the same frame anyway
                      :on-rx-pcm (and mic (%opt-call "GLASS" "MIC-FEED" mic))
                      :on-rx-level (let ((n 0))
                                     (lambda (lvl)
                                       (when (zerop (mod (incf n) 50))   ; ~1x/s
                                         (format *error-output* "~&[audio] rx level ~,2f (mic from browser)~%" lvl)
                                         (finish-output *error-output*))))
                      :log (lambda (m) (format *error-output* "~&[audio] ~a~%" m))))
                 (setf audio-stop astop)
                 (format *error-output* "~&[gw-nostr] audio started — ~a -> browser, browser mic -> ~a~%"
                         (if tap
                             (format nil "desktop mix from ~a @8k"
                                     (glass:endpoint-string :host *audio-host* :port *audio-port*))
                             "NO TAP (silence)")
                         (if mic (glass:endpoint-string :host *mic-host* :port *mic-port*)
                             "NOWHERE (dropped)"))
                 ;; video: our from-scratch VP8 keyframes, over the same SRTP keys (own SSRC)
                 (when (and ctx *video-pt*)
                   (when *video-primary*
                     ;; the session's mode: chosen by the box (sharp first, AUTO-TICK) unless
                     ;; DESKTOP_AUTO=0 says start fuzzy; the viewer may pin either
                     (setf *desktop-auto* *desktop-auto-default*
                           *desktop-mode* (if *desktop-auto-default* :rfb :video))
                     ;; the capture asks glass for nothing while nobody encodes it
                     (setf *capture-hold* (lambda () (or (and (boundp '*video-paused*) *video-paused*)
                                                         (eq (%desktop-mode) :rfb))))
                     (setf cap (ignore-errors (capture-start *glass-host* *glass-port*)))
                     (format *error-output* "~&[gw-nostr] desktop capture ~:[FAILED~;up~] (video-primary)~%" cap))
                   (setf video-stop
                         (ignore-errors
                           (%opt-call "WEBRTC-MEDIA" "START-VIDEO"
                            agent (dtls-conn-session conn) ctx :pt *video-pt*
                            :qi *video-qi* :fps *video-fps*
                            :max-qi *video-max-qi* :target-kbs *video-target-kbs*
                            :max-frame-kb *video-max-frame-kb* :cleanup-ms *video-cleanup-ms*
                            ;; RESOLUTION FOLLOWS DAMAGE.  The sender publishes the divisor it
                            ;; wants (WEBRTC-MEDIA:VIDEO-SCALE, decided from the damage its own
                            ;; encoder measured) and the capture box-filters the desktop down to
                            ;; it.  A source that ignored this would simply never change size,
                            ;; which is the behaviour this had before.
                            ;; PAUSED MEANS NOT CAPTURED, not captured-and-discarded.  The check
                            ;; is before CAPTURE-TAKE so a phone showing a full-screen app costs
                            ;; the box no framebuffer read either -- and NIL is the source
                            ;; contract's existing word for "nothing changed", so the sender needs
                            ;; to know nothing about pausing.  See *VIDEO-PAUSED*.
                            :source (when cap
                                      (lambda ()
                                        (unless (or *video-paused* (eq (%desktop-mode) :rfb))
                                          (capture-take cap :scale (%opt-call "WEBRTC-MEDIA" "VIDEO-SCALE")))))
                            :on-stats (lambda (v)
                                        (setf *last-video-stats* v)
                                        (write-stats (stats-plist)))
                            :log (lambda (m)
                                   (let ((cs (and cap (capture-stats cap))))
                                     (format *error-output* "~&[video] ~a~@[ | glass wait ~,0fms conv ~,0fms upd ~a px ~a copies ~a rc ~a scale 1/~a (~a downscales)~]~%"
                                             m (and cs (getf cs :wait-ms)) (and cs (getf cs :convert-ms))
                                             (and cs (getf cs :updates)) (and cs (getf cs :px)) (and cs (getf cs :copies)) (and cs (getf cs :reconnects))
                                             (and cs (getf cs :scale)) (and cs (getf cs :scaled))))))))
                   (format *error-output* "~&[gw-nostr] video started — VP8 pt=~a qi=~a fps=~a maxqi=~a target=~aKB/s frame<=~aKB cleanup=~ams backlog-qi=~a/~ax~%"
                           *video-pt* *video-qi* *video-fps* *video-max-qi* *video-target-kbs*
                           *video-max-frame-kb* *video-cleanup-ms*
                           (%opt-val "VP8" "*BACKLOG-QI*") (%opt-val "VP8" "*BACKLOG-X*")))))
      )
    (lambda ()
      (when cap (ignore-errors (capture-stop cap)))
      (when video-stop (ignore-errors (funcall video-stop)))
      (when audio-stop (ignore-errors (funcall audio-stop)))
      ;; drop this peer's listening cursor (closing the connection is what unsubscribes it on the
      ;; desktop); the mix itself keeps running -- it is the desktop's, not this session's
      (when tap
        (format *error-output* "~&[audio] ~a~%" (%opt-call "GLASS" "TAP-REPORT" tap))
        (ignore-errors (%opt-call "GLASS" "TAP-STOP" tap)))
      ;; and this peer's microphone: closing it is what sends the desktop's ear back
      (when mic
        (format *error-output* "~&[mic] ~a~%" (%opt-call "GLASS" "MIC-SENDER-REPORT" mic))
        (ignore-errors (%opt-call "GLASS" "MIC-SENDER-STOP" mic))))))

(defun %glass-pump (assoc sid glass link)
  "Glass -> browser: one SCTP message per read, without waiting.  While SCTP's queue is at its
bound the glass socket is not read at all -- unwatched, and re-watched by the stats tick once the
queue drains -- which is the backpressure SCTP-SEND-DATA's wait used to give a thread."
  (let ((buf (make-array 16384 :element-type '(unsigned-byte 8))) (lp *net-loop*))
    (labels ((read-some (sock)
               (if (sctp-backlogged-p assoc)
                   (cl-transport.loop:unwatch lp sock)
                   (multiple-value-bind (b n)
                       (handler-case (sb-bsd-sockets:socket-receive sock buf nil)
                         (error () (values nil 0)))
                     (declare (ignore b))
                     (cond ((null n))                                   ; nothing after all
                           ((zerop n) (webrtc-close-on-loop link "glass closed"))
                           (t (sctp-send-binary assoc sid (subseq buf 0 n))))))))
      (setf (sb-bsd-sockets:non-blocking-mode glass) t)
      (cl-transport.loop:watch lp glass #'read-some :what "glass->ch")
      #'read-some)))

(defun run-session (conn agent &key pub)
  "Run this peer's session on *NET-LOOP*: DTLS, the data channel, and the bridge to glass once
the channel opens.  Returns at once; ON-CLOSE (below) is the teardown, and it closes AGENT so the
TURN allocation is released (not leaked for ~600s)."
  (let ((glass nil) (pump nil) (stats nil) (media-stop nil)
        ;; This peer's warp channel, or NIL -- which is what it stays unless the phone sends on
        ;; stream 102, which it only does if somebody opens the panel.
        (warp nil)
        ;; ...and its payload transfer, which is NIL until the phone's shell says hello on 104.
        (payload-ch nil)
        (ptr (make-pointer-state))          ; stream 106: what moves were forwarded, what waits
        ;; ---- what the session record is built from, all session-local on purpose: a global
        ;; would attribute one phone's ending to another phone's route the moment two terminals
        ;; overlap, which is the exact class of mistake this whole record exists to fix.
        (established-at nil)                    ; when the data channel opened, or NIL if it never did
        (away nil)                              ; the client's "going away" hint, if it arrived
        (away-final nil)                        ; ...and whether it said it is not coming back
        (lp *net-loop*))
    (setf (gethash agent *links*)
    (webrtc-start-on-loop
     conn lp
     :duration 3600.0
     :alive-p (lambda () (peer-alive-p agent :away (and away (not away-final))))
     :on-established
     (lambda (link assoc)
       (declare (ignore link assoc))
       (when (%media-p) (setf media-stop (%start-media conn agent pub))))
     :on-ready
     (lambda (assoc sid)
       (setf glass (if *glass-in-process*
                       (multiple-value-bind (in close)
                           (funcall *glass-in-process*
                                    (lambda (bytes) (sctp-send-binary assoc sid bytes))
                                    (lambda () (not (sctp-backlogged-p assoc))))
                         (make-local-glass in close))
                       (glass-connect pub))
             *last-assoc* assoc)                                    ; this device's seat
       (incf *sessions-ok*)
       ;; The session is ESTABLISHED here, and this is the clock the survival number is measured
       ;; from: not the offer (which includes however long ICE spent choosing) but the moment the
       ;; link actually started working.
       (setf established-at (get-internal-real-time))
       (format *error-output* "~&[gw-nostr] channel open -> glass ~a~%"
               (if (local-glass-p glass)
                   "in this process"
                   (glass:endpoint-string :host *glass-host* :port *glass-port*)))
       (let ((link (%current-link agent)))
         (when (%glass-socket glass) (setf pump (%glass-pump assoc sid glass link)))
         ;; SCTP health every 2 s (per-2s rate + cwnd/flight/outq, to spot a relay-path stall) --
         ;; and the tick that re-watches glass once a backlog has drained.
         (let ((prev (sctp-stats assoc)) (tp (get-internal-real-time)) (pprev (pointer-stats ptr))
               (auto (and (fboundp 'make-auto-switch) (make-auto-switch))))
           (setf stats
                 (cl-transport.loop:every-seconds
                  lp 2.0
                  (lambda ()
                    (unless (or (null pump) (sctp-backlogged-p assoc)
                                (cl-transport.loop:watching-p lp glass))
                      (cl-transport.loop:watch lp glass pump :what "glass->ch"))
                    (let* ((now (sctp-stats assoc)) (tn (get-internal-real-time))
                           (dt (max 1d-3 (/ (float (- tn tp) 1d0) internal-time-units-per-second))))
                      (flet ((d (k) (- (or (getf now k) 0) (or (getf prev k) 0))))
                        (format *error-output*
                                "~&[stats] out ~,1fKB/s in ~,1fKB/s rtx ~a (fast ~a rack ~a tlp ~a rto ~a) cwnd ~a flight ~a outq ~a srtt ~a ptr ~a lag ~,0fms~%"
                                (/ (d :bytes-out) 1024d0 dt) (/ (d :bytes-in) 1024d0 dt) (d :rtx)
                                (d :fast-rtx) (d :rack) (d :tlp) (d :rto-events)
                                (getf now :cwnd) (getf now :flight) (getf now :send-q)
                                (let ((s (getf now :srtt-ms))) (if s (format nil "~,1fms" s) "-"))
                                (- (pointer-stats ptr) pprev)
                                ;; glass's send backlog (how long its changes waited to go out), when
                                ;; glass is in this process -- the card's one-process desktop
                                (%glass-send-lag)))
                      ;; SHARP OR FUZZY, chosen here when the box is choosing (video-profiles.lisp)
                      (when (and auto (%desktop-mode) (boundp '*desktop-auto*) *desktop-auto*)
                        (%auto-step auto assoc established-at
                                    (/ (- (or (getf now :bytes-out) 0) (or (getf prev :bytes-out) 0)) 1024d0 dt)
                                    (getf now :srtt-ms) (getf now :flight)))
                      (setf prev now tp tn pprev (pointer-stats ptr))))
                  :what "session stats")))))
     :on-message
     (lambda (assoc sid payload)
       ;; ANYTHING ARRIVING MEANS THE PEER IS BACK: a returning phone resumes input long before it
       ;; has anything to say on the control channel, so the away hint is cleared here, BEFORE the
       ;; dispatch, and an `away' message re-arms it on the same pass.
       (setf away nil away-final nil)
       ;; glass tells the bridge when it can take more: a read that was skipped for a full queue
       (when (and pump glass (not (sctp-backlogged-p assoc))
                  (not (cl-transport.loop:watching-p lp glass)))
         (cl-transport.loop:watch lp glass pump :what "glass->ch"))
       (cond
         ;; stream 100 is control (a quality-profile switch, and the going-away hint), kept off
         ;; the RFB stream so nothing has to tell the two apart
         ((control-sid-p sid)
          (when (control-away-p payload)
            (setf away (get-internal-real-time)
                  away-final (control-away-final-p payload)))
          (handle-control-message assoc sid payload))
         ;; stream 102 is warp, claimed WHETHER OR NOT WARP_CHANNEL IS SET -- with the feature
         ;; off WARP-ON-MESSAGE drops the bytes, which is the point: otherwise a phone with the
         ;; panel would hand glass a JSON object as desktop input
         ((warp-sid-p sid) (setf warp (warp-on-message warp assoc sid payload pub)))
         ;; stream 104 is the client payload, claimed whether or not PAYLOAD_CHANNEL is set
         ((payload-sid-p sid)
          (setf payload-ch (payload-on-message payload-ch assoc sid payload pub)))
         ;; stream 106 is pointer MOVES, unordered and unreliable; POINTER-ON-MESSAGE decides
         ;; whether this one is current, and glass gets a plain RFB PointerEvent
         ((pointer-sid-p sid)
          (let ((event (pointer-on-message ptr (as-u8vec payload))))
            (when (and event glass)
              (%set-opt-val "WEBRTC-MEDIA" "*VIDEO-INPUT-AT*" (get-internal-real-time))
              (when (%media-p) (%opt-call "WEBRTC-MEDIA" "NOTE-RFB-INPUT" event))
              (%glass-send glass event))))
         ((and glass (plusp (length payload)))
          (let ((bytes (as-u8vec payload)))
            ;; in video-primary mode drop FramebufferUpdateRequest (type 3, 10 bytes) so glass
            ;; sends no pixels over SCTP; everything else (input) passes through.  Not when the
            ;; viewer has moved the desktop to RFB (*DESKTOP-MODE*): then glass's pixels are the view.
            (unless (and *video-primary* (not (eq (%desktop-mode) :rfb))
                         (= 10 (length bytes)) (= 3 (aref bytes 0)))
              ;; AND TELL THE VIDEO SENDER: a keystroke is the earliest warning the box can have
              ;; that the picture is about to change
              (%set-opt-val "WEBRTC-MEDIA" "*VIDEO-INPUT-AT*" (get-internal-real-time))
              (when (%media-p) (%opt-call "WEBRTC-MEDIA" "NOTE-RFB-INPUT" bytes))
              (%glass-send glass bytes)
              ;; a click glass now has may release the move that was sent after it
              (let ((held (pointer-note-rfb ptr bytes)))
                (when held (%glass-send glass held))))))))
     :on-close
     (lambda (link reason)
       (let ((err (unless (eq reason :done) (princ-to-string reason))))
         (when err
           (incf *sessions-failed*)
           (setf *last-error* (subseq err 0 (min 72 (length err))))
           (format *error-output* "~&[gw-nostr] session error: webrtc-data: ~a~%" err))
         (let ((quiet (ice-silent-secs agent)))
           (when (and quiet (>= quiet *peer-silence-limit*))
             (format *error-output* "~&[gw-nostr] peer silent ~,0fs — closing session~%" quiet)))
         ;; THE ROUTE AND THE ENDING, WRITTEN DOWN TOGETHER, unconditionally: a session that
         ;; failed to establish is the one whose record is most worth having.  Best-effort --
         ;; instrumentation may not be what ends a session.
         (ignore-errors
          (let ((rec (session-record agent :established-at established-at :away away
                                           :err (and err (subseq err 0 (min 72 (length err)))))))
            (note-session rec)
            (format *error-output*
                    "~&[route] ~a ~a — ~a | offered h~a/s~a/r~a | select ~a | life ~a~@[ | changes ~a~]~@[ | silent ~ds~]~%"
                    (or (getf rec :route) "none")
                    (getf rec :outcome) (getf rec :cause)
                    (getf (getf rec :offered) :host) (getf (getf rec :offered) :srflx)
                    (getf (getf rec :offered) :relay)
                    (let ((s (getf rec :select-s))) (if s (format nil "~,1fs" s) "never"))
                    (let ((s (getf rec :life-s))) (if s (format nil "~,0fs" s) "-"))
                    (let ((n (getf rec :route-changes))) (when (and n (plusp n)) n))
                    (let ((s (getf rec :silent-s))) (when s (round s))))
            (finish-output *error-output*)
            (write-stats (stats-plist))))
         (when pub (forget-session pub agent))
         (%forget-link agent link)
         ;; This peer's warp consumer dies with the session: its STREAM is its memory of what the
         ;; far end holds, and a phone that comes back is a phone holding nothing.
         (when warp (setf warp (warp-close warp)))
         ;; ...and stop a payload transfer that is still in flight.
         (when payload-ch (setf payload-ch (payload-close payload-ch)))
         (when media-stop (ignore-errors (funcall media-stop)))
         (cl-transport.loop:cancel lp stats)
         (cond ((local-glass-p glass) (ignore-errors (funcall (local-glass-close glass))))
               (glass
                (cl-transport.loop:unwatch lp glass)
                (ignore-errors (sb-bsd-sockets:socket-close glass))))
         (ignore-errors (ice-close agent))))))))  ; release the TURN allocation + ICE socket

;;; ---- replay defence ----------------------------------------------------------
;; The subscription asks each relay for :limit 20 of the backlog, and the pool reconnects on an idle
;; drop — so every reconnect re-delivers up to 20 old gift-wraps, per relay, indefinitely.  Those are
;; real, correctly-signed, authorised offers from PeerConnections that died hours ago.  Answering them
;; wastes an ICE agent and a TURN allocation each, and — far worse, once sessions supersede — a replay
;; arriving behind a live offer RETIRES THE SESSION THE PHONE IS CURRENTLY CHECKING AGAINST.  The box
;; logs a healthy answer and the phone reports "ice failed / no pair", with nothing connecting the two.
;;
;; Three guards, cheapest first.  The rumor's created_at is the honest clock here: NIP-59 randomises
;; the seal and wrap timestamps to resist correlation, but the rumor keeps real time, and it is inside
;; the signed seal so a relay cannot forge it.
(defvar *seen-wraps* (make-hash-table :test 'equal))
(defvar *seen-lock* (bt:make-lock))
;; 10 minutes, not 3: the real replays are HOURS old, so a wide window kills them just as dead, and
;; the cost of being wrong is asymmetric — too tight and a phone whose clock lags rejects every offer
;; with no way to tell from the far end, which is the failure mode we just spent an afternoon on.
(defparameter *offer-max-age* 600)

(defun wrap-seen-p (id)
  "T if we have already processed wrap ID.  Also the 3-relay fan-out deduplicator."
  (when id
    (bt:with-lock-held (*seen-lock*)
      (prog1 (gethash id *seen-wraps*)
        (when (> (hash-table-count *seen-wraps*) 4096) (clrhash *seen-wraps*))
        (setf (gethash id *seen-wraps*) t)))))

(defun %private-ip-p (ip)
  "RFC 1918 / link-local / CGNAT — an address only reachable from the same side of
   a NAT as whoever offered it."
  (flet ((second-octet (start)
           (ignore-errors (parse-integer ip :start start :end (position #\. ip :start start)))))
    (and (stringp ip)
         (or (eql 0 (search "10." ip))
             (eql 0 (search "192.168." ip))
             (eql 0 (search "169.254." ip))
             (let ((n (and (eql 0 (search "172." ip)) (second-octet 4))))
               (and n (<= 16 n 31)))
             (let ((n (and (eql 0 (search "100." ip)) (second-octet 4))))
               (and n (<= 64 n 127)))))))

(defun process-offer (offer-sdp on-answer &key pub (at 0))
  "Answer an SDP OFFER on *NET-LOOP*: retire PUB's previous session, gather (srflx + TURN relay,
concurrently), start this session, and call ON-ANSWER with the answer SDP -- or with NIL when the
offer is ignored (older than the live session).  Runs on the loop's thread; returns at once.  PUB
is the offering terminal, whose previous session is retired first -- before we allocate, so its
relay port is free for reuse."
  (let* ((probe (parse-sdp offer-sdp))
         (ufrag (sdp-ice-ufrag probe))
         (dup (and pub ufrag
                   (let ((s (bt:with-lock-held (*live-lock*) (gethash pub *live*))))
                     (and s (equal ufrag (sess-ufrag s)) s)))))
    (when dup
      (format t "~&@@ duplicate offer from ~a... (ufrag ~a) — re-sending the same answer~%"
              (subseq pub 0 8) ufrag)
      (finish-output)
      (return-from process-offer (funcall on-answer (sess-answer dup)))))
  ;; Supersede only for an offer at least as new as the live one.  Without this a replay retires a
  ;; live session; with it, an out-of-order replay is simply ignored.
  (when pub
    (let ((live (bt:with-lock-held (*live-lock*) (gethash pub *live*))))
      (cond ((null live) nil)
            ((>= at (sess-at live)) (retire-session pub))
            (t (format t "~&@@ ignoring offer older than the live session for ~a... (~a < ~a)~%"
                       (subseq pub 0 8) at (sess-at live))
               (finish-output)
               (return-from process-offer (funcall on-answer nil))))))
  (let* ((offer (parse-sdp offer-sdp))
         (agent (make-ice :local-ip (uiop:getenv "ICE_LOCAL_IP")))
         (conn  (webrtc-dtls-setup agent :remote-fingerprint (sdp-fingerprint offer))))
    (ice-answer-on-loop
     agent offer *net-loop*
     (lambda (answer)
       ;; A missing relay candidate is THE failure that kills cellular: without it a hard-NAT
       ;; peer has no pairable path at all, and the symptom appears minutes later at the far end.
       ;; The Allocate already retransmitted for its whole timeout; say so loudly and count it.
       (when (and (uiop:getenv "TURN_SERVER") (null (ice-agent-relay-ip agent)))
         (incf *no-relay-count*)
         (setf *last-error* "no relay candidate (cellular peers cannot pair)")
         (format t "~&@@ ERROR no relay candidate: a hard-NAT peer WILL fail to connect~%")
         (finish-output))
       (format t "~&@@ ice: srflx=~a:~a relay=~a:~a  peer-cands=~a~%"
               (ice-agent-srflx-ip agent) (ice-agent-srflx-port agent)
               (ice-agent-relay-ip agent) (ice-agent-relay-port agent)
               (length (ice-agent-remote-candidates agent)))
       ;; A COUNT of peer candidates says nothing about whether any is reachable, so
       ;; "ice failed" has no next question.  What decides it is whether the peer
       ;; offered an address on OUR network: if it did, a host pair should work and
       ;; the fault is local; if every candidate is public, the phone is elsewhere
       ;; and only a relay will ever pair.  Say which.
       (let* ((cands (ice-agent-remote-candidates agent))
              (ips (remove-duplicates (mapcar #'ice-candidate-ip cands) :test #'equal))
              (ours (ice-agent-local-ip agent))
              (prefix (and (stringp ours)
                           (let ((d (position #\. ours :from-end t)))
                             (and d (subseq ours 0 (1+ d))))))
              (same-net (and prefix (remove-if-not (lambda (ip) (eql 0 (search prefix ip))) ips)))
              (mdns (remove-if-not (lambda (ip) (search ".local" ip)) ips))
              (private (remove-if-not #'%private-ip-p ips))
              (public (set-difference (remove-if #'%private-ip-p ips) mdns :test #'equal)))
         (format t "@@ peer: ~d addresses — ~d private, ~d public~@[, ~d mDNS~]~
                    ~@[; on our /24: ~{~a~^ ~}~]~%"
                 (length ips) (length private) (length public)
                 (and mdns (length mdns)) same-net)
         (unless same-net
           (format t "@@ peer: nothing on ~a0/24 — no host pair is possible; this needs a relay~%"
                   (or prefix "our network")))
         ;; An mDNS name is not an address: browsers replace host candidates with
         ;; random .local hostnames for privacy, and they resolve only by multicast
         ;; DNS on the peer's own link.  They are counted apart from "public" because
         ;; we cannot dial one, and TURN cannot be given a permission for one: that is
         ;; how an allocated relay still pairs with nothing.
         (when mdns
           (format t "@@ peer: ~d mDNS .local names — unresolvable here, and TURN cannot~%~
                      @@ peer: hold a permission for a name, so those cannot pair~%"
                   (length mdns)))
         (when public
           (format t "@@ peer: routable ~{~a~^ ~}~%"
                   (subseq public 0 (min 4 (length public)))))
         ;; The candidate TYPES are what say whether the phone gathered at all: only
         ;; host means its own STUN/TURN never answered (or the offer was sent before
         ;; gathering finished), and no amount of relay on our side fixes that.
         (let ((types (make-hash-table :test 'equal)))
           (dolist (c cands)
             (incf (gethash (or (ice-candidate-type c) "?") types 0)))
           (format t "@@ peer: types~{ ~a~}~%"
                   (let (acc) (maphash (lambda (k v) (push (format nil "~a=~d" k v) acc)) types) acc))
           (unless (or (gethash "srflx" types) (gethash "relay" types))
             (format t "@@ peer: no srflx and no relay from the phone — it gathered only host~%~
                        @@ peer: candidates, so nothing it offered is reachable from here~%")))
         (finish-output))
       (ice-start-checks-on-loop agent)                        ; punch our NAT toward the phone
       (setf *video-pt*                                        ; VP8 pt from the offer, if it wants video
             (let ((v (find "video" (sdp-media offer) :key #'sdp-media-type :test #'string=)))
               (and v (sdp-media-codec-pt v "VP8"))))
       (when pub
         (bt:with-lock-held (*live-lock*)
           (setf (gethash pub *live*)
                 (make-sess :ufrag (sdp-ice-ufrag offer) :agent agent :answer answer :at at))))
       (run-session conn agent :pub pub)
       (funcall on-answer answer))
     :fingerprint (dtls-conn-fingerprint conn)
     :gather-srflx t                                          ; advertise our public mapping
     ;; a plist -> the relay gatherer's keys: a longer timeout so the Allocate reliably
     ;; completes (2s was racy under load)
     :gather-relay (and (uiop:getenv "TURN_SERVER") (list :timeout 6.0)))
    nil))

;;; ---- the outbox: work the network loop hands back to the relay thread ---------
;;; The relays belong to the thread that pumps them (on modus there are no reader threads: whoever
;;; calls PUMP services them), so a publish is made there and nowhere else.
(defvar *outbox* '())
(defvar *outbox-lock* (bt:make-lock "gateway outbox"))
(defun %outbox-push (fn) (bt:with-lock-held (*outbox-lock*) (push fn *outbox*)) t)
(defun %outbox-drain ()
  (let ((fns (bt:with-lock-held (*outbox-lock*) (prog1 (reverse *outbox*) (setf *outbox* '())))))
    (dolist (fn fns)
      (handler-case (funcall fn)
        (error (e) (format t "~&@@ outbox error: ~a~%" e) (finish-output))))))

;;; ---- Nostr signaling loop --------------------------------------------------
;;; A FUNCTION, so a board can start it when its network and identity are up.  The desktop
;;; gateway still starts it as this file loads (the end of the file), which is how kiln runs it.
(defparameter *offer-backlog* 20
  "How many stored gift wraps to ask the relays for at subscription.  Every one is unwrapped (two
NIP-44 decryptions and a signature check) before a fresh offer behind it is seen: nothing on a
desktop, seconds EACH on a Pi Zero, so a box with a history answered its next phone minutes
late.  A gift wrap's created_at is randomised up to two days back, so time cuts the backlog only
to that window (the :SINCE below); the board also asks for fewer (kiln boot/zero-gateway.lisp).")

(defvar *on-ready* nil
  "Called once, with no arguments, when the gateway can answer a live offer: the first relay has
sent its stored set (EOSE) and, every event being handled inline in the pump, that set has been
unwrapped.  Or after *READY-TIMEOUT* seconds with no EOSE, so one dead relay cannot hold it.  A
board sends its owner's login link from here: a link DM'd before this point is a phone offering to
a box that is not listening yet, or is still unwrapping old wraps ahead of it.")

(defparameter *ready-timeout* 120)

(defvar *ready-fired* nil)

(defun %gateway-ready ()
  (unless *ready-fired*
    (setf *ready-fired* t)
    (format t "~&@@ ready: answering live offers~%")
    (finish-output)
    (when *on-ready*
      (handler-case (funcall *on-ready*)
        (error (e) (format t "~&@@ ready hook failed: ~a~%" e) (finish-output))))))

(defvar *gateway-pool* nil "The relays of the gateway START-NOSTR-GATEWAY started, for STOP-NOSTR-GATEWAY.")

(defun stop-nostr-gateway ()
 "Off: every live session closed, and the relays the offers came by.  For a host that turns the
gateway itself (START-NOSTR-GATEWAY :STEP) and from now on does not call the step.  The network
loop gets a few last turns for what the closes left to it.  A peer is not told (WEBRTC-CLOSE-ON-LOOP
sends no ABORT): it hears nothing more, and gives up when its own patience ends."
 (dolist (pub (bt:with-lock-held (*live-lock*)
                (loop for k being the hash-keys of *live* collect k)))
   (ignore-errors (retire-session pub :why "remote access turned off")))
 (when *net-loop*
   (unless *net-loop-thread*
     (dotimes (i 20) (ignore-errors (%turn-net-loop *net-loop* 0.01)))))
 (when *gateway-pool*
   (ignore-errors (cl-nostr.pool:close-pool *gateway-pool*))
   (setf *gateway-pool* nil))
 t)

(defun start-nostr-gateway (&key step)
 "Answer this box's gift-wrapped offers.  Runs until the process ends -- or, with STEP, sets up and
returns a function of no arguments that does one pass of that loop without waiting (the relays
pumped, the network loop turned once, answers published): for a host with no thread to give it,
which calls it from its own loop -- the ThinkPad's desk, once a frame."
 (setf *ready-fired* nil)
 (unless *box-secret* (setf *box-secret* (%read-box-secret)))
 ;; NO VIDEO PROMISED WITHOUT A VIDEO SENDER: without the media stack the answer's video m-line
 ;; is inactive, so the browser shows the RFB view instead of waiting on a track (webrtc-data
 ;; *ANSWER-VIDEO*).  This was the RFB-mode `stall': the desktop was arriving all along.
 (setf webrtc-data::*answer-video* (%media-p))
 ;; every session runs on the network loop -- made here, with its thread, unless the host
 ;; (a board's boot) already made one
 (ensure-net-loop)
 (let* ((kp      (cl-nostr.keys:keypair-from-secret *box-secret*))
       (box-pub (cl-nostr.keys:public-hex kp))
       (box-npub (ignore-errors (cl-nostr.bech32:npub-encode (cl-nostr.keys:public-key-of-secret *box-secret*))))
       (pool    (setf *gateway-pool* (cl-nostr.pool:make-pool *relays*))))
  (format t "~&@@ nostr gateway  (glass ~a)~%"
          (glass:endpoint-string :host *glass-host* :port *glass-port*))
  (format t "@@ box npub:   ~a~%" (or box-npub "(npub encode failed; use hex)"))
  (format t "@@ box pubkey: ~a~%" box-pub)
  (when box-npub
    (format t "@@ share URL:  https://~a.nsite.lol/?relays=~{~a~^,~}#~a~%"
            (or (uiop:getenv "NSITE_NPUB")
                "npub1ajvjnhgcmdxkng22lzsh22qvl63es78gk6p9mwksepju974teguq4l4evc")
            *relays* box-npub))
  ;; ASK THE DESKTOP WHO IT IS, ONCE, AT STARTUP.  Not because anything here needs the answer —
  ;; every admission asks again — but because this is where "nobody can connect" is diagnosed, and
  ;; a gateway that refuses every offer for an hour without ever having said the service was down
  ;; is the failure mode that makes fail-closed a bad idea.  It is a report, not a gate: the
  ;; gateway starts either way, and the desktop may simply not be up yet.
  (let ((posture (if (%local-admission)
                       (multiple-value-bind (st pl) (%admission-ask :ping) (and (eq st :ok) pl))
                       (glass:admission-ping :host *admission-host* :port *admission-port*))))
    (if posture
        (progn
          (format t "@@ admission:  ~a — ~a enrolled, ~a allowed, device ttl ~ah~%"
                  (glass:endpoint-string :host *admission-host* :port *admission-port*)
                  (getf posture :devices) (getf posture :allow)
                  (round (or (ignore-errors (parse-integer (getf posture :ttl))) 86400) 3600))
          (setf *devices-known* (or (ignore-errors (parse-integer (getf posture :devices))) 0))
          (unless (equal (string-downcase (getf posture :box)) (string-downcase box-pub))
            ;; A DIFFERENT BOX SECRET ON THE TWO SIDES.  Codes minted there will not verify... they
            ;; will, in fact, verify there and only there — but the npub a link names is OURS, so a
            ;; person would be sent to a box that is not the one holding their credential.  Loud,
            ;; and not fatal, because the desktop is what people are trying to reach.
            (format t "@@ WARNING:   the desktop's box key is ~a, ours is ~a — the secret is~%~
                       @@            SHARED by design; these disagreeing means one of the two~%~
                       @@            launchers has a different NOSTR_SEC.~%"
                    (subseq (or (getf posture :box) "?") 0 12) (subseq box-pub 0 12))))
        (format t "@@ admission:  ~a NOT ANSWERING — every offer will be REFUSED until it is.~%~
                   @@            The desktop owns the enrolment store (:glass/nostr); this~%~
                   @@            gateway keeps no copy.  Nothing a peer wants is up either.~%"
                (glass:endpoint-string :host *admission-host* :port *admission-port*)))
    (finish-output))
  (format t "@@ relays:     ~a~%" *relays*)
  (format t "@@ login-link: $LISP --script login-link.lisp <npub|email> [ttl]  (DMs a code)~%")
  ;; Said out loud, because "the box stopped answering `link'" is otherwise diagnosed here, in the
  ;; process that no longer has the answer.  The DM surface is the DESKTOP's; this process answers
  ;; offers and nothing else.
  (format t "@@ commands:   answered by the DESKTOP (glass :glass/nostr), not by this process~%")
  ;; Printed ONLY when the channel is enabled, so a gateway that is not offering it logs exactly
  ;; what it logged before — the banner is the last place a "changes nothing" claim could leak.
  (when *warp-channel-enabled*
    (format t "@@ warp:       stream ~a, ~a B/pass at ~a Hz (device manager)~%"
            +warp-stream-id+ *warp-budget* *warp-hz*))
  (when *payload-channel-enabled*
    (format t "@@ payload:    stream ~a, ~a (client served from disk, ~a B/chunk)~%"
            +payload-stream-id+ *payload-file* *payload-chunk*))
  (finish-output)
  (cl-nostr.pool:pool-subscribe
   pool
   ;; :limit caps the initial backlog — this box pubkey has days of old gift-wraps on the
   ;; relays; live offers still stream after EOSE.  The pool now keepalives + reconnects, so
   ;; the subscription no longer dies on an idle relay drop.
   ;; :SINCE drops the rest at the relay: only the last 48 hours, the customary NIP-59 window
   ;; (a wrap is back-dated by up to two days, so a live one is always inside it).  Anything
   ;; older holds an offer we would only decrypt to ignore — and on a Zero each decrypt is
   ;; seconds: a box with history spent its first ten minutes unwrapping last week's offers
   ;; while the phone's live one waited behind them.
   (list (cl-nostr.filter:make-filter :kinds '(1059) :tags (list (cons "p" (list box-pub)))
                                      :since (- (%unix-now) 172800)
                                      :limit *offer-backlog*))
   :on-eose (lambda (relay) (declare (ignore relay)) (%gateway-ready))
   :on-event
   (lambda (wrap relay)
     (declare (ignore relay))
     (handler-case
         ;; Guard 1: have we already handled this exact wrap?  Catches both the 3-relay fan-out and
         ;; every backlog re-delivery after a relay reconnect.
         (if (wrap-seen-p (ignore-errors (cl-nostr.event:event-id wrap)))
             nil
         (multiple-value-bind (payload phone-pub rumor-at) (cl-nostr.nip59:unwrap-giftwrap kp wrap)
           (multiple-value-bind (offer-sdp code) (parse-offer payload)
             (cond
               ;; Guard 2: an offer older than *OFFER-MAX-AGE* names a PeerConnection that is long
               ;; gone.  Answering it cannot succeed and can only disturb a live session.
               ((and (stringp offer-sdp) (search "m=application" offer-sdp)
                     (plusp rumor-at)
                     (> (- (%unix-now) rumor-at) *offer-max-age*))
                (format t "~&@@ stale offer from ~a... (~ds old) — ignored~%"
                        (subseq phone-pub 0 8) (- (%unix-now) rumor-at))
                (finish-output))
               ((and (stringp offer-sdp) (search "m=application" offer-sdp))   ; a data-channel offer
                ;; WHO MAY CONNECT IS THE DESKTOP'S ANSWER.  Three ways in, with deliberately
                ;; different lifetimes — a code (a magic link, valid for its own TTL, and it
                ;; authorises independently of the allowlist), the allowlist (permanent), or an
                ;; enrolment (a browser admitted earlier on a code, renewed by use and lapsing
                ;; without it) — and all three are decided over there, in one round trip, along
                ;; with the enrolment and the renewal token.  See ASK-ADMISSION: no answer refuses.
                (multiple-value-bind (via renewal expires) (ask-admission phone-pub code)
                  (cond
                    ((null via)
                     ;; RENEWAL carries the reason here: :absent / :bad / :expired from the desktop,
                     ;; or :unreachable, which ASK-ADMISSION has already said out loud.
                     (format t "~&@@ DENIED ~a... — ~(~a~)~%" (subseq phone-pub 0 8) renewal)
                     (finish-output))
                    (t
                     (format t "~&@@ offer from ~a... (via ~(~a~)) -> answering~%"
                             (subseq phone-pub 0 8) via)
                     (finish-output)
                     ;; THE LOOP ANSWERS; THIS THREAD PUBLISHES.  The session is the network loop's
                     ;; (gathering, ICE, DTLS, SCTP), but the relays are this thread's, so the
                     ;; answer comes back through the outbox, which the pump below drains.
                     (cl-transport.loop:post
                      *net-loop*
                      (lambda ()
                        (process-offer
                         offer-sdp
                         (lambda (answer)
                           (%outbox-push
                            (lambda ()
                     (let* (;; NIL means the offer was ignored (older than the live session) — there
                            ;; is nothing to reply with, and replying NIL would hand the phone a
                            ;; malformed answer.
                            (skip (null answer))
                            ;; RENEW: a client that authenticated with a code, or as an enrolled
                            ;; terminal, gets a fresh one back with the answer, so simply
                            ;; reconnecting before it expires keeps the credential alive and a
                            ;; dropped session never needs a new magic link.  Renewal rides the
                            ;; exchange that already proved who they are — no new message type and
                            ;; no new crypto — and the token was MINTED BY THE DESKTOP, in the same
                            ;; call that admitted them, because the desktop holds the store the
                            ;; credential is a credential against.  An allowlisted owner gets one
                            ;; too, on a second call ASK-ADMISSION makes for exactly that case and
                            ;; explains there — the browser they signed in from holds a device key,
                            ;; not their npub, and without a bearer code it would be back at the
                            ;; signer on the next load.
                            ;; ALWAYS an envelope, and it carries the OFFER'S ICE UFRAG back.  A
                            ;; gift-wrapped answer lives on the relays forever, and the phone's
                            ;; subscription has no since/limit — so on the next connection the relays
                            ;; replay every old answer and the page applies whichever arrives first.
                            ;; Its checks then run against a dead allocation and ICE fails with no
                            ;; pair, while this box logs a perfectly good answer nobody used.  The
                            ;; ufrag is minted per PeerConnection, so echoing it lets the phone tell
                            ;; OUR answer from a ghost of one.  Old backlog answers have no ufrag
                            ;; field at all, which is exactly how they get rejected.
                            (payload (let ((ht (make-hash-table :test 'equal)))
                                       (setf (gethash "sdp" ht) answer
                                             (gethash "ufrag" ht)
                                             (ignore-errors (sdp-ice-ufrag (parse-sdp offer-sdp))))
                                       (when renewal (setf (gethash "code" ht) renewal))
                                       ;; WHEN THIS ENROLMENT RUNS OUT, from the desktop that
                                       ;; decided it.  The client stores it against this box and
                                       ;; can then tell, at its next cold load and before it has
                                       ;; spoken to anybody, whether the credential it is about to
                                       ;; offer is one this box still honours — which a denial,
                                       ;; being silence, can never tell it.  Absent from the
                                       ;; envelope when the desktop did not say, and the client
                                       ;; treats absence as "no better than the guess I had".
                                       (when expires (setf (gethash "expires" ht) expires))
                                       (json-simple:stringify ht)))
                            (reply  (and (not skip)
                                         (cl-nostr.nip59:build-giftwrap kp phone-pub payload
                                                                        :after rumor-at))))
                       (when reply (cl-nostr.pool:pool-publish pool reply))
                       (format t "@@ answer gift-wrapped -> ~a...~%" (subseq phone-pub 0 8))
                       (finish-output)))))
                         :pub phone-pub :at rumor-at)))))))
               ;; ---- anything that is not an offer ----
               ;; A command DM lands here, and this file does NOTHING with it: the desktop's
               ;; :glass/nostr bot is subscribed to the same box pubkey for the same kind and is
               ;; the one that answers.  Replying here as well would send every `link' TWO magic
               ;; links, minted by two processes, in two DMs — which is why removing this branch
               ;; was a condition of adding that one and not a separate tidy-up.
               ;;
               ;; It stays a CLAUSE rather than becoming an absent one so the shape of the dispatch
               ;; still says what happens to a DM that is not an offer: nothing, silently, which is
               ;; also what happens to somebody's chatter and to a relay's backlog.
               (t nil)))))
       (error (e) (format t "~&@@ signal error: ~a~%" e) (finish-output)))))
  (format t "@@ subscribed; waiting for gift-wrapped offers~%")
  (finish-output)
  ;; the DTLS identity now, not between the first phone's offer and its answer (~4 s on a board)
  (webrtc-identity)
  ;; PUMP, not SLEEP: on modus cl-nostr has no reader threads -- every open relay (this pool's
  ;; and the desktop's DM bot's) is serviced by whoever calls PUMP, and nobody else did, so no
  ;; offer ever reached the handler above.  On SBCL it sleeps, which is what this did.
  (let ((deadline (+ (get-universal-time) *ready-timeout*)))
    ;; A SHORT pump: the answer waits in the outbox until this returns, and a 5 s pump held a
    ;; ready answer for up to 5 s (13 s under load) on a board.
    ;; WAIT-STEP is the relay pump on modus (the loop's turns too, without a loop thread) and a
    ;; sleep where relays have reader threads.
    (flet ((pass (wait)
             (cl-nostr.util:wait-step wait)
             (%outbox-drain)
             (when (> (get-universal-time) deadline) (%gateway-ready))))
      (if step
          (lambda () (pass 0))
          (loop (pass 0.25)))))))

;; The desktop gateway: loading this file is starting it (kiln, gw-keepalive.sh) -- unless the
;; launcher configures first and starts it itself (:GLASS-WEBRTC-NO-AUTOSTART; hosted-card's
;; card-gateway.lisp with CARD_VIDEO), as the lean gateway always does.
(unless (or (%lean-p) (member :glass-webrtc-no-autostart *features*)) (start-nostr-gateway))
