;;;; Edge cases for event-protocol#26: AWAIT on settled / multi-value
;;;; promises, its timeout condition and timer, GATHER rejection and plain
;;;; values, RUN-PROMISE cleanup on every exit. Null backend, no natives.

(in-package #:event-protocol/promises/tests)

(defclass %recording-backend (null-backend)
  ((runs :initform 0 :accessor backend-runs)
   (timers :initform '() :accessor backend-timers)
   (closed :initform '() :accessor backend-closed)))

(defmethod run :before ((backend %recording-backend) loop &key stop-when-idle)
  (declare (ignore loop stop-when-idle))
  (incf (backend-runs backend)))

(defmethod sleep* :around ((backend %recording-backend) loop seconds &key callback)
  (declare (ignore loop seconds callback))
  (let ((handle (call-next-method)))
    (push handle (backend-timers backend))
    handle))

(defmethod close-event-loop ((backend %recording-backend) loop)
  (push loop (backend-closed backend))
  nil)

(defmacro %with-recording-loop ((backend loop) &body body)
  `(let* ((,backend (make-instance '%recording-backend))
          (,loop (make-event-loop ,backend)))
     (declare (ignorable ,loop))
     (with-event-backend (,backend)
       (with-event-loop-var (,loop)
         ,@body))))

(deftest await-settled-promise-does-not-run-the-loop
  (%with-recording-loop (backend loop)
    (ok (eql 5 (await (blackbird:with-promise (resolve reject) (resolve 5)))))
    (ok (zerop (backend-runs backend))
        "a settled promise returns without RUN (a STOP before RUN would end the next run)")))

(deftest await-returns-all-values
  (%with-recording-loop (backend loop)
    (ok (equal '(1 2)
               (multiple-value-list
                (await (blackbird:attach (sleep-promise loop 0)
                                         (lambda (&rest ignore)
                                           (declare (ignore ignore))
                                           (values 1 2)))))))))

(deftest await-timeout-is-typed
  (%with-recording-loop (backend loop)
    (let ((c (handler-case (await (blackbird:with-promise (resolve reject) nil)
                                  :timeout 0.5)
               (event-error (e) e))))
      (ok (typep c 'await-timeout) (format nil "got ~S" (type-of c)))
      (ok (and (typep c 'await-timeout) (eql 0.5 (await-timeout-seconds c)))))))

(deftest await-cancels-its-timer-when-settled
  (%with-recording-loop (backend loop)
    (ok (eq :ok (await (defer-promise loop (lambda () :ok)) :timeout 30)))
    (let ((timer (first (backend-timers backend))))
      (ok (and timer (event-handle-canceled-p timer))
          "the :timeout timer does not stay pending on the loop"))))

(deftest await-cleans-up-on-a-non-local-exit
  "event-protocol#47 (8): a THROW out of AWAIT cancels its timer and drops its
token registration, so a later RUN :STOP-WHEN-IDLE T is not held by them."
  (%with-recording-loop (backend loop)
    (let ((token (make-cancel-token))
          (fired nil))
      (defer backend loop (lambda () (throw :out :thrown)))
      (ok (eq :thrown (catch :out
                        (await (blackbird:with-promise (resolve reject) nil)
                               :timeout 30 :token token))))
      (let ((timer (first (backend-timers backend))))
        (ok (and timer (event-handle-canceled-p timer)) "the timeout timer is canceled"))
      ;; A registration left on TOKEN would run AWAIT's SETTLE here.
      (on-cancel token (lambda (reason) (declare (ignore reason)) (setf fired t)))
      (request-cancel token)
      (ok fired)
      (let ((runs (backend-runs backend)))
        (run backend loop :stop-when-idle t)
        (ok (= (1+ runs) (backend-runs backend)) "RUN :STOP-WHEN-IDLE T returns")))))

(deftest promise-state-of-plain-blackbird-promises
  "event-protocol#47 (12): PROMISE-STATE through Blackbird's public API only."
  (ok (eq :pending (promise-state (blackbird:with-promise (resolve reject) nil))))
  (ok (eq :resolved (promise-state (blackbird:with-promise (resolve reject) (resolve 1)))))
  (ok (eq :resolved (promise-state (blackbird:with-promise (resolve reject) (resolve)))))
  (let ((p (blackbird:with-promise (resolve reject)
             (reject (make-condition 'event-error :message "boom")))))
    (ok (eq :rejected (promise-state p)))
    (ok (eq :rejected (promise-state p)) "asking twice gives the same answer")
    (ok (signals (wait-promise p) 'event-error) "the rejection is still delivered"))
  (let ((p (blackbird:with-promise (resolve reject) nil)))
    (ok (eq :pending (promise-state p)))
    (let ((chained (blackbird:attach p (lambda (x) x))))
      (blackbird:signal-error p (make-condition 'event-error :message "late"))
      (ok (eq :rejected (promise-state p)) "pending, then rejected")
      (ok (eq :rejected (promise-state chained)) "the rejection reaches a chained promise"))))

(deftest await-rejects-a-non-promise
  (%with-recording-loop (backend loop)
    (ok (signals (await 42) 'type-error))))

(deftest gather-rejects-with-the-first-error
  (%with-recording-loop (backend loop)
    (ok (signals (await (gather (defer-promise loop (lambda () 1))
                                (defer-promise loop (lambda () (error '%await-boom)))
                                (%settled-later loop 3)))
                 '%await-boom))))

(deftest gather-accepts-plain-values-and-nothing
  (%with-recording-loop (backend loop)
    (ok (equal '(1 2) (await (gather 1 (defer-promise loop (lambda () 2))))))
    (ok (null (await (gather))) "(gather) → NIL")))

(deftest run-promise-closes-the-loop-on-every-exit
  (let ((backend (make-instance '%recording-backend)))
    (testing "a rejected promise"
      (ok (signals (run-promise (lambda ()
                                  (defer-promise *event-loop* (lambda () (error '%await-boom))))
                                :backend backend)
                   '%await-boom))
      (ok (= 1 (length (backend-closed backend)))))
    (testing "THUNK signals before returning a promise"
      (ok (signals (run-promise (lambda () (error '%await-boom)) :backend backend)
                   '%await-boom))
      (ok (= 2 (length (backend-closed backend)))))
    (testing "the timeout"
      (ok (signals (run-promise (lambda () (blackbird:with-promise (resolve reject) nil))
                                :backend backend :timeout 0)
                   'await-timeout))
      (ok (= 3 (length (backend-closed backend)))))
    (testing "THUNK returns a plain value"
      (ok (equal '(:a :b) (multiple-value-list
                           (run-promise (lambda () (values :a :b)) :backend backend))))
      (ok (= 4 (length (backend-closed backend)))))))

(deftest run-promise-needs-a-backend
  (let ((*event-backend* nil)
        (*default-event-backend-maker* nil))
    (ok (signals (run-promise (lambda () 1)) 'event-error))))

(deftest default-backend-selection
  (let ((*default-event-backend-maker* nil)
        (*event-backend* nil)
        (*event-loop* nil)
        (first (make-instance '%recording-backend))
        (second (make-instance '%recording-backend)))
    (flet ((current () *event-backend*))
      (register-event-backend-maker (constantly first))
      (register-event-backend-maker (constantly second))
      (ok (eq first (run-promise #'current)))
      (register-event-backend-maker (constantly second) :preferred t)
      (register-event-backend-maker (constantly first))
      (ok (eq second (run-promise #'current)))
      (with-event-backend (first)
        (ok (eq first (run-promise #'current)))
        (ok (eq second (run-promise #'current :backend second))))
      (ok (null *event-backend*))
      (ok (null *event-loop*)))))

(deftest await-owns-only-temporary-loops
  (let ((*event-backend* nil)
        (*event-loop* nil)
        (backend (make-instance '%recording-backend)))
    (let ((*default-event-backend-maker* (constantly backend)))
      (ok (eq backend (await (lambda (resolve reject)
                               (declare (ignore reject))
                               (funcall resolve *event-backend*)))))
      (ok (eql 5 (await (blackbird:with-promise (resolve reject) (resolve 5)))))
      (ok (signals (await (blackbird:with-promise (resolve reject) nil)
                          :timeout 0.5)
                   'await-timeout))
      (ok (= 3 (length (remove-duplicates (backend-closed backend)))))
      (ok (null *event-loop*))
      (ok (null *event-backend*))
      (%with-recording-loop (bound loop)
        (ok (eq loop (await (lambda (resolve reject)
                              (declare (ignore reject))
                              (funcall resolve *event-loop*)))))
        (ok (null (backend-closed bound)))))))
