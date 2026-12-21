(in-package #:event-protocol/conformance)

;;; Inspired by CPython test_events reader/writer cancel + libuv test-poll.c
;;; PSF / MIT — original Rove tests.
;;;
;;; Pipe IO smoke is SBCL+Unix (sb-unix). Windows / ABCL / CCL skip —
;;; backends cover register-io with their own channel/FD types.

(defun %unix-pipe ()
  #+(and sbcl (not windows))
  (multiple-value-bind (r w) (sb-unix:unix-pipe)
    (values r w))
  #-(and sbcl (not windows))
  (values nil nil))

(defun %write-byte (fd byte)
  #+(and sbcl (not windows))
  (let ((buf (make-array 1 :element-type '(unsigned-byte 8) :initial-element byte)))
    (sb-sys:with-pinned-objects (buf)
      (sb-unix:unix-write fd (sb-sys:vector-sap buf) 0 1)))
  #-(and sbcl (not windows))
  (declare (ignore fd byte)))

(defun %close-fd (fd)
  (when fd
    #+(and sbcl (not windows))
    (ignore-errors (sb-unix:unix-close fd))))

(defun %skip-unix-pipe ()
  #+(and sbcl (not windows)) nil
  #-(and sbcl (not windows)) t)

(deftest register-io-read-ready
  "asyncio add_reader / libuv poll: pipe becomes readable."
  (if (%skip-unix-pipe)
      (skip "SBCL Unix pipe smoke; other impls use backend-specific channels")
      (let ((seen nil) io-handle watchdog)
        (multiple-value-bind (read-fd write-fd) (%unix-pipe)
          (unless read-fd (error "unix-pipe failed"))
          (unwind-protect
               (with-fixtures ((backend test-backend) (loop test-loop))
                 (with-event-backend (backend)
                   (setf io-handle
                         (register-io
                          backend loop read-fd :read
                          (lambda (status &optional code)
                            (declare (ignore code))
                            (push status seen)
                            (when io-handle (cancel backend io-handle))
                            (when watchdog (cancel backend watchdog))
                            (stop backend loop))))
                   (%write-byte write-fd 65)
                   (setf watchdog
                         (sleep* backend loop 0.5 :callback (lambda () (stop backend loop))))
                   (run backend loop :stop-when-idle t)))
            (%close-fd read-fd)
            (%close-fd write-fd)))
        (ok (member :ok seen)))))

(deftest register-io-cancel-before-ready
  "asyncio test_reader_callback_cancel: cancel before data → no callback."
  (if (%skip-unix-pipe)
      (skip "SBCL Unix pipe")
      (let ((seen nil) io-handle)
        (multiple-value-bind (read-fd write-fd) (%unix-pipe)
          (unless read-fd (error "unix-pipe failed"))
          (unwind-protect
               (with-fixtures ((backend test-backend) (loop test-loop))
                 (with-event-backend (backend)
                   (setf io-handle
                         (register-io backend loop read-fd :read
                                      (lambda (status &optional code)
                                        (declare (ignore code))
                                        (push status seen))))
                   (cancel backend io-handle)
                   (sleep* backend loop 0.05 :callback (lambda ()))
                   (run backend loop :stop-when-idle t)))
            (%close-fd read-fd)
            (%close-fd write-fd)))
        (ok (null seen))
        (ok (event-handle-canceled-p io-handle)))))

(deftest register-io-write-ready
  "Writable interest on pipe write end should fire promptly."
  (if (%skip-unix-pipe)
      (skip "SBCL Unix pipe")
      (let ((seen nil) io-handle watchdog)
        (multiple-value-bind (read-fd write-fd) (%unix-pipe)
          (unless read-fd (error "unix-pipe failed"))
          (unwind-protect
               (with-fixtures ((backend test-backend) (loop test-loop))
                 (with-event-backend (backend)
                   (setf io-handle
                         (register-io
                          backend loop write-fd :write
                          (lambda (status &optional code)
                            (declare (ignore code))
                            (push status seen)
                            (when io-handle (cancel backend io-handle))
                            (when watchdog (cancel backend watchdog))
                            (stop backend loop))))
                   (setf watchdog
                         (sleep* backend loop 0.5 :callback (lambda () (stop backend loop))))
                   (run backend loop :stop-when-idle t)))
            (%close-fd read-fd)
            (%close-fd write-fd)))
        (ok (member :ok seen)))))

(deftest update-io-changes-direction
  "update-io switches interest on the same handle (no second register-io)."
  (if (%skip-unix-pipe)
      (skip "SBCL Unix pipe")
      (let ((seen nil) io-handle watchdog)
        (multiple-value-bind (read-fd write-fd) (%unix-pipe)
          (unless read-fd (error "unix-pipe failed"))
          (unwind-protect
               (with-fixtures ((backend test-backend) (loop test-loop))
                 (with-event-backend (backend)
                   (setf io-handle
                         (register-io
                          backend loop read-fd :write
                          (lambda (status &optional code)
                            (declare (ignore status code))
                            (push :unexpected seen)
                            (stop backend loop))))
                   (update-io backend io-handle :none)
                   (update-io backend io-handle :read
                              :callback
                              (lambda (status &optional code)
                                (declare (ignore code))
                                (push status seen)
                                (when io-handle (cancel backend io-handle))
                                (when watchdog (cancel backend watchdog))
                                (stop backend loop)))
                   (%write-byte write-fd 66)
                   (setf watchdog
                         (sleep* backend loop 0.5 :callback (lambda () (stop backend loop))))
                   (run backend loop :stop-when-idle t)))
            (%close-fd read-fd)
            (%close-fd write-fd)))
        (ok (member :ok seen))
        (ok (not (member :unexpected seen))))))
