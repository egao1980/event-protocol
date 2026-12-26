(in-package #:event-protocol/tests)

;;; Cancel tokens (#32): AbortController / CancellationToken shape.

(define-condition test-reason (event-canceled) ())

(deftest token-starts-live
  (let ((token (make-cancel-token)))
    (ok (cancel-token-p token))
    (ng (cancel-token-canceled-p token))
    (ng (cancel-token-reason token))
    (ok (null (check-cancel token)))))

(deftest request-cancel-runs-callbacks-once-in-order
  (let ((token (make-cancel-token))
        (seen '()))
    (on-cancel token (lambda (r) (push (list :a r) seen)))
    (on-cancel token (lambda (r) (push (list :b r) seen)))
    (request-cancel token)
    (request-cancel token)
    (ok (cancel-token-canceled-p token))
    (ok (typep (cancel-token-reason token) 'event-canceled))
    (ok (equal '(:a :b) (mapcar #'first (reverse seen))))
    (ok (every (lambda (e) (eq (second e) (cancel-token-reason token))) seen))))

(deftest request-cancel-keeps-reason
  (let ((token (make-cancel-token))
        (reason (make-condition 'test-reason :message "mine")))
    (request-cancel token reason)
    (request-cancel token (make-condition 'event-canceled))
    (ok (eq reason (cancel-token-reason token)))
    (ok (signals (check-cancel token) 'test-reason))))

(deftest on-cancel-after-cancel-runs-now
  (let ((token (make-cancel-token))
        (seen nil))
    (request-cancel token)
    (ok (null (on-cancel token (lambda (r) (setf seen r)))))
    (ok (eq seen (cancel-token-reason token)))))

(deftest remove-on-cancel-drops-callback
  (let* ((token (make-cancel-token))
         (seen nil)
         (reg (on-cancel token (lambda (r) (declare (ignore r)) (setf seen t)))))
    (remove-on-cancel token reg)
    (request-cancel token)
    (ng seen)))

(deftest callback-error-still-runs-the-rest
  (let ((token (make-cancel-token))
        (seen nil))
    (on-cancel token (lambda (r) (declare (ignore r)) (error "first callback fails")))
    (on-cancel token (lambda (r) (declare (ignore r)) (setf seen t)))
    (ok (signals (request-cancel token) 'simple-error))
    (ok seen)
    (ok (cancel-token-canceled-p token))))

(deftest callback-errors-preserve-the-first-condition
  (let ((token (make-cancel-token))
        (first (make-condition 'simple-error :format-control "first"))
        (seen nil))
    (on-cancel token (lambda (r) (declare (ignore r)) (push 1 seen) (error first)))
    (on-cancel token (lambda (r) (declare (ignore r)) (push 2 seen) (error "second")))
    (on-cancel token (lambda (r) (declare (ignore r)) (push 3 seen)))
    (ok (eq first (handler-case (request-cancel token) (error (c) c))))
    (ok (equal '(3 2 1) seen))
    (request-cancel token)
    (ok (equal '(3 2 1) seen))))

(deftest callback-exit-still-runs-the-rest
  (let ((token (make-cancel-token)) (seen '()))
    (ok (eq :out (catch 'out
                   (on-cancel token (lambda (r) (declare (ignore r)) (push 1 seen) (throw 'out :out)))
                   (on-cancel token (lambda (r) (declare (ignore r)) (push 2 seen)))
                   (request-cancel token))))
    (ok (equal '(2 1) seen))))

(deftest parent-cancels-child-with-its-reason
  (let* ((parent (make-cancel-token))
         (child (make-cancel-token :parent parent))
         (grandchild (make-cancel-token :parent child)))
    (request-cancel parent)
    (ok (cancel-token-canceled-p child))
    (ok (cancel-token-canceled-p grandchild))
    (ok (eq (cancel-token-reason parent) (cancel-token-reason grandchild)))))

(deftest child-cancel-leaves-parent
  (let* ((parent (make-cancel-token))
         (child (make-cancel-token :parent parent)))
    (request-cancel child)
    (ng (cancel-token-canceled-p parent))))

(deftest child-of-canceled-parent-starts-canceled
  (let ((parent (make-cancel-token)))
    (request-cancel parent)
    (ok (cancel-token-canceled-p (make-cancel-token :parent parent)))))

(deftest close-detaches-from-parent
  (let* ((parent (make-cancel-token))
         (child (make-cancel-token :parent parent)))
    (close-cancel-token child)
    (request-cancel parent)
    (ng (cancel-token-canceled-p child))))

(deftest cancel-after-fires-event-timeout
  (let* ((backend (make-instance 'null-backend))
         (loop (make-event-loop backend))
         (token (make-cancel-token :timeout 0.5 :backend backend :loop loop)))
    (ng (cancel-token-canceled-p token))
    (run backend loop :stop-when-idle t)
    (ok (cancel-token-canceled-p token))
    (ok (typep (cancel-token-reason token) 'event-timeout))
    (ok (typep (cancel-token-reason token) 'event-canceled))
    (ok (eql 0.5 (event-timeout-seconds (cancel-token-reason token))))))

(deftest cancel-stops-deadline-timer
  (let* ((backend (make-instance 'null-backend))
         (loop (make-event-loop backend))
         (token (cancel-after (make-cancel-token) 1 :backend backend :loop loop)))
    (request-cancel token)
    (run backend loop :stop-when-idle t)
    (ng (typep (cancel-token-reason token) 'event-timeout))))

(deftest close-stops-deadline-timer
  (let* ((backend (make-instance 'null-backend))
         (loop (make-event-loop backend))
         (token (make-cancel-token :timeout 1 :backend backend :loop loop)))
    (close-cancel-token token)
    (run backend loop :stop-when-idle t)
    (ng (cancel-token-canceled-p token))))

(deftest cancel-after-needs-a-loop
  (ok (signals (make-cancel-token :timeout 1) 'event-error)))
