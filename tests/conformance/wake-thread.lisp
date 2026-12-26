(in-package #:event-protocol/conformance)

;;; Inspired by asyncio test_call_soon_threadsafe + libuv test-async.c (MIT/PSF).
;;; SBCL threads only for the cross-thread case.

(deftest wake-multiple-callbacks
  "Several wake-call enqueues all run (coalesced async OK)."
  (let ((seen nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (sleep* backend loop 0.15 :callback (lambda ()))
        (backend-wake-call backend loop (lambda () (push :a seen)))
        (backend-wake-call backend loop (lambda () (push :b seen)))
        (backend-wake-call backend loop (lambda () (push :c seen)))
        (run backend loop :stop-when-idle t)))
    (ok (null (set-exclusive-or seen '(:a :b :c))))
    (ok (= 3 (length seen)))))

;;; WAKE-CALL signals only when it refused the function. The loop may run the
;;; function, stop and be closed while the caller is still inside WAKE-CALL.
(deftest wake-call-that-ran-does-not-signal
  (let ((rounds 5000) (ran 0) (signaled 0))
    (dotimes (i rounds)
      (with-fixtures ((backend test-backend) (loop test-loop))
        (let* ((running (stack-concurrency:make-semaphore :count 0))
               (done nil)
               (caller (stack-concurrency:make-thread
                        (lambda ()
                          (stack-concurrency:wait-on-semaphore running)
                          (handler-case
                              (backend-wake-call backend loop
                                                 (lambda ()
                                                   (incf ran)
                                                   (setf done t)
                                                   (stop backend loop)))
                            (event-loop-error () (incf signaled))))
                        :name "wake-call caller")))
          ;; Keeps the loop taking its queue, so it can run the caller's
          ;; function before the caller has left WAKE-CALL.
          (labels ((tick ()
                     (unless done
                       (backend-wake-call backend loop #'tick))))
            (backend-wake-call backend loop
                               (lambda ()
                                 (stack-concurrency:signal-semaphore running)
                                 (tick)))
            (run backend loop :stop-when-idle nil))
          (backend-close-loop backend loop)
          (stack-concurrency:join-thread caller))))
    (ok (= ran rounds))
    (ok (zerop signaled)
        (format nil "~D of ~D calls signaled although their function ran"
                signaled rounds))))

(deftest wake-call-on-a-closed-loop-signals
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((ran nil))
      (backend-close-loop backend loop)
      (ok (signals (backend-wake-call backend loop (lambda () (setf ran t)))
                   'event-loop-error))
      (ng ran))))

#+sbcl
#+sbcl
(deftest wake-from-other-thread
  "asyncio call_soon_threadsafe from another thread."
  (let ((seen nil)
        (ready (stack-concurrency:make-semaphore :count 0)))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        ;; Keep loop alive until foreign thread schedules work.
        (sleep* backend loop 0.05
                :callback (lambda ()
                            (stack-concurrency:signal-semaphore ready)
                            ;; Stay alive a bit longer for the wake.
                            (sleep* backend loop 0.25 :callback (lambda ()))))
        (stack-concurrency:make-thread
         (lambda ()
           (stack-concurrency:wait-on-semaphore ready)
           (backend-wake-call backend loop
                              (lambda ()
                                (push :from-thread seen)
                                (stop backend loop))))
         :name "event-wake")
        (run backend loop :stop-when-idle t)))
    (ok (equal seen '(:from-thread)))))

#-sbcl
(deftest wake-from-other-thread
  (skip "SBCL threads only"))
