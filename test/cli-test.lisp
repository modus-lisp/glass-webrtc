;;;; test/cli-test.lisp — the commands' argument handling, in the image.
;;;;
;;;; Calls each command's MAIN the way bin/NAME does, minus the process: nothing reaches the
;;;; network, because every case here returns before it would.

(defpackage #:glass-webrtc/cli-test (:use #:cl) (:export #:run))
(in-package #:glass-webrtc/cli-test)

(defun call (main &rest args)
  "MAIN on ARGS => (values exit-code stdout stderr)."
  (let* ((err (make-string-output-stream))
         (code nil)
         (out (with-output-to-string (*standard-output*)
                (let ((*error-output* err)) (setf code (funcall main args))))))
    (values code out (get-output-stream-string err))))

(defun run ()
  (let ((fails 0))
    (flet ((check (name ok) (format t "  ~:[FAIL~;ok  ~]  ~a~%" ok name) (unless ok (incf fails))))
      (loop for (name main . bad) in `(("nsite-url" ,#'glass-webrtc.nsite-url:main () ("a" "b") ("--frobnicate"))
                                       ("check-deploy" ,#'glass-webrtc.check-deploy:main ("a" "b") ("--frobnicate")))
            do (format t "~&=== ~a command ===~%" name)
               (dolist (flag '("--help" "-h"))
                 (multiple-value-bind (code out) (call main flag)
                   (check (format nil "~a ~a: usage on stdout, exit 0" name flag)
                          (and (eql code 0) (search (format nil "usage: ~a" name) out)))))
               (dolist (args bad)
                 (multiple-value-bind (code out err) (apply #'call main args)
                   (check (format nil "~a ~{~a~^ ~}: usage on stderr, exit 2" name args)
                          (and (eql code 2) (string= out "") (search (format nil "usage: ~a" name) err))))))
      ;; the one case that runs: a hex key needs no lookup
      (multiple-value-bind (code out)
          (call #'glass-webrtc.nsite-url:main (make-string 64 :initial-element #\0))
        (check "nsite-url HEX: an npub URL on stdout, exit 0"
               (and (eql code 0) (search ".nsite.lol/#npub1" out)))))
    (when (plusp fails) (error "glass-webrtc commands: ~d failures" fails))
    t))
