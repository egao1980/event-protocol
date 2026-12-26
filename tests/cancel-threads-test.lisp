(in-package #:event-protocol/tests)

;;; ON-CANCEL, REMOVE-ON-CANCEL and the readers from any thread (#53). A worker
;;; blocked in a read registers its own way out; the loop's thread cancels.

(defun call-together (functions)
  "Call each of FUNCTIONS on its own thread, released at once. Their values."
  (let* ((gate (stack-atomic:make-atomic-flag))
         (threads (mapcar (lambda (function)
                            (stack-concurrency:make-thread
                             (lambda ()
                               (loop until (stack-atomic:atomic-flag-value gate)
                                     do (stack-concurrency:thread-yield))
                               (funcall function))
                             :name "cancel-threads-test"))
                          functions)))
    (stack-atomic:atomic-flag-test-and-set gate)
    (mapcar #'stack-concurrency:join-thread threads)))

(deftest remove-on-cancel-says-whether-it-stopped-the-function
  (let* ((token (make-cancel-token))
         (ran '())
         (removed (on-cancel token (lambda (r) (declare (ignore r)) (push :removed ran))))
         (kept (on-cancel token (lambda (r) (declare (ignore r)) (push :kept ran)))))
    (ok (eq t (remove-on-cancel token removed)))
    (ng (remove-on-cancel token removed) "removed before")
    (request-cancel token)
    (ok (equal '(:kept) ran))
    (ng (remove-on-cancel token kept) "ran before")
    (ng (remove-on-cancel token nil))))

(deftest callback-removes-a-later-one
  (let ((token (make-cancel-token)) (later nil) (ran nil) (result nil))
    (on-cancel token (lambda (r)
                       (declare (ignore r))
                       (setf result (remove-on-cancel token later))))
    (setf later (on-cancel token (lambda (r) (declare (ignore r)) (setf ran t))))
    (request-cancel token)
    (ok (eq t result))
    (ng ran)))

(deftest registrations-from-many-threads-are-all-kept
  (let* ((token (make-cancel-token))
         (ran (stack-atomic:make-atomic-integer))
         (threads 4) (each 1000))
    (call-together
     (loop repeat threads
           collect (lambda ()
                     (loop repeat each
                           do (on-cancel token
                                         (lambda (r)
                                           (declare (ignore r))
                                           (stack-atomic:atomic-integer-incf ran)))))))
    (request-cancel token)
    (ok (= (* threads each) (stack-atomic:atomic-integer-value ran)))))

(deftest registering-while-canceling-runs-once
  (let ((rounds 2000) (wrong 0))
    (dotimes (i rounds)
      (let ((token (make-cancel-token))
            (ran (stack-atomic:make-atomic-integer)))
        (call-together
         (list (lambda ()
                 (on-cancel token (lambda (r)
                                    (declare (ignore r))
                                    (stack-atomic:atomic-integer-incf ran))))
               (lambda () (request-cancel token))))
        (unless (= 1 (stack-atomic:atomic-integer-value ran)) (incf wrong))))
    (ok (zerop wrong) (format nil "~D of ~D rounds did not run it once" wrong rounds))))

(deftest removing-while-canceling-tells-the-truth
  (let ((rounds 2000) (wrong 0))
    (dotimes (i rounds)
      (let* ((token (make-cancel-token))
             (ran (stack-atomic:make-atomic-integer))
             (registration (on-cancel token (lambda (r)
                                              (declare (ignore r))
                                              (stack-atomic:atomic-integer-incf ran))))
             (stopped (first (call-together
                              (list (lambda () (remove-on-cancel token registration))
                                    (lambda () (request-cancel token)))))))
        (unless (= (if stopped 0 1) (stack-atomic:atomic-integer-value ran))
          (incf wrong))))
    (ok (zerop wrong) (format nil "~D of ~D rounds" wrong rounds))))

(deftest a-worker-sees-the-cancel-and-its-reason
  (let ((rounds 500) (wrong 0))
    (dotimes (i rounds)
      (let* ((token (make-cancel-token))
             (reason (make-condition 'test-reason))
             (seen (first (call-together
                           (list (lambda ()
                                   (loop until (cancel-token-canceled-p token)
                                         do (stack-concurrency:thread-yield))
                                   (handler-case (check-cancel token)
                                     (test-reason (c) c)))
                                 (lambda () (request-cancel token reason)))))))
        (unless (and (eq reason seen) (eq reason (cancel-token-reason token)))
          (incf wrong))))
    (ok (zerop wrong))))
