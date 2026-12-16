(in-package #:event-protocol)

;;; Cancel tokens (#32): carry cancellation through a call tree.
;;; Node AbortController / AbortSignal, .NET CancellationToken, Go context.
;;; A token is loop-confined like the loop's own handles: cancel it from
;;; another thread with REQUEST-CANCEL-ON-LOOP (a WAKE-CALL).

(define-condition event-timeout (event-canceled)
  ((seconds :initarg :seconds :reader event-timeout-seconds :initform nil))
  (:documentation "Reason of a token canceled by its deadline (CANCEL-AFTER,
MAKE-CANCEL-TOKEN :TIMEOUT). An EVENT-CANCELED, so code that handles
cancellation handles deadlines too (AbortSignal.timeout)."))

(defclass cancel-token ()
  ((canceled :initform nil :reader cancel-token-canceled-p)
   (reason :initform nil :reader cancel-token-reason
           :documentation "Condition the token was canceled with, or NIL.")
   (callbacks :initform '() :accessor %token-callbacks
              :documentation "Registrations (a cons whose car is the function), newest first.")
   (parent :initform nil :accessor %token-parent
           :documentation "(parent-token . registration) while linked.")
   (timer :initform nil :accessor %token-timer
          :documentation "(backend . event-handle) of the deadline while armed."))
  (:documentation "Cooperative cancellation signal. REQUEST-CANCEL sets it once,
with a reason, and runs its ON-CANCEL callbacks. Work that takes a token
stops when it is canceled; CHECK-CANCEL signals the reason."))

(defun cancel-token-p (x) (typep x 'cancel-token))

(defun %run-cancel-callbacks (fns reason)
  "Run every callback, then propagate the first error without replacing it."
  (let ((first-error nil))
    (labels ((run-rest (pending)
               (when pending
                 (unwind-protect
                      (handler-case (funcall (first pending) reason)
                        (error (condition)
                          (unless first-error (setf first-error condition))))
                   (run-rest (rest pending))))))
      (run-rest fns))
    (when first-error (error first-error))))

(defun %disarm (token)
  "Stop TOKEN's deadline timer and unlink it from its parent."
  (let ((timer (shiftf (%token-timer token) nil))
        (parent (shiftf (%token-parent token) nil)))
    (when (and timer (not (event-handle-canceled-p (cdr timer))))
      (cancel (car timer) (cdr timer)))
    (when parent
      (remove-on-cancel (car parent) (cdr parent)))))

(defun request-cancel (token &optional reason)
  "Cancel TOKEN with REASON (a condition; default an EVENT-CANCELED) and run
   its ON-CANCEL callbacks in registration order, once. A token already
   canceled keeps its first reason. Every callback runs even when one
   signals; the first error then reaches the caller. Returns TOKEN."
  (check-type token cancel-token)
  (unless (cancel-token-canceled-p token)
    (let ((reason (or reason
                      (make-condition 'event-canceled :message "canceled"))))
      (check-type reason condition)
      (setf (slot-value token 'canceled) t
            (slot-value token 'reason) reason)
      (%disarm token)
      (%run-cancel-callbacks
       (mapcar #'car (reverse (shiftf (%token-callbacks token) '())))
       reason)))
  token)

(defun on-cancel (token function)
  "Call FUNCTION with the reason when TOKEN is canceled. Returns a
   registration for REMOVE-ON-CANCEL. On a canceled token FUNCTION runs now
   and the result is NIL."
  (check-type token cancel-token)
  (check-type function function)
  (if (cancel-token-canceled-p token)
      (progn (funcall function (cancel-token-reason token)) nil)
      (let ((registration (list function)))
        (push registration (%token-callbacks token))
        registration)))

(defun remove-on-cancel (token registration)
  "Drop REGISTRATION (from ON-CANCEL) from TOKEN. NIL is ignored."
  (check-type token cancel-token)
  (when registration
    (setf (%token-callbacks token)
          (delete registration (%token-callbacks token) :test #'eq)))
  token)

(defun check-cancel (token)
  "Signal TOKEN's reason when it is canceled (AbortSignal.throwIfAborted);
   NIL otherwise. TOKEN may be NIL."
  (when (and token (cancel-token-canceled-p token))
    (error (cancel-token-reason token)))
  nil)

(defun cancel-after (token seconds &key (backend *event-backend*) (loop *event-loop*))
  "Cancel TOKEN with an EVENT-TIMEOUT once SECONDS pass on LOOP. The timer
   stops when TOKEN is canceled or closed first. Returns TOKEN."
  (check-type token cancel-token)
  (check-type seconds (real 0))
  (unless (and backend loop)
    (error 'event-error :backend backend :loop loop
                        :message "cancel-after: bind *event-backend* and *event-loop* or pass them"))
  (unless (cancel-token-canceled-p token)
    (let ((old (shiftf (%token-timer token) nil)))
      (when old (cancel (car old) (cdr old))))
    (setf (%token-timer token)
          (cons backend
                (sleep* backend loop seconds
                        :callback (lambda ()
                                    (setf (%token-timer token) nil)
                                    (request-cancel
                                     token
                                     (make-condition
                                      'event-timeout
                                      :seconds seconds :backend backend :loop loop
                                      :message (format nil "deadline of ~A s passed" seconds))))))))
  token)

(defun make-cancel-token (&key parent timeout (backend *event-backend*) (loop *event-loop*))
  "A fresh CANCEL-TOKEN. PARENT (a token) cancels it with the parent's reason;
   canceling it leaves PARENT alone. TIMEOUT (seconds) arms CANCEL-AFTER on
   BACKEND / LOOP."
  (when parent (check-type parent cancel-token))
  (let ((token (make-instance 'cancel-token)))
    (when parent
      (let ((registration (on-cancel parent (lambda (reason) (request-cancel token reason)))))
        (when registration
          (setf (%token-parent token) (cons parent registration)))))
    (when (and timeout (not (cancel-token-canceled-p token)))
      (cancel-after token timeout :backend backend :loop loop))
    token))

(defun close-cancel-token (token)
  "Release TOKEN: stop its deadline and unlink it from its parent, so it is
   canceled only by an explicit REQUEST-CANCEL. Idempotent. Returns TOKEN."
  (check-type token cancel-token)
  (%disarm token)
  token)

(defun request-cancel-on-loop (token loop &key (backend *event-backend*) reason)
  "REQUEST-CANCEL TOKEN on LOOP's thread, through WAKE-CALL: safe from any
   thread. Returns TOKEN at once; the cancel runs on LOOP's next turn."
  (check-type token cancel-token)
  (when reason (check-type reason condition))
  (unless (and backend loop)
    (error 'event-error :backend backend :loop loop
                        :message "request-cancel-on-loop: pass :backend or bind *event-backend*, and a loop"))
  (wake-call backend loop (lambda () (request-cancel token reason)))
  token)
