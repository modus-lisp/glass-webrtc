;;;; test/suite.lisp — what bin/test runs: the commands' argument handling in the image, then
;;;; the standalone test scripts, each in a fresh image.
;;;;
;;;; The *-test.lisp scripts at the top of the repo are programs: each loads what it needs,
;;;; checks at top level, and exits with its verdict.  Two start a gateway on a loopback port
;;;; and several share names, so they run as written -- one process each, through
;;;; test/script.lisp, on $LISP -- four at a time, and the suite fails if any exits non-zero.
;;;; This system depends on what they load, so the parent compiles it once and the children
;;;; only load fasls.
;;;;
;;;; ICE_LOCAL_IP is pinned to 127.0.0.1 for the children (unless already set): the gateway
;;;; tests dial it from loopback, and the gateway's own guess is the address of the route to
;;;; 8.8.8.8, which a host firewall may hold.
;;;;
;;;; Not here, and run by hand: t/signin.sh, t/linkcond.sh and t/dial-e2e.py (a relay, a TURN
;;;; server, a card and a browser), hosted-card/card-site-test.sh and card-apps-test.lisp (a
;;;; whole card, a voice model), and netsim/.  *KNOWN-FAILING* are printed on every run until
;;;; they are fixed.

(defpackage #:glass-webrtc/suite (:use #:cl) (:export #:run #:*scripts* #:*known-failing*))
(in-package #:glass-webrtc/suite)

(defparameter *scripts*
  ;; slowest first, so the pool finishes together
  '("gateway-bridge-test" "gateway-http-test" "warp-channel-test" "auto-mode-test"
    "in-process-glass-test" "pointer-channel-test")
  "Scripts, relative to the repo, without .lisp.  Each exits 0 only if all its checks passed.")

(defparameter *known-failing*
  '(("payload-channel-test" . "garbage now answers a fresh peer, not the NIL state; and it looks for a LOAD by MERGE-PATHNAMES that is by SYSTEM-RELATIVE-PATHNAME now")
    ("admission-test" . "gateway-nostr.lisp's text no longer shows an unguarded RFB bridge, and it wants a live .glass-devices")
    ("unix-socket-test" . "uses Linux's `ss'; gateway-nostr.lisp compiles with a new warning"))
  "Scripts that fail today, with what fails.  Not run; listed so nobody forgets them.")

(defparameter *parallel* 4)

(defparameter *script-seconds*
  (or (ignore-errors (parse-integer (uiop:getenv "GLASS_WEBRTC_TEST_TIMEOUT"))) 300)
  "A script still running after this many seconds is killed and counted as a failure: a
hang must fail the suite, not stall it.  GLASS_WEBRTC_TEST_TIMEOUT moves it.")

(defun repo-file (name) (asdf:system-relative-pathname "glass-webrtc" (format nil "~a.lisp" name)))

(defun tail (path n)
  (let ((lines (ignore-errors (uiop:read-file-lines path))))
    (nthcdr (max 0 (- (length lines) n)) lines)))

(defun run-scripts ()
  (let* ((lisp (or (uiop:getenv "LISP") "sbcl"))
         (runner (namestring (repo-file "test/script")))
         (tmp (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "glass-webrtc-suite-~d/" (random 1000000 (make-random-state t)))
                                (uiop:temporary-directory))))
         (queue (copy-list *scripts*))
         (running '())
         (fails '()))
    (ensure-directories-exist tmp)
    (unless (uiop:getenv "ICE_LOCAL_IP") (setf (uiop:getenv "ICE_LOCAL_IP") "127.0.0.1"))
    (format t "~&=== ~d scripts, ~d at a time, on ~a ===~%" (length *scripts*) *parallel* lisp)
    (finish-output)
    (flet ((start (name)
             (let ((log (merge-pathnames (format nil "~a.log" (substitute #\- #\/ name)) tmp)))
               (list name log
                     (get-universal-time)
                     (uiop:launch-program (list lisp "--script" runner (namestring (repo-file name)))
                                          :input nil :output log :error-output :output
                                          :if-output-exists :supersede))))
           (finish (name log code)
             (format t "  ~:[FAIL~;ok  ~]  ~a~:[ (~a)~;~*~]~%" (eql code 0) name (eql code 0)
                     (if (integerp code) (format nil "exit ~a" code) code))
             (unless (eql code 0)
               (push name fails)
               ;; every FAIL line, wherever it is -- a script's tail is its summary, and the
               ;; checks that failed are usually above it -- then the tail for the verdict
               (let ((lines (ignore-errors (uiop:read-file-lines log))))
                 (dolist (l (remove-if-not (lambda (l) (search "FAIL" l)) lines))
                   (format t "        ! ~a~%" l)))
               (dolist (l (tail log 15)) (format t "        | ~a~%" l)))
             (finish-output)))
      (loop while (or queue running)
            do (loop while (and queue (< (length running) *parallel*))
                     do (push (start (pop queue)) running))
               (let ((done (find-if-not (lambda (r) (uiop:process-alive-p (fourth r))) running))
                     (hung (find-if (lambda (r) (> (- (get-universal-time) (third r)) *script-seconds*))
                                    running)))
                 (cond (done
                        (setf running (remove done running))
                        (finish (first done) (second done) (uiop:wait-process (fourth done))))
                       (hung
                        (uiop:terminate-process (fourth hung) :urgent t)
                        (ignore-errors (uiop:wait-process (fourth hung)))
                        (setf running (remove hung running))
                        (finish (first hung) (second hung)
                                (format nil "killed: still running after ~ds" *script-seconds*)))
                       (t (sleep 0.1))))))
    (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore)
    (loop for (name . why) in *known-failing*
          do (format t "  skip  ~a (known failing: ~a)~%" name why))
    (when fails (error "failed: ~{~a~^, ~}" (reverse fails)))))

(defun run ()
  (uiop:symbol-call '#:glass-webrtc/cli-test '#:run)
  (run-scripts)
  t)
