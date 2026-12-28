(in-package #:event-protocol/conformance)

;;; What a callback may do to its loop, and what its conditions do (#61).

(deftest timer-that-cancels-itself-and-arms-another
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((rounds 200) (fired 0))
      (dotimes (i rounds)
        (let (handle)
          (setf handle
                (sleep* backend loop 0
                        :callback (lambda ()
                                    (cancel backend handle)
                                    (sleep* backend loop 0 :callback (lambda () (incf fired))))))
          (run backend loop)))
      (ok (= rounds fired) (format nil "~D of ~D second timers fired" fired rounds)))))

(deftest error-in-a-callback-warns-and-the-loop-goes-on
  (%call-with-schedulers
   (lambda (name schedule)
     (with-fixtures ((backend test-backend) (loop test-loop))
       (let ((warnings 0) (later nil))
         (funcall schedule backend loop (lambda () (error "boom")))
         (sleep* backend loop 0.02 :callback (lambda () (setf later t)))
         (ok (handler-case
                 (handler-bind ((warning (lambda (w)
                                           (incf warnings)
                                           (muffle-warning w))))
                   (run backend loop)
                   t)
               (error () nil))
             (format nil "~A: RUN returns normally" name))
         (ok (= 1 warnings) (format nil "~A: one warning" name))
         (ok later (format nil "~A: the next timer fires" name)))))))

(define-condition fatal-in-callback (serious-condition) ())

(defun %run-fatal-p (backend loop)
  "True when RUN signals FATAL-IN-CALLBACK."
  (handler-case (progn (run backend loop) nil)
    (fatal-in-callback () t)))

(deftest serious-condition-in-a-callback-leaves-run
  (%call-with-schedulers
   (lambda (name schedule)
     (with-fixtures ((backend test-backend) (loop test-loop))
       (let ((ran '()))
         (funcall schedule backend loop (lambda () (error 'fatal-in-callback)))
         (funcall schedule backend loop (lambda () (push :neighbour ran)))
         (sleep* backend loop 0.2 :callback (lambda () (push :timer ran)))
         (ok (%run-fatal-p backend loop) (format nil "~A: the condition leaves RUN" name))
         (ok (not (member :timer ran)) (format nil "~A: at once" name))
         (run backend loop)
         (ok (equal '(:timer :neighbour) ran)
             (format nil "~A: the rest runs, once, by the next RUN" name)))))))

(deftest serious-condition-after-a-close-still-leaves-run
  (with-fixtures ((backend test-backend) (loop test-loop))
    (defer backend loop (lambda ()
                          (close-event-loop backend loop)
                          (error 'fatal-in-callback)))
    (ok (%run-fatal-p backend loop))
    (ok (event-loop-closed-p loop))))

(deftest register-io-refuses-what-is-no-descriptor
  (with-fixtures ((backend test-backend) (loop test-loop))
    (let ((ran nil))
      (dolist (fd (list -1 nil (expt 2 31)))
        (ok (signals (register-io backend loop fd :read #'list) 'event-io-error)
            (format nil "~S" fd)))
      (sleep* backend loop 0.001 :callback (lambda () (setf ran t)))
      (run backend loop)
      (ok ran "the loop still runs"))))
