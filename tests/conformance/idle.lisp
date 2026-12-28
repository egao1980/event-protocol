(in-package #:event-protocol/conformance)

;;; What a default RUN counts as work (#54): queued WAKE-CALLs, and SUBMIT
;;; tasks until they have finished and their callback has run. No test here keeps
;;; the loop alive with a timer unless it says so.

(defun %run-default (backend loop &key (limit 10))
  "RUN LOOP with its defaults. A thread stops it after LIMIT seconds, so a
backend that never goes idle fails instead of hanging. Returns the seconds RUN
took."
  (let* ((returned (stack-concurrency:make-semaphore :count 0))
         (net (stack-concurrency:make-thread
               (lambda ()
                 (unless (stack-concurrency:wait-on-semaphore returned :timeout limit)
                   (wake-call backend loop (lambda () (stop backend loop)))))
               :name "default-run safety net"))
         (t0 (%now)))
    (run backend loop)
    (prog1 (- (%now) t0)
      (stack-concurrency:signal-semaphore returned)
      (stack-concurrency:join-thread net))))

(deftest run-waits-for-queued-wake-calls
  (let ((seen '()))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (wake-call backend loop
                           (lambda ()
                             (push :first seen)
                             (wake-call backend loop (lambda () (push :second seen)))))
        (%run-default backend loop)))
    (ok (equal '(:second :first) seen) "also one queued from a wake callback")))

(deftest run-does-not-wait-for-a-canceled-timer
  (with-fixtures ((backend test-backend) (loop test-loop))
    (cancel backend (sleep* backend loop 60 :callback (lambda ())))
    (ok (< (%run-default backend loop :limit 2) 1))))

(deftest run-waits-for-submitted-work
  (let ((seen '()))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (flet ((note (value) (push value seen)))
          (testing "a thunk still running when nothing else is left"
            (submit backend loop (lambda () (sleep 0.1) :value) :callback #'note)
            (%run-default backend loop)
            (ok (equal '(:value) seen) "its callback ran"))
          (testing "a timer that fires before the thunk is done"
            (setf seen '())
            (submit backend loop (lambda () (sleep 0.1) :value) :callback #'note)
            (sleep* backend loop 0.02 :callback (lambda () (note :timer)))
            (%run-default backend loop)
            (ok (equal '(:value :timer) seen) "both ran"))
          (testing "many tasks"
            (setf seen '())
            (dotimes (i 20)
              (let ((i i))
                (submit backend loop (lambda () (sleep 0.01) i) :callback #'note)))
            (%run-default backend loop)
            (ok (= 20 (length (remove-duplicates seen))) "every callback ran"))
          (testing "nothing left"
            (ok (< (%run-default backend loop) 1) "RUN returns at once")))))))

(deftest run-waits-for-a-thunk-without-a-callback
  (let ((ran nil))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (submit backend loop (lambda () (sleep 0.1) (setf ran t)))
        (ok (< (%run-default backend loop) 5) "RUN returns")
        (ok ran "after the thunk")))))

(deftest run-waits-for-a-thunk-that-signals
  (let ((seen '()))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (submit backend loop (lambda () (sleep 0.05) (error "no"))
                :error-callback (lambda (e) (push (princ-to-string e) seen)))
        (%run-default backend loop)
        (ok (equal '("no") seen) "the error callback ran")
        (submit backend loop (lambda () (sleep 0.05) (error "nobody listens"))
                :executor (lambda (task)
                            (stack-concurrency:make-thread
                             (lambda ()
                               (handler-bind ((warning #'muffle-warning))
                                 (funcall task))))))
        (ok (< (%run-default backend loop) 5) "without an error callback, RUN still returns")
        (ok (not (submitted-work-p loop)) "and nothing is left over")))))

(deftest work-submitted-from-a-callback-counts
  (let ((seen '()))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (labels ((again (n)
                   (push n seen)
                   (when (< n 3)
                     (submit backend loop (lambda () (sleep 0.02) (1+ n)) :callback #'again))))
          (submit backend loop (lambda () 1) :callback #'again)
          (%run-default backend loop))))
    (ok (equal '(3 2 1) seen))))

(deftest stop-does-not-wait-for-submitted-work
  (let ((seen '())
        (go-on (stack-concurrency:make-semaphore :count 0)))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (submit backend loop
                (lambda ()
                  (stack-concurrency:wait-on-semaphore go-on :timeout 10)
                  :late)
                :callback (lambda (value) (push value seen)))
        (sleep* backend loop 0.02 :callback (lambda () (stop backend loop)))
        (ok (< (%run-default backend loop) 5) "STOP ends RUN")
        (ok (null seen) "the thunk is still running")
        (ok (submitted-work-p loop) "and still counts")
        (stack-concurrency:signal-semaphore go-on)
        (%run-default backend loop)
        (ok (equal '(:late) seen) "the next RUN delivers it")))))

(deftest a-task-counts-once
  "An EXECUTOR that signals, before or after it ran the task, leaves the count
right: too high and RUN hangs, too low and it drops the next callback."
  (let ((seen '()))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (flet ((note (value) (push value seen)))
          (testing "the executor refuses the task"
            (ok (signals (submit backend loop (lambda ())
                                 :executor (lambda (task)
                                             (declare (ignore task))
                                             (error "full")))))
            (ok (< (%run-default backend loop) 1) "RUN does not wait for it"))
          (testing "the executor runs the task, then signals"
            (ok (signals (submit backend loop (lambda () :inline) :callback #'note
                                 :executor (lambda (task)
                                             (funcall task)
                                             (error "after")))))
            (%run-default backend loop)
            (ok (equal '(:inline) seen))
            (submit backend loop (lambda () (sleep 0.1) :next) :callback #'note)
            (%run-default backend loop)
            (ok (equal '(:next :inline) seen) "the next task is still waited for")))))))

(deftest a-task-that-finishes-as-the-loop-goes-idle
  "Thunks of about no length: the worker's hop back races RUN's idle check."
  (let ((rounds 200)
        (got 0))
    (with-fixtures ((backend test-backend) (loop test-loop))
      (with-event-backend (backend)
        (dotimes (i rounds)
          (submit backend loop (lambda ()) :callback (lambda (value)
                                                       (declare (ignore value))
                                                       (incf got)))
          (%run-default backend loop))))
    (ok (= rounds got) (format nil "~D of ~D callbacks ran" got rounds))))
