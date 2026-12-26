(in-package #:event-protocol)

;;; Cancel tokens (#32): carry cancellation through a call tree.
;;; Node AbortController / AbortSignal, .NET CancellationToken, Go context.
;;; ON-CANCEL, REMOVE-ON-CANCEL, CHECK-CANCEL and the readers work from any
;;; thread (#53). REQUEST-CANCEL runs the callbacks on its caller's thread, so
;;; it belongs on the loop's: from another thread use REQUEST-CANCEL-ON-LOOP.

(define-condition event-timeout (event-canceled)
  ((seconds :initarg :seconds :reader event-timeout-seconds :initform nil))
  (:documentation "Reason of a token canceled by its deadline (CANCEL-AFTER,
MAKE-CANCEL-TOKEN :TIMEOUT). An EVENT-CANCELED, so code that handles
cancellation handles deadlines too (AbortSignal.timeout)."))

(defclass cancel-token ()
  ((state :initform (stack-atomic:make-atomic-reference :value '()) :reader %token-state
          :documentation "Live: the list of registrations, newest first.
Canceled: the reason, a condition. One cell, so a thread that registers
either gets on the list the cancel takes or sees the reason.")
   (parent :initform nil :accessor %token-parent
           :documentation "(parent-token . registration) while linked.")
   (timer :initform nil :accessor %token-timer
          :documentation "(backend . event-handle) of the deadline while armed."))
  (:documentation "Cooperative cancellation signal. REQUEST-CANCEL sets it once,
with a reason, and runs its ON-CANCEL callbacks. Work that takes a token
stops when it is canceled; CHECK-CANCEL signals the reason."))

(defun cancel-token-p (x) (typep x 'cancel-token))

(defun cancel-token-reason (token)
  "Condition TOKEN was canceled with, or NIL. Works from any thread."
  (let ((state (stack-atomic:atomic-reference-value (%token-state token))))
    (if (listp state) nil state)))

(defun cancel-token-canceled-p (token)
  "True once TOKEN is canceled; its reason is set by then. Works from any thread."
  (and (cancel-token-reason token) t))

(defstruct (%registration (:constructor %make-registration (function)))
  (function nil :type function :read-only t)
  ;; Set by the first of running and removing it.
  (claimed (stack-atomic:make-atomic-flag) :read-only t))

(defun %claim (registration)
  (not (stack-atomic:atomic-flag-test-and-set (%registration-claimed registration))))

(defun %run-cancel-callbacks (registrations reason)
  "Run every callback not removed, then propagate the first error without
replacing it. A callback that exits non-locally does not stop the rest."
  (let ((first-error nil))
    (labels ((run-one (registration)
               (handler-case
                   (when (%claim registration)
                     (funcall (%registration-function registration) reason))
                 (error (condition)
                   (unless first-error (setf first-error condition)))))
             (run-all ()
               (let ((finished nil))
                 (unwind-protect
                      (progn
                        (loop while registrations
                              do (run-one (pop registrations)))
                        (setf finished t))
                   (unless finished (run-all))))))
      (run-all))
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
   its ON-CANCEL callbacks in registration order, once, on this thread. A
   token already canceled keeps its first reason. Every callback runs even
   when one signals; the first error then reaches the caller. Returns TOKEN."
  (check-type token cancel-token)
  (unless (cancel-token-canceled-p token)
    (let* ((reason (or reason
                       (make-condition 'event-canceled :message "canceled")))
           (cell (%token-state token)))
      (check-type reason condition)
      (loop for state = (stack-atomic:atomic-reference-value cell)
            while (listp state)
            when (stack-atomic:atomic-reference-compare-and-set cell state reason)
              do (%disarm token)
                 (%run-cancel-callbacks (reverse state) reason)
                 (return))))
  token)

(defun on-cancel (token function)
  "Call FUNCTION with the reason when TOKEN is canceled, once. Returns a
   registration for REMOVE-ON-CANCEL. On a canceled token FUNCTION runs now,
   on this thread, and the result is NIL.

   Works from any thread. FUNCTION runs on the thread that cancels, normally
   the loop's: one registered by a worker may only do what is safe from there,
   such as shutting down the socket the worker is blocked on."
  (check-type token cancel-token)
  (check-type function function)
  (let ((cell (%token-state token))
        (registration (%make-registration function)))
    (loop
      (let ((state (stack-atomic:atomic-reference-value cell)))
        (cond ((not (listp state))
               (funcall function state)
               (return nil))
              ((stack-atomic:atomic-reference-compare-and-set
                cell state (cons registration state))
               (return registration)))))))

(defun remove-on-cancel (token registration)
  "Drop REGISTRATION (from ON-CANCEL) from TOKEN. True when that stopped its
   function: it has not run and never will. NIL when the function has run, is
   running on another thread, or was removed before. A NIL REGISTRATION is
   ignored. Works from any thread and does not wait for a running function."
  (check-type token cancel-token)
  (when (and registration (%claim registration))
    (stack-atomic:atomic-reference-update
     (%token-state token)
     (lambda (state)
       (if (listp state) (remove registration state :test #'eq) state)))
    t))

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
