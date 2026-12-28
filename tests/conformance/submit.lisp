(in-package #:event-protocol/conformance)

;;; asyncio run_in_executor — hop-off + hop-back via wake-call.

(deftest submit-callback-on-loop
  "THUNK off the loop thread; CALLBACK runs on LOOP (stop from hop-back)."
  (let ((seen nil)
        (on-loop nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (sleep* backend loop 0.4 :callback (lambda ()))
        (submit backend loop
                (lambda ()
                  (sleep 0.05)
                  42)
                :callback (lambda (v)
                            (push v seen)
                            (setf on-loop (eq *event-loop* loop))
                            (stop backend loop)))
        (run backend loop :stop-when-idle t)))
    (ok (equal seen '(42)))
    (ok on-loop)))

(deftest submit-error-callback-on-loop
  (let ((seen nil)
        (err (make-condition 'simple-error :format-control "submit-boom")))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (sleep* backend loop 0.4 :callback (lambda ()))
        (submit backend loop
                (lambda () (error err))
                :callback (lambda (v) (push (list :ok v) seen))
                :error-callback (lambda (e)
                                  (push (list :err e) seen)
                                  (stop backend loop)))
        (run backend loop :stop-when-idle t)))
    (ok (equal seen (list (list :err err))))))

(deftest submit-inline-executor
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        ;; Keep the loop alive: unref'd wake handles do not by themselves.
        (sleep* backend loop 0.4 :callback (lambda ()))
        (submit backend loop (lambda () :inline)
                :callback (lambda (v)
                            (push v seen)
                            (stop backend loop))
                :executor (lambda (fn) (funcall fn)))
        (run backend loop :stop-when-idle t)))
    (ok (equal seen '(:inline)))))

;;; SUBMIT and CLOSE-EVENT-LOOP (#61)

(defun %submit-threads ()
  (count-if (lambda (thread)
              (search "event-submit" (princ-to-string (stack-concurrency:thread-name thread))))
            (stack-concurrency:all-threads)))

(deftest submit-on-a-closed-loop-is-refused
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((ran (list nil))
          (before (%submit-threads)))
      (close-event-loop backend loop)
      (flet ((thunk () (setf (car ran) t)))
        (ok (signals (submit backend loop #'thunk) 'event-loop-error) "the default pool")
        (ok (signals (submit backend loop #'thunk :executor #'funcall) 'event-loop-error)
            "an executor"))
      (ok (not (%flag-within ran 0.3)) "the thunk did not run")
      (ok (<= (%submit-threads) before) "no pool was made"))))

(deftest first-submits-from-several-threads-share-one-pool
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let* ((go (list nil))
           (ran 0)                      ; loop thread only
           (threads
             (loop repeat 8
                   collect (%in-thread "submitter"
                                       (lambda ()
                                         (%flag-within go 5)
                                         (submit backend loop (lambda () (sleep 0.02))
                                                 :callback (lambda (value)
                                                             (declare (ignore value))
                                                             (incf ran))))))))
      (setf (car go) t)
      (dolist (thread threads) (%join-within thread 5))
      (run backend loop)
      (ok (= 8 ran) "every thunk ran")
      (close-event-loop backend loop)
      (ok (loop repeat 500
                thereis (zerop (%submit-threads))
                do (sleep 0.01))
          "the close ends every worker"))))

(deftest close-does-not-wait-for-a-running-submit
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((release (list nil))
          (started (list nil))
          (finished (list nil))
          (delivered nil))
      (unwind-protect
           (progn
             (submit backend loop
                     (lambda ()
                       (setf (car started) t)
                       (%flag-within release 10)
                       (setf (car finished) t)
                       :late)
                     :callback (lambda (value) (setf delivered (list :value value)))
                     :error-callback (lambda (e) (setf delivered (list :error e))))
             (ok (%flag-within started 5) "the thunk runs")
             (let ((start (%now)))
               (close-event-loop backend loop)
               (ok (< (- (%now) start) 5) "the close returns while it runs"))
             (setf (car release) t)
             (ok (%flag-within finished 5) "the thunk still finishes")
             (ok (loop repeat 500
                       thereis (zerop (%submit-threads))
                       do (sleep 0.01))
                 "its worker ends")
             (ok (null delivered) "its result is dropped"))
        (setf (car release) t)))))

(deftest late-submit-on-a-closed-loop-is-silent
  (dolist (thunk (list (lambda () :late) (lambda () (error "late"))))
    (dolist (callbacks (list '() (list :callback #'identity) (list :error-callback #'identity)))
      (with-fixtures ((backend test-backend) (loop test-loop))
        (let ((task nil))
          (apply #'submit backend loop thunk
                 :executor (lambda (function) (setf task function))
                 callbacks)
          (close-event-loop backend loop)
          (ok (null (handler-case (progn (funcall task) nil)
                      ((or error warning) (c) c)))))))))
