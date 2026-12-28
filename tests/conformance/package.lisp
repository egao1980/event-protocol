(defpackage #:event-protocol/conformance
  (:use #:cl #:rove #:rove-fixtures #:event-protocol #:event-protocol/promises)
  (:shadowing-import-from #:event-protocol #:run)
  (:export #:*test-backend-maker*))
(in-package #:event-protocol/conformance)

(defvar *test-backend-maker* nil
  "Thunk → EVENT-BACKEND for the current conformance run.")

(deffixture test-backend ()
  "A fresh backend from *TEST-BACKEND-MAKER*."
  (yield (funcall *test-backend-maker*)))

(deffixture test-loop (test-backend)
  "A fresh loop for TEST-BACKEND, closed on exit."
  (let ((loop (make-event-loop test-backend)))
    (yield loop)
    (close-event-loop test-backend loop)))

(defun %now ()
  (/ (get-internal-real-time) internal-time-units-per-second))

(defun %flag-within (box seconds)
  "True once (CAR BOX) is set; NIL after SECONDS."
  (loop repeat (ceiling seconds 0.01)
        thereis (car box)
        do (sleep 0.01)))

(defun %in-thread (name function)
  (stack-concurrency:make-thread function :name name))

(defun %join-within (thread seconds)
  "The value of THREAD, or :TIMEOUT after SECONDS: a hang fails, never blocks."
  (handler-case (stack-concurrency:join-thread thread :timeout seconds)
    (stack-concurrency:join-timeout () :timeout)))

(defun %call-with-schedulers (function)
  "Call FUNCTION with a name and a function (backend loop callback) for each way to
get a callback on a loop."
  (funcall function "sleep*"
           (lambda (backend loop callback) (sleep* backend loop 0.001 :callback callback)))
  (funcall function "defer" #'defer)
  (funcall function "wake-call" #'wake-call)
  (unless (%skip-unix-pipe)
    (let ((fds '()))
      (unwind-protect
           (funcall function "register-io"
                    (lambda (backend loop callback)
                      (multiple-value-bind (in out) (%unix-pipe)
                        (setf fds (list* in out fds))
                        (let (handle)
                          (setf handle
                                (register-io backend loop out :write
                                             (lambda (&rest status)
                                               (declare (ignore status))
                                               (cancel backend handle)
                                               (funcall callback))))))))
        (mapc #'%close-fd fds)))))
