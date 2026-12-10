(defpackage #:event-protocol/promises
  (:use #:cl #:event-protocol)
  (:nicknames #:stack-event-promises)
  (:shadowing-import-from #:event-protocol #:run)
  (:export #:await
           #:await-timeout
           #:await-timeout-seconds
           #:gather
           #:run-promise
           #:defer-promise
           #:sleep-promise
           #:submit-promise
           #:cancel-promise
           #:link-cancel-token
           #:make-promise
           #:wait-promise
           #:promise-state
           #:on-settled
           ;; task groups
           #:task-group
           #:task-group-p
           #:task-group-token
           #:task-group-state
           #:spawn-task
           #:with-task-group
           #:task-group-error
           #:task-group-errors
           #:task-group-closed))

(in-package #:event-protocol/promises)
