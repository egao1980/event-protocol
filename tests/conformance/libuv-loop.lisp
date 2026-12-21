(in-package #:event-protocol/conformance)

;;; Inspired by libuv test-loop-stop.c / test-timer.c / test-idle.c (MIT).
;;; Original Rove tests.

(deftest stop-from-timer
  "libuv test-loop-stop: stop aborts further waiting."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (sleep* backend loop 0.05
                :callback (lambda ()
                            (push :stop seen)
                            (stop backend loop)))
        (sleep* backend loop 1.0 :callback (lambda () (push :late seen)))
        (run backend loop :stop-when-idle t)))
    (ok (member :stop seen))))

(defun %run-with-safety-net (backend loop seconds)
  "RUN LOOP (:STOP-WHEN-IDLE NIL); a thread stops it after SECONDS if it has
not returned by then. Returns the seconds RUN took."
  (let* ((returned (stack-concurrency:make-semaphore :count 0))
         (net (stack-concurrency:make-thread
               (lambda ()
                 (unless (stack-concurrency:wait-on-semaphore returned :timeout seconds)
                   (backend-wake-call backend loop (lambda () (stop backend loop)))))
               :name "stop-before-run safety net"))
         (t0 (%now)))
    (run backend loop :stop-when-idle nil)
    (prog1 (- (%now) t0)
      (stack-concurrency:signal-semaphore returned)
      (stack-concurrency:join-thread net))))

(deftest stop-before-run
  "libuv uv_stop before uv_run: a STOP on a loop that is not running makes its
next RUN return at once; that RUN uses the stop up, so the RUN after it runs
normally (event-backend-libev#37). Checked with LOOP bound as *EVENT-LOOP*
(as inside RUN-PROMISE) and not."
  (dolist (bound '(nil t))
    (testing (format nil "nothing pending on the loop, *event-loop* ~:[unbound~;bound~]" bound)
      (with-fixtures ((backend test-backend) (loop test-loop))
        (with-event-backend (backend)
          (let ((*event-loop* (and bound loop)))
            (stop backend loop))
          (ok (< (%run-with-safety-net backend loop 1.0) 0.5)
              "the pending stop ends the next RUN at once"))))
    (testing (format nil "a timer pending, *event-loop* ~:[unbound~;bound~]" bound)
      (let ((seen nil))
        (with-fixtures ((backend test-backend) (loop test-loop))
          (with-event-backend (backend)
            (sleep* backend loop 1.0
                    :callback (lambda ()
                                (push :timer seen)
                                (stop backend loop)))
            (let ((*event-loop* (and bound loop)))
              (stop backend loop))
            (ok (< (%run-with-safety-net backend loop 2.0) 0.5)
                "the pending stop ends the next RUN at once")
            (ok (null seen) "the timer has not fired")
            (run backend loop :stop-when-idle t)
            (ok (equal seen '(:timer)) "the stop was used up: the next RUN runs the timer")))))))

(deftest defer-then-sleep
  "Idle work then timer (libuv idle + timer coexistence)."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (defer backend loop (lambda () (push :idle seen)))
        (sleep* backend loop 0.05 :callback (lambda () (push :timer seen)))
        (run backend loop :stop-when-idle t)))
    (ok (member :idle seen))
    (ok (member :timer seen))))

(deftest reenter-defer-after-timer
  "Schedule more defer work from a timer callback."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (sleep* backend loop 0.03
                :callback (lambda ()
                            (push :timer seen)
                            (defer backend loop (lambda () (push :after seen)))))
        (run backend loop :stop-when-idle t)))
    (ok (equal (reverse seen) '(:timer :after)))))

(deftest cancel-defer-keeps-timer
  (let ((seen nil) h)
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (setf h (defer backend loop (lambda () (push :nope seen))))
        (cancel backend h)
        (sleep* backend loop 0.04 :callback (lambda () (push :ok seen)))
        (run backend loop :stop-when-idle t)))
    (ok (equal seen '(:ok)))))

(deftest close-event-loop-drops-pending-handles
  "A loop closed with a timer and an idle still pending releases them
without running them, returns promptly, and a second close is a no-op."
  (let ((seen nil)
        (backend (funcall *test-backend-maker*)))
    (let ((loop (make-event-loop backend))
          (t0 (%now)))
      (with-event-backend (backend)
        (sleep* backend loop 30 :callback (lambda () (push :timer seen)))
        (defer backend loop (lambda () (push :idle seen)))
        (backend-close-loop backend loop)
        (backend-close-loop backend loop))
      (ok (< (- (%now) t0) 5))
      (ok (null seen)))))

(deftest close-event-loop-after-run
  "Many make/run/close cycles: each loop is released (no descriptor growth
breaks a later loop)."
  (let ((n 0))
    (dotimes (i 200)
      (with-fixtures ((backend test-backend) (loop test-loop))
        (with-event-backend (backend)
          (sleep* backend loop 0 :callback (lambda () (incf n)))
          (run backend loop :stop-when-idle t))))
    (ok (= n 200))))
