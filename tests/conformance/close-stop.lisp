(in-package #:event-protocol/conformance)

;;; STOP and CLOSE-EVENT-LOOP on a loop that is in RUN (#61), from its own thread
;;; and from another one. The docstrings of both are the contract.

(defun %call-with-blocked-run (function &rest run-options)
  "Call FUNCTION with a backend, a loop that waits in RUN on another thread, and that
thread. A long timer is pending, so a default RUN waits too."
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((inside (list nil)))
      (sleep* backend loop 60 :callback (lambda ()))
      (wake-call backend loop (lambda () (setf (car inside) t)))
      (let ((runner (%in-thread "runner" (lambda ()
                                           (apply #'run backend loop run-options)
                                           :returned))))
        (unwind-protect
             (progn
               (ok (%flag-within inside 5) "the loop runs")
               (sleep 0.05)             ; let it block again
               (funcall function backend loop runner))
          ;; A STOP that is lost must not leave the fixture to close a loop in RUN.
          (when (stack-concurrency:thread-alive-p runner)
            (ignore-errors (wake-call backend loop (lambda () (stop backend loop))))
            (%join-within runner 5)))))))

(deftest stop-from-another-thread-ends-a-blocked-run
  (dolist (options '((:stop-when-idle nil) (:stop-when-idle t)))
    (dolist (bound '(nil t))
      (testing (format nil "~S, *event-loop* ~:[unbound~;bound~]" options bound)
        (apply #'%call-with-blocked-run
               (lambda (backend loop runner)
                 (let ((*event-loop* (and bound loop)))
                   (stop backend loop))
                 (ok (eq :returned (%join-within runner 5)) "RUN returns"))
               options)))))

(deftest stop-on-a-closed-loop-signals
  (with-fixtures ((backend test-backend) (loop test-loop))
    (close-event-loop backend loop)
    (ok (signals (stop backend loop) 'event-loop-error))))

(deftest run-on-a-second-thread-is-refused
  (%call-with-blocked-run
   (lambda (backend loop runner)
     (ok (signals (run backend loop) 'event-loop-error))
     (stop backend loop)
     (ok (eq :returned (%join-within runner 5)) "the first RUN goes on until STOP"))
   :stop-when-idle nil))

(deftest close-from-another-thread-ends-a-blocked-run
  (dolist (options '((:stop-when-idle nil) (:stop-when-idle t)))
    (testing (format nil "~S" options)
      (apply #'%call-with-blocked-run
             (lambda (backend loop runner)
               (close-event-loop backend loop)
               (ok (event-loop-closed-p loop) "closed when CLOSE-EVENT-LOOP returns")
               (ok (eq :returned (%join-within runner 5)) "RUN returns"))
             options))))

(deftest close-from-another-thread-while-the-loop-stops
  "The STOP ends the native loop before it sees the wake of the close."
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((inside (list nil)) (release (list nil)))
      (sleep* backend loop 0.001 :callback (lambda ()
                                             (setf (car inside) t)
                                             (%flag-within release 5)
                                             (stop backend loop)))
      (let ((runner (%in-thread "runner" (lambda ()
                                           (run backend loop :stop-when-idle nil)
                                           :returned))))
        (ok (%flag-within inside 5) "the loop is in a callback")
        (let ((closer (%in-thread "closer" (lambda () (close-event-loop backend loop) :closed))))
          (sleep 0.1)
          (setf (car release) t)
          (ok (eq :returned (%join-within runner 5)) "RUN returns")
          (ok (eq :closed (%join-within closer 5)) "the close returns"))))))

(deftest close-from-several-threads-at-once
  (let* ((rounds 30)
         (done (loop repeat rounds
                     count
                     (with-fixtures ((backend test-backend) (loop test-loop))
                       (let ((inside (list nil)))
                         (wake-call backend loop (lambda () (setf (car inside) t)))
                         (let ((threads
                                 (cons (%in-thread "runner"
                                                   (lambda () (run backend loop :stop-when-idle nil) t))
                                       (loop repeat 3
                                             collect (%in-thread "closer"
                                                                 (lambda ()
                                                                   (%flag-within inside 5)
                                                                   (close-event-loop backend loop)
                                                                   t))))))
                           (equal '(t t t t)
                                  (mapcar (lambda (thread) (%join-within thread 5)) threads))))))))
    (ok (= rounds done) (format nil "~D of ~D rounds closed" done rounds))))

(deftest close-in-a-callback-drops-the-rest
  (%call-with-schedulers
   (lambda (name schedule)
     (dolist (stop-when-idle '(t nil))
       (with-fixtures ((backend test-backend) (loop test-loop))
         (let ((ran '()))
           (flet ((callback (tag)
                    (lambda () (push tag ran) (close-event-loop backend loop))))
             (funcall schedule backend loop (callback :first))
             (funcall schedule backend loop (callback :second)))
           (sleep* backend loop 60 :callback (lambda ()))
           (run backend loop :stop-when-idle stop-when-idle)
           (ok (= 1 (length ran)) (format nil "~A: one callback ran" name))
           (ok (signals (wake backend loop) 'event-loop-error)
               (format nil "~A: the loop is closed" name))))))))

(deftest close-in-a-nested-run-ends-the-outer-one
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((nested nil))
      (defer backend loop
        (lambda ()
          (defer backend loop (lambda () (close-event-loop backend loop)))
          (run backend loop :stop-when-idle nil)
          (setf nested t)))
      (sleep* backend loop 60 :callback (lambda ()))
      (let ((runner (%in-thread "nested" (lambda ()
                                           (run backend loop :stop-when-idle nil)
                                           :returned))))
        (ok (eq :returned (%join-within runner 5)) "the outer RUN returns")
        (ok nested "after the inner one")))))

(deftest close-an-outer-loop-from-an-inner-one
  "The outer loop is in RUN on this thread too, below the inner one."
  (with-fixtures ((backend test-backend) (loop test-loop))
    (defer backend loop
      (lambda ()
        (let ((inner (make-event-loop backend)))
          (defer backend inner (lambda () (close-event-loop backend loop)))
          (run backend inner)
          (close-event-loop backend inner))))
    (let ((runner (%in-thread "outer" (lambda ()
                                        (run backend loop :stop-when-idle nil)
                                        :returned))))
      (ok (eq :returned (%join-within runner 5)))
      (ok (event-loop-closed-p loop)))))
