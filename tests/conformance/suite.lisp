(in-package #:event-protocol/conformance)

;;; Core smoke — kept small; see asyncio-*.lisp / libuv-*.lisp for depth.

(deftest backend-name-nonempty
  (with-fixtures ((backend test-backend) (loop test-loop))
    (declare (ignore loop))
    (with-event-backend (backend)
      (ok (stringp (backend-name backend)))
      (ok (plusp (length (backend-name backend)))))))

(deftest empty-run-returns
  "libuv test-run / idle loop: no work → run returns."
  (with-fixtures ((backend test-backend) (loop test-loop))
    (with-event-backend (backend)
      (run backend loop :stop-when-idle t)
      (ok t))))

(deftest defer-and-run
  "asyncio test_call_soon / libuv idle: both deferred fns run, in the order deferred."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (defer backend loop (lambda () (push :a seen)))
        (defer backend loop (lambda () (push :b seen)))
        (run backend loop :stop-when-idle t)))
    (ok (equal (reverse seen) '(:a :b)) "deferred fns run in the order deferred")))

(deftest defer-runs-in-order
  "asyncio call_soon order: deferred fns run FIFO, and one deferred from a
callback runs after the ones already queued."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (defer backend loop (lambda () (push :a seen)))
        (defer backend loop (lambda () (push :b seen)))
        (defer backend loop (lambda () (push :c seen)))
        (run backend loop :stop-when-idle t)
        (ok (equal (reverse seen) '(:a :b :c))
            (format nil "FIFO: ~S" (reverse seen)))
        (setf seen nil)
        (defer backend loop
          (lambda ()
            (push :a seen)
            (defer backend loop (lambda () (push :c seen)))))
        (defer backend loop (lambda () (push :b seen)))
        (run backend loop :stop-when-idle t)
        (ok (equal (reverse seen) '(:a :b :c))
            (format nil "deferred from a callback, after the queued ones: ~S"
                    (reverse seen)))))))

(deftest call-soon-alias
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (call-soon backend loop (lambda () (push :soon seen)))
        (run backend loop :stop-when-idle t)))
    (ok (equal seen '(:soon)))))

(deftest cancel-skips-callback
  (let ((seen nil) h)
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (setf h (defer backend loop (lambda () (push :x seen))))
        (cancel backend h)
        (sleep* backend loop 0.05 :callback (lambda ()))
        (run backend loop :stop-when-idle t)))
    (ok (null seen))
    (ok (event-handle-canceled-p h))))

(deftest sleep-fires-callback
  "asyncio test_call_later."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (sleep* backend loop 0.05 :callback (lambda () (push :tick seen)))
        (run backend loop :stop-when-idle t)))
    (ok (equal seen '(:tick)))))

(deftest wake-runs-enqueued
  "libuv test-async / asyncio call_soon_threadsafe (same-thread)."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (sleep* backend loop 0.1 :callback (lambda ()))
        (backend-wake-call backend loop (lambda () (push :woken seen)))
        (run backend loop :stop-when-idle t)))
    (ok (equal seen '(:woken)))))
