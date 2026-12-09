;;;; in-process-glass-test.lisp — a session bridged to a desktop IN THIS PROCESS, no socket.
;;;;
;;;;   $LISP --dynamic-space-size 2048 --non-interactive --load in-process-glass-test.lisp
;;;;
;;;; Where the desktop runs in the gateway's own process (the ThinkPad's bare-metal desk, vessel
;;;; src/zero-rfbs.lisp RFBS-ATTACH), *GLASS-IN-PROCESS* attaches it to a session through two
;;;; functions.  A stand-in desktop here echoes what it is sent, asking READY-P first; a caller
;;;; dials the nostr gateway's own session (PROCESS-OFFER, the signalling done in-process) and
;;;; sends bytes on the channel, which must come back.  Closing the caller must reach the
;;;; desktop's CLOSE.  Exits 0 iff all pass.

(require :asdf)
(asdf:initialize-source-registry)
(handler-bind ((warning #'muffle-warning))
  (let ((*standard-output* (make-broadcast-stream)))
    (asdf:load-system "glass-webrtc/nostr-lean")))   ; the lean gateway, as a bare-metal desk builds it

(defpackage #:gw-in-process-test (:use #:cl) (:local-nicknames (#:wd #:webrtc-data)
                                                               (#:lp #:cl-transport.loop)))
(in-package #:gw-in-process-test)

(defvar *checks* 0) (defvar *fails* 0)
(defun check (name ok &optional detail)
  (incf *checks*) (unless ok (incf *fails*))
  (format t "  ~:[FAIL~;ok  ~] ~a~@[   ~a~]~%" ok name detail) (finish-output))

(defvar *attached* 0)
(defvar *closed* 0)
(defvar *not-ready* 0)
(setf wd::*glass-in-process*
      (lambda (send ready-p)
        (incf *attached*)
        (values (lambda (bytes)
                  (if (funcall ready-p) (funcall send (copy-seq bytes)) (incf *not-ready*)))
                (lambda () (incf *closed*)))))

(format t "~&== glass-webrtc: a session bridged to a desktop in this process ==~%")
(defvar *loop* (wd::ensure-net-loop))

(defun answer-for (offer)
  "The gateway's answer to OFFER, from PROCESS-OFFER on its loop."
  (let ((answer nil) (done nil))
    (lp:post *loop* (lambda () (wd::process-offer offer (lambda (a) (setf answer a done t)))))
    (loop repeat 600 until done do (sleep 0.05))
    answer))

(let ((peer (handler-case
                (wd:connect-peer #'answer-for :local-ip "127.0.0.1" :channels '(("rfb")) :timeout 30.0)
              (error (e) (check "connect-peer through PROCESS-OFFER" nil (princ-to-string e)) nil))))
  (when peer
    (let* ((s (wd:rtc-channel-stream (wd:rtc-channel peer "rfb")))
           (msg (map '(vector (unsigned-byte 8)) #'char-code "RFB 003.008 through the desktop's functions"))
           (back (make-array (length msg) :element-type '(unsigned-byte 8))))
      (write-sequence msg s) (force-output s)
      (read-sequence back s)
      (check "the session attached the desktop once" (= *attached* 1) *attached*)
      (check "bytes on the channel reach the desktop and come back" (equalp back msg)
             (map 'string #'code-char back))
      (check "READY-P said yes to an idle channel" (zerop *not-ready*) *not-ready*))
    (wd:rtc-close peer)
    (check "the desktop's CLOSE ran when the caller went away"
           (loop repeat 200 thereis (progn (sleep 0.05) (= *closed* 1)))
           *closed*)))

(format t "~&checks: ~d   failures: ~d   => ~:[FAIL~;PASS~]~%" *checks* *fails* (zerop *fails*))
(finish-output)
(sb-ext:exit :code (if (zerop *fails*) 0 1) :abort t)
