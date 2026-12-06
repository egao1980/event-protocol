(in-package #:event-protocol/promises/tests)

;;; Cancel tokens on promises + task groups (#32), on the null backend.
;;; Timing-dependent twins of asyncio.TaskGroup live in the conformance suite.

(define-condition boom (error)
  ((tag :initarg :tag :reader boom-tag))
  (:report (lambda (c s) (format s "boom ~A" (boom-tag c)))))

(defmacro with-null-loop ((backend loop) &body body)
  `(let* ((,backend (make-instance 'null-backend))
          (,loop (make-event-loop ,backend)))
     (declare (ignorable ,loop))
     (with-event-backend (,backend)
       (with-event-loop-var (,loop)
         ,@body))))

(defun never-promise (token)
  "A promise only TOKEN settles: a child that waits until canceled."
  (link-cancel-token (blackbird-base:make-promise) token))

(defun failing-child (tag)
  (lambda (token)
    (declare (ignore token))
    (defer-promise *event-loop* (lambda () (error 'boom :tag tag)))))

(defun rejection (promise)
  "The condition PROMISE was rejected with, or NIL."
  (let (err)
    (blackbird:attach-errback promise (lambda (e) (setf err e)))
    err))

;;; Tokens on promises

(deftest sleep-promise-token-cancels
  (with-null-loop (backend loop)
    (let* ((token (make-cancel-token))
           (p (sleep-promise loop 10 :token token))
           (reason (make-condition 'event-canceled :message "stop")))
      (request-cancel token reason)
      (ok (eq reason (rejection p)))
      (run backend loop :stop-when-idle t))))

(deftest defer-promise-canceled-token-never-runs
  (with-null-loop (backend loop)
    (let* ((token (make-cancel-token))
           (ran nil))
      (request-cancel token)
      (let ((p (defer-promise loop (lambda () (setf ran t)) :token token)))
        (run backend loop :stop-when-idle t)
        (ng ran)
        (ok (typep (rejection p) 'event-canceled))))))

(deftest cancel-promise-takes-a-reason
  (with-null-loop (backend loop)
    (let ((p (sleep-promise loop 1))
          (reason (make-condition 'event-canceled :message "why")))
      (cancel-promise p reason)
      (ok (eq reason (rejection p))))))

(deftest await-token-signals-reason
  (with-null-loop (backend loop)
    (let ((token (make-cancel-token)))
      (defer backend loop (lambda () (request-cancel token)))
      (ok (signals (await (lambda (resolve reject)
                            (declare (ignore resolve reject)))
                          :token token)
                   'event-canceled)))))

(deftest settled-promise-drops-token-callback
  (with-null-loop (backend loop)
    (let* ((token (make-cancel-token))
           (p (defer-promise loop (lambda () :done) :token token)))
      (run backend loop :stop-when-idle t)
      (request-cancel token)
      (ok (null (rejection p))))))

;;; Task groups

(deftest group-all-ok-in-spawn-order
  (with-null-loop (backend loop)
    (ok (equal '(1 2 3)
               (with-task-group (g)
                 (spawn-task g (lambda (tok) (declare (ignore tok))
                                 (defer-promise loop (lambda () 1))))
                 (spawn-task g (lambda (tok) (sleep-promise loop 0 :token tok)
                                 (defer-promise loop (lambda () 2))))
                 (spawn-task g (lambda (tok) (declare (ignore tok)) 3)))))))

(deftest group-empty-resolves-nil
  (with-null-loop (backend loop)
    (ok (null (with-task-group (g) (declare (ignore g)))))))

(deftest group-failure-cancels-siblings
  (with-null-loop (backend loop)
    (let* ((sibling nil)
           (err (handler-case
                    (with-task-group (g)
                      (spawn-task g (failing-child :a))
                      (setf sibling (spawn-task g #'never-promise)))
                  (task-group-error (e) e))))
      (ok (typep err 'task-group-error))
      (ok (typep err 'event-error))
      (ok (equal '(:a) (mapcar #'boom-tag (task-group-errors err))))
      (ok (typep (rejection sibling) 'event-canceled)))))

(deftest group-errors-keep-every-failure
  (with-null-loop (backend loop)
    (let ((err (handler-case
                   (with-task-group (g)
                     (spawn-task g (failing-child :a))
                     (spawn-task g (failing-child :b))
                     (spawn-task g #'never-promise))
                 (task-group-error (e) e))))
      (ok (equal '(:a :b) (mapcar #'boom-tag (task-group-errors err)))))))

(deftest group-sync-child-error-is-a-failure
  (with-null-loop (backend loop)
    (let ((err (handler-case
                   (with-task-group (g)
                     (spawn-task g (lambda (tok) (declare (ignore tok))
                                     (error 'boom :tag :sync))))
                 (task-group-error (e) e))))
      (ok (equal '(:sync) (mapcar #'boom-tag (task-group-errors err)))))))

(deftest group-body-error-cancels-unstarted-children
  (with-null-loop (backend loop)
    (let* ((started nil)
           (err (handler-case
                    (with-task-group (g)
                      (spawn-task g (lambda (tok) (setf started t) (never-promise tok)))
                      (error 'boom :tag :body))
                  (task-group-error (e) e))))
      (ok (equal '(:body) (mapcar #'boom-tag (task-group-errors err))))
      (ng started))))

(deftest group-parent-token-cancels
  (with-null-loop (backend loop)
    (let* ((parent (make-cancel-token))
           (reason (make-condition 'event-canceled :message "outer")))
      (defer backend loop (lambda () (request-cancel parent reason)))
      (ok (eq reason
              (handler-case
                  (with-task-group (g :token parent)
                    (spawn-task g #'never-promise)
                    (spawn-task g #'never-promise))
                (event-canceled (e) e)))))))

(deftest group-canceled-parent-skips-body
  (with-null-loop (backend loop)
    (let ((parent (make-cancel-token))
          (ran nil))
      (request-cancel parent)
      (ok (signals (with-task-group (g :token parent)
                     (declare (ignore g))
                     (setf ran t))
                   'event-canceled))
      (ng ran))))

(deftest group-child-canceled-alone-is-not-a-failure
  (with-null-loop (backend loop)
    (ok (equal '(nil 2)
               (with-task-group (g)
                 (let ((a (spawn-task g #'never-promise)))
                   (spawn-task g (lambda (tok) (declare (ignore tok))
                                   (defer-promise loop (lambda ()
                                                         (cancel-promise a)
                                                         2))))))))))

(deftest group-nested-failure-propagates
  (with-null-loop (backend loop)
    (let* ((outer-sibling nil)
           (err (handler-case
                    (with-task-group (g)
                      (setf outer-sibling (spawn-task g #'never-promise))
                      (spawn-task g (lambda (tok)
                                      (task-group
                                       (lambda (inner)
                                         (spawn-task inner (failing-child :y))
                                         (spawn-task inner #'never-promise))
                                       :token tok))))
                  (task-group-error (e) e))))
      (ok (= 1 (length (task-group-errors err))))
      (let ((inner (first (task-group-errors err))))
        (ok (typep inner 'task-group-error))
        (ok (equal '(:y) (mapcar #'boom-tag (task-group-errors inner)))))
      (ok (typep (rejection outer-sibling) 'event-canceled)))))

(deftest group-spawn-after-done-signals
  (with-null-loop (backend loop)
    (let (group)
      (with-task-group (g) (setf group g))
      (ok (eq :done (task-group-state group)))
      (ok (signals (spawn-task group #'never-promise) 'task-group-closed)))))

(deftest group-spawn-while-canceling-signals
  (with-null-loop (backend loop)
    (let ((spawn-result nil))
      (handler-case
          (with-task-group (g)
            (spawn-task g (failing-child :a))
            (spawn-task g (lambda (tok)
                            (on-cancel tok
                                       (lambda (r)
                                         (declare (ignore r))
                                         (setf spawn-result
                                               (handler-case
                                                   (progn (spawn-task g #'never-promise) :ok)
                                                 (task-group-closed () :error)))))
                            (never-promise tok))))
        (task-group-error () nil))
      (ok (eq :error spawn-result)))))

(deftest group-token-is-closed-after
  (with-null-loop (backend loop)
    (let* ((parent (make-cancel-token))
           group)
      (with-task-group (g :token parent) (setf group g))
      (request-cancel parent)
      (ng (cancel-token-canceled-p (task-group-token group))))))
