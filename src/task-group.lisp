(in-package #:event-protocol/promises)

;;; Task groups (#32): structured concurrency over promises.
;;; Python asyncio.TaskGroup, Java StructuredTaskScope.ShutdownOnFailure,
;;; Trio nurseries. Gold twins: tests/conformance/gold/.

(define-condition task-group-error (event-error)
  ((errors :initarg :errors :reader task-group-errors :initform '()
           :documentation "Conditions of the failed children, in failure order."))
  (:report (lambda (c s)
             (format s "task group: ~D task~:P failed~{~%  ~A~}"
                     (length (task-group-errors c)) (task-group-errors c))))
  (:documentation "A task group's children failed (ExceptionGroup). Each
child failure is one entry; a failed nested group is a TASK-GROUP-ERROR entry."))

(define-condition task-group-closed (event-error) ()
  (:documentation "SPAWN-TASK on a task group that is canceling or done."))

(defstruct (%child (:constructor %make-child (promise)))
  promise
  (token nil)
  (value nil)
  (settled nil))

(defclass task-group ()
  ((backend :initarg :backend :reader %group-backend)
   (loop :initarg :loop :reader %group-loop)
   (token :initarg :token :reader task-group-token
          :documentation "CANCEL-TOKEN of the group; children get it. It is
canceled when a child fails, the body signals, the parent token is canceled
or the deadline passes.")
   (state :initform :running :reader task-group-state
          :documentation ":RUNNING, :CANCELING or :DONE.")
   (children :initform '() :accessor %group-children :documentation "Newest first.")
   (pending :initform 0 :accessor %group-pending)
   (body-done :initform nil :accessor %group-body-done)
   (errors :initform '() :accessor %group-errors :documentation "Newest first.")
   (abort :initform nil :accessor %group-abort
          :documentation "Event-handle of the queued abort after a child failure.")
   (starts :initform '() :accessor %group-starts
           :documentation "(child . fn) waiting for the next tick, newest first.")
   (pump :initform nil :accessor %group-pump
         :documentation "Event-handle of the queued start of STARTS.")
   (promise :initform (blackbird-base:make-promise) :reader %group-promise))
  (:documentation "Children started with SPAWN-TASK. The group's promise
settles once every child has settled. The first failure cancels the rest."))

(defun task-group-p (x) (typep x 'task-group))

(defun %guarded (fn on-error)
  "Call FN; an error it signals goes to ON-ERROR (Blackbird's rule: with
   BLACKBIRD:*DEBUG-ON-ERROR* it reaches the debugger instead)."
  (if blackbird:*debug-on-error*
      (funcall fn)
      (handler-case (funcall fn)
        (error (e) (funcall on-error e) nil))))

(defun %own-cancel-p (group condition)
  "CONDITION means the child was canceled, not that it failed: an
   EVENT-CANCELED, except a deadline that is not the group's own."
  (and (typep condition 'event-canceled)
       (or (not (typep condition 'event-timeout))
           (eq condition (cancel-token-reason (task-group-token group))))))

(defun %finish-group (group)
  (when (and (%group-body-done group)
             (zerop (%group-pending group))
             (not (eq (task-group-state group) :done)))
    (setf (slot-value group 'state) :done)
    (dolist (handle (list (shiftf (%group-abort group) nil)
                          (shiftf (%group-pump group) nil)))
      (when handle (cancel (%group-backend group) handle)))
    (let ((token (task-group-token group))
          (promise (%group-promise group)))
      (close-cancel-token token)
      (cond ((%group-errors group)
             (blackbird:signal-error
              promise
              (make-condition 'task-group-error
                              :errors (reverse (%group-errors group))
                              :backend (%group-backend group)
                              :loop (%group-loop group)
                              :message "task group failed")))
            ((cancel-token-canceled-p token)
             (blackbird:signal-error promise (cancel-token-reason token)))
            (t
             (blackbird-base:finish
              promise
              (mapcar #'%child-value (reverse (%group-children group)))))))))

(defun %abort-group (group)
  "Cancel the group's token (and so every child still pending)."
  (setf (%group-abort group) nil)
  (request-cancel (task-group-token group)
                  (make-condition 'event-canceled
                                  :backend (%group-backend group)
                                  :loop (%group-loop group)
                                  :message "task group: a task failed")))

(defun %fail (group condition &key now)
  "Record CONDITION as a failure and cancel the group: NOW, or on the next
   tick so children failing in this tick are all recorded (asyncio runs
   done-callbacks with call_soon)."
  (push condition (%group-errors group))
  (cond (now (%abort-group group))
        ((and (eq (task-group-state group) :running)
              (null (%group-abort group)))
         (setf (%group-abort group)
               (defer (%group-backend group) (%group-loop group)
                      (lambda () (%abort-group group)))))))

(defun %settle-child (group child &key (values nil valuesp) condition)
  (unless (%child-settled child)
    (setf (%child-settled child) t)
    (%forget-handle (%child-promise child))
    (when (%child-token child)
      (close-cancel-token (%child-token child)))
    (when valuesp
      (setf (%child-value child) (first values)))
    (when (and condition (not (%own-cancel-p group condition)))
      (%fail group condition))
    (decf (%group-pending group))
    (%finish-group group)))

(defun %start-child (group child fn)
  "Run FN with the child's own token (canceled with the group's)."
  (let ((promise (%child-promise child))
        (token (make-cancel-token :parent (task-group-token group))))
    (%forget-handle promise)
    (setf (%child-token child) token
          (%cancel-entry promise) (lambda (reason) (request-cancel token reason)))
    (%guarded (lambda ()
                (let ((result (funcall fn token)))
                  (cond ((not (typep result 'blackbird:promise))
                         (blackbird-base:finish promise result))
                        ((%child-settled child))
                        (t
                         (setf (%cancel-entry promise)
                               (lambda (reason)
                                 (request-cancel token reason)
                                 (cancel-promise result reason)))
                         (blackbird:attach-errback
                          result (lambda (c) (blackbird:signal-error promise c)))
                         (blackbird:attach
                          result (lambda (&rest vs)
                                   (apply #'blackbird-base:finish promise vs)))))))
              (lambda (e) (blackbird:signal-error promise e)))))

(defun spawn-task (group fn)
  "Start FN as a child of GROUP on the next tick (asyncio create_task). FN
   takes the child's CANCEL-TOKEN (canceled with the group's) and returns a
   promise or a value; an error it signals is a failure. Returns the child's
   promise: CANCEL-PROMISE on it cancels that child alone (its token too),
   which is no failure.
   Signals TASK-GROUP-CLOSED once GROUP is canceling or done."
  (check-type group task-group)
  (check-type fn function)
  (unless (eq (task-group-state group) :running)
    (error 'task-group-closed
           :backend (%group-backend group) :loop (%group-loop group)
           :message (format nil "task group is ~(~A~)" (task-group-state group))))
  (let* ((promise (make-instance 'event-promise))
         (child (%make-child promise)))
    (push child (%group-children group))
    (incf (%group-pending group))
    (blackbird:attach-errback promise (lambda (c) (%settle-child group child :condition c)))
    (blackbird:attach promise (lambda (&rest vs) (%settle-child group child :values vs)))
    ;; One deferred pump starts the children in spawn order, whatever
    ;; order the backend runs its DEFERs in.
    (push (cons child fn) (%group-starts group))
    (unless (%group-pump group)
      (setf (%group-pump group)
            (defer (%group-backend group) (%group-loop group)
                   (lambda () (%start-pending group)))))
    ;; Canceled before it starts: drop it from the queue.
    (setf (%cancel-entry promise)
          (lambda (reason)
            (declare (ignore reason))
            (setf (%group-starts group)
                  (delete child (%group-starts group) :key #'car))))
    promise))

(defun %start-pending (group)
  (setf (%group-pump group) nil)
  (loop for (child . fn) in (reverse (shiftf (%group-starts group) '()))
        unless (%child-settled child)
          do (%start-child group child fn)))

(defun task-group (fn &key token timeout (backend *event-backend*) (loop *event-loop*))
  "Promise of a task group. Calls FN with the TASK-GROUP; FN starts children
   with SPAWN-TASK; its value is ignored. The promise resolves to the
   children's values in spawn order (NIL for a child canceled alone) once
   all have settled.

   The first failure (a child or FN signals or rejects) cancels the group's
   token, so every other child is canceled; the promise then rejects with a
   TASK-GROUP-ERROR holding every failure. Canceled children are no failure.
   TOKEN is a parent CANCEL-TOKEN: canceling it cancels the group, which
   rejects with its reason. TIMEOUT (seconds) cancels the group with an
   EVENT-TIMEOUT. A child passes its token to the promises it makes and to
   nested TASK-GROUPs (:TOKEN), so canceling reaches the work itself."
  (let* ((backend (%require-backend backend))
         (loop (or loop (error 'event-error :backend backend
                                            :message "task-group: bind *event-loop* or pass :loop")))
         (group (make-instance 'task-group
                               :backend backend :loop loop
                               :token (make-cancel-token :parent token :timeout timeout
                                                         :backend backend :loop loop))))
    (on-cancel (task-group-token group)
               (lambda (reason)
                 (when (eq (task-group-state group) :running)
                   (setf (slot-value group 'state) :canceling))
                 (dolist (child (reverse (%group-children group)))
                   (unless (%child-settled child)
                     (cancel-promise (%child-promise child) reason)))))
    (unless (cancel-token-canceled-p (task-group-token group))
      (%guarded (lambda () (funcall fn group))
                (lambda (e) (%fail group e :now t))))
    (setf (%group-body-done group) t)
    (%finish-group group)
    (%group-promise group)))

(defmacro with-task-group ((var &rest options &key token timeout &allow-other-keys)
                           &body body)
  "Run BODY with VAR bound to a fresh TASK-GROUP, then AWAIT it on the bound
   loop: returns the children's values, or signals TASK-GROUP-ERROR or the
   cancel reason. OPTIONS go to TASK-GROUP (:TOKEN :TIMEOUT :BACKEND :LOOP).
   Call it from outside the loop, like AWAIT; inside a child use TASK-GROUP."
  (declare (ignore token timeout))
  `(await (task-group (lambda (,var) ,@body) ,@options)))
