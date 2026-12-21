(defpackage #:event-protocol/conformance
  (:use #:cl #:rove #:rove-fixtures #:event-protocol #:event-protocol/promises)
  (:shadowing-import-from #:event-protocol #:run)
  (:export #:*test-backend-maker*
           #:backend-close-loop
           #:backend-wake-call))
(in-package #:event-protocol/conformance)

(defvar *test-backend-maker* nil
  "Thunk → EVENT-BACKEND for the current conformance run.")

(defun backend-close-loop (backend loop)
  (declare (ignore backend))
  (let* ((pkg (symbol-package (class-name (class-of loop))))
         (fn (find-symbol "CLOSE-LOOP" pkg)))
    (when (and fn (fboundp fn))
      (funcall fn loop))))

(defun backend-wake-call (backend loop function)
  (wake-call backend loop function))

(deffixture test-backend ()
  "A fresh backend from *TEST-BACKEND-MAKER*."
  (yield (funcall *test-backend-maker*)))

(deffixture test-loop (test-backend)
  "A fresh loop for TEST-BACKEND, closed on exit."
  (let ((loop (make-event-loop test-backend)))
    (yield loop)
    (backend-close-loop test-backend loop)))

(defun %now ()
  (/ (get-internal-real-time) internal-time-units-per-second))
