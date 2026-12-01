;;;; nsite-url.lisp — the `nsite-url' command: the shareable glass-over-WebRTC URL for a box.
;;;;
;;;;   bin/nsite-url <box-npub | 64-hex | name@domain>
;;;;
;;;; The backend (box) npub is placed in the URL's #hash fragment, which the nsite
;;;; gateway never receives (it's client-only) — so the signaling target stays out of
;;;; server logs.  A NIP-05 address (name@domain) is resolved to its pubkey first, so
;;;; you can hand this an email.  Override the hosting nsite with NSITE_NPUB=npub1<site>.
;;;;
;;;; MAIN takes the argument list and RETURNS an exit code; it never quits.  bin/nsite-url
;;;; quits with what it returns, and the tests call it in the image.

(defpackage #:glass-webrtc.nsite-url
  (:use #:cl)
  (:export #:main #:usage #:arg->npub))

(in-package #:glass-webrtc.nsite-url)

(defparameter *default-site* "npub1ajvjnhgcmdxkng22lzsh22qvl63es78gk6p9mwksepju974teguq4l4evc"
  "The nsite that hosts the phone's page, unless NSITE_NPUB names another.")

(defun usage (stream)
  (format stream "usage: nsite-url <box-npub | 64-hex | name@domain>

Print the shareable glass-over-WebRTC URL for a box.  The box's npub goes in the
URL's #fragment, which the nsite gateway never sees.  A NIP-05 address is resolved
to its pubkey first (that one lookup reaches the network).

options:
  -h, --help     this text

environment:
  NSITE_NPUB     the hosting nsite's npub (default: ~a)
  LISP           the Lisp bin/nsite-url runs on (default: sbcl)
" *default-site*))

(defun arg->npub (s)
  "Coerce S (npub / hex / NIP-05 email) to an npub string."
  (cond ((cl-nostr.nip05:nip05-address-p s)
         (let ((hex (cl-nostr.nip05:resolve-pubkey s)))
           (unless hex (error "NIP-05 ~a did not resolve to a pubkey" s))
           (cl-nostr.bech32:npub-encode hex)))
        ((and (>= (length s) 4) (string-equal (subseq s 0 4) "npub")) s)
        (t (cl-nostr.bech32:npub-encode (string-downcase s)))))     ; 64-hex

(defun main (args)
  (cond ((intersection args '("-h" "--help") :test #'string=)
         (usage *standard-output*) 0)
        ((or (/= (length args) 1) (string= "-" (first args) :end2 (min 1 (length (first args)))))
         (format *error-output* "nsite-url: expected one box identity, got ~:[nothing~;~:*~{~s~^ ~}~]~%~%" args)
         (usage *error-output*) 2)
        (t (let ((site (or (uiop:getenv "NSITE_NPUB") *default-site*)))
             (handler-case
                 (progn (format t "https://~a.nsite.lol/#~a~%" site (arg->npub (first args))) 0)
               (error (e) (format *error-output* "nsite-url: ~a~%" e) 1))))))
