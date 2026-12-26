(defpackage #:event-protocol/spec/tests
  (:use #:cl #:rove #:event-protocol #:event-protocol/promises)
  ;; ROVE:RUN vs EVENT-PROTOCOL:RUN
  (:shadowing-import-from #:event-protocol #:run)
  (:local-nicknames (#:mbt #:spec-protocol.mbt)
                    (#:itf #:spec-protocol.itf)
                    (#:spec #:spec-protocol))
  (:import-from #:event-protocol/spec #:task-group-spec)
  (:export #:freeze-spec))
