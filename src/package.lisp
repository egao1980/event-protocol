(defpackage #:event-protocol
  (:use #:cl)
  (:export
   ;; backend / loop
   #:event-backend
   #:event-backend-p
   #:event-loop
   #:event-loop-p
   #:event-loop-closed-p
   #:event-handle
   #:event-handle-p
   #:event-handle-canceled-p
   #:event-handle-loop
   #:event-loop-backend
   #:*default-event-backend-maker*
   #:register-event-backend-maker
   #:*event-backend*
   #:*event-loop*
   #:with-event-backend
   #:with-event-loop-var
   ;; protocol generics
   #:backend-name
   #:make-event-loop
   #:close-event-loop
   #:run
   #:stop
   #:defer
   #:call-soon
   #:sleep*
   #:cancel
   #:register-io
   #:update-io
   #:wake
   #:wake-call
   #:submit
   #:submitted-work-p
   ;; for backends (loop.lisp): the hooks they give
   #:signal-event-loop
   #:break-event-loop
   #:cancel-event-handles
   #:release-event-loop
   ;; and what they use
   #:check-event-loop-open
   #:with-open-event-loop
   #:with-event-loop-run
   #:event-loop-thread-p
   #:event-loop-work-pending-p
   #:run-wake-calls
   #:call-event-callback
   ;; cancel tokens
   #:cancel-token
   #:cancel-token-p
   #:make-cancel-token
   #:cancel-token-canceled-p
   #:cancel-token-reason
   #:request-cancel
   #:on-cancel
   #:remove-on-cancel
   #:check-cancel
   #:cancel-after
   #:close-cancel-token
   #:request-cancel-on-loop
   ;; conditions
   #:event-error
   #:event-error-backend
   #:event-error-loop
   #:event-error-handle
   #:event-error-message
   #:event-loop-error
   #:event-canceled
   #:event-timeout
   #:event-timeout-seconds
   #:event-io-error
   #:unsupported-operation))

(in-package #:event-protocol)
