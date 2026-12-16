(in-package #:event-protocol/promises/tests)

;;; #34: promises on many threads at once, each with its own loop.

(defun %promise-rounds (rounds)
  "One thread's work: its own loop, ROUNDS of defer / sleep / cancel.
   Returns (resolved . canceled) counts."
  (let* ((backend (make-instance 'null-backend))
         (loop (make-event-loop backend))
         (resolved 0)
         (canceled 0))
    (with-event-backend (backend)
      (dotimes (i rounds)
        (let ((d (defer-promise loop (lambda () i)))
              (s (sleep-promise loop 0))
              (c (sleep-promise loop 0)))
          (blackbird:attach d (lambda (v) (declare (ignore v)) (incf resolved)))
          (blackbird:attach s (lambda () (incf resolved)))
          (blackbird:catcher (blackbird:attach c (lambda () (error "not canceled")))
                             (event-canceled (e) (declare (ignore e)) (incf canceled)))
          (cancel-promise c)
          (run backend loop :stop-when-idle t))))
    (cons resolved canceled)))

(deftest promises-on-many-threads
  (let* ((threads 8)
         (rounds 2000)
         (workers (loop repeat threads
                        collect (stack-concurrency:make-thread
                                 (lambda ()
                                   (handler-case (%promise-rounds rounds)
                                     (serious-condition (c) c)))
                                 :name "promise-worker")))
         (results (mapcar #'stack-concurrency:join-thread workers)))
    (ok (every #'consp results)
        (format nil "no worker failed: ~{~A~^, ~}"
                (remove-if #'consp results)))
    (ok (every (lambda (r) (equal r (cons (* 2 rounds) rounds))) results)
        "every promise resolved or canceled once")))
