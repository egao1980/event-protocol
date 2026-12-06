(in-package #:event-protocol/promises/tests)

;;; Issue #33: closing a loop must not leave its pending promises, handles
;;; or the loop reachable from global state. Checked with weak pointers
;;; (SBCL only); other Lisps skip.

(defclass %canceling-backend (null-backend) ()
  (:documentation "NULL-BACKEND whose CLOSE-EVENT-LOOP cancels pending handles
without running them, as the protocol contract says."))

(defmethod close-event-loop ((backend %canceling-backend) (loop null-loop))
  (dolist (item (shiftf (null-loop-queue loop) '()))
    (cancel backend (car item)))
  nil)

#+sbcl
(defun %weak (object) (sb-ext:make-weak-pointer object))

#+sbcl
(defun %collected-p (weak) (null (sb-ext:weak-pointer-value weak)))

#+sbcl
(defun %full-gc ()
  (dotimes (i 3) (sb-ext:gc :full t)))

#+sbcl
(declaim (notinline %run-with-pending-sleep))
#+sbcl
(defun %run-with-pending-sleep (backend)
  "RUN-PROMISE whose thunk leaves a sleep pending and returns :DONE.
→ weak pointers to the loop, the sleep promise and its handle."
  (let (weak)
    (ok (eq :done
            (run-promise
             (lambda ()
               (let ((p (sleep-promise *event-loop* 60)))
                 (setf weak (list (%weak *event-loop*)
                                  (%weak p)
                                  (%weak (cdr (event-protocol/promises::%cancel-entry p)))))
                 :done))
             :backend backend)))
    weak))

(deftest closed-loop-retains-nothing
  #-sbcl (skip "weak pointers checked on SBCL only")
  #+sbcl
  (let* ((backend (make-instance '%canceling-backend))
         (weak (loop repeat 5 append (%run-with-pending-sleep backend))))
    (ok (= 15 (length weak)))
    (ok (every #'identity weak) "loop, promise and handle captured")
    (%full-gc)
    (ok (every #'%collected-p weak)
        "closed loops, their pending promises and handles are collectable")))

(deftest closing-one-loop-keeps-another-loops-promise
  (let* ((backend (make-instance '%canceling-backend))
         (other (make-event-loop backend))
         (err nil))
    (with-event-backend (backend)
      (let ((p (sleep-promise other 60)))
        (blackbird:attach-errback p (lambda (e) (setf err e)))
        (run-promise (lambda () (sleep-promise *event-loop* 60) :done) :backend backend)
        (let ((handle (cdr (event-protocol/promises::%cancel-entry p))))
          (ok handle "the other loop's promise still holds its handle")
          (cancel-promise p)
          (ok (event-handle-canceled-p handle) "and CANCEL-PROMISE still reaches it"))
        (ok (typep err 'event-canceled))))
    (close-event-loop backend other)))
