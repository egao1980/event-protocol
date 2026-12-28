(in-package #:event-protocol)

;;; Protocol-only types. Backends subclass these and specialize the generics.
;;; See cl-stack docs/capabilities/event-protocol.md

(defclass event-backend ()
  ((name :initarg :name :reader backend-name :initform "unknown")))

(defun event-backend-p (x) (typep x 'event-backend))

(defclass event-loop ()
  ((backend :initarg :backend :reader event-loop-backend :type event-backend)
   ;; SUBMIT tasks not finished yet (#54), see SUBMITTED-WORK-P.
   (submitted :initform (stack-atomic:make-atomic-integer) :reader %submitted)
   (wake-queue :initform (stack-atomic:make-atomic-reference :value '()) :reader %wake-queue)
   ;; #61: STATE-LOCK guards STATE, RUNNER and each native wake. Whoever finds a
   ;; closing loop without a runner releases it: RUN when it leaves, else the
   ;; close. Other closes wait for CLOSED-CV.
   (state-lock :initform (stack-concurrency:make-lock :name "event-loop state")
               :reader %state-lock)
   (closed-cv :initform (stack-concurrency:make-condition-variable :name "event-loop closed")
              :reader %closed-cv)
   (state :initform :open :accessor %state :type (member :open :closing :closed))
   (runner :initform nil :accessor %runner :documentation "The thread in RUN, or NIL.")
   (escaped :initform nil :accessor %escaped
            :documentation "The condition a callback left for RUN to signal.")))

(defun event-loop-p (x) (typep x 'event-loop))

(defun event-loop-closed-p (loop)
  "True from the moment CLOSE-EVENT-LOOP is called on LOOP. Any thread."
  (not (eq :open (%state loop))))

(defun check-event-loop-open (loop)
  "LOOP, or an EVENT-LOOP-ERROR when it is closed."
  (when (event-loop-closed-p loop)
    (error 'event-loop-error :loop loop :message "event loop is closed"))
  loop)

(defun submitted-work-p (loop)
  "True while a SUBMIT task of LOOP has not finished. For the idle check of a
backend's RUN. A finished task has queued its callback with WAKE-CALL already,
so look here first and at the wake queue second: the other way round can miss
a callback. When the last task finishes, LOOP gets a WAKE.

Only tasks that go through SUBMIT's default method count: a backend that
specializes SUBMIT to supply an executor calls the next method."
  (plusp (stack-atomic:atomic-integer-value (%submitted loop))))

(defclass event-handle ()
  ((loop :initarg :loop :reader event-handle-loop)
   (canceled :initform nil :accessor event-handle-canceled-p)))

(defun event-handle-p (x) (typep x 'event-handle))

(defvar *default-event-backend-maker* nil
  "Zero-argument constructor for the default backend. Bind to NIL to disable it.")

(defun register-event-backend-maker (maker &key preferred)
  "Register MAKER without calling it and return the selected constructor.
   Keep the first registration unless PREFERRED is true."
  (check-type maker function)
  (when (or preferred (null *default-event-backend-maker*))
    (setf *default-event-backend-maker* maker))
  *default-event-backend-maker*)

(defvar *event-backend* nil
  "Current EVENT-BACKEND. Required while running loop ops.")

(defvar *event-loop* nil
  "Current EVENT-LOOP, bound inside RUN / WITH-EVENT-LOOP-VAR.")

(defmacro with-event-backend ((backend) &body body)
  `(let ((*event-backend* ,backend))
     ,@body))

(defmacro with-event-loop-var ((loop) &body body)
  `(let ((*event-loop* ,loop))
     ,@body))

(defgeneric make-event-loop (backend &key)
  (:documentation "Create a new EVENT-LOOP for BACKEND."))

(defgeneric close-event-loop (backend loop)
  (:documentation "Close LOOP and release its native resources (descriptor, wake
handle, submit threads). Handles still pending on LOOP are canceled without
running their callbacks. Idempotent. From its start on, LOOP takes no more work.

Any thread may call it, at any time:

- LOOP is not in RUN: it is released before this returns.
- LOOP is in RUN on another thread: that RUN returns after its current callback
  and releases LOOP. This waits for it.
- In a callback of LOOP: this returns at once, no other callback runs, and RUN
  releases LOOP when it returns.

It does not wait for a SUBMIT thunk that is still running; its result is dropped.

A caller that made LOOP with MAKE-EVENT-LOOP owns it and must close it:
an unclosed libuv loop keeps its kqueue/epoll descriptor for the life of the
process."))

(defgeneric run (backend loop &key stop-when-idle)
  (:documentation "Enter the event loop until STOP or, with STOP-WHEN-IDLE (the
default), until LOOP is idle. With :STOP-WHEN-IDLE NIL only STOP or
CLOSE-EVENT-LOOP ends it. One thread at a time: EVENT-LOOP-ERROR when LOOP is in
RUN on another thread, or closed.

LOOP is idle when nothing is left that can call back on it. These are work:

- a function given to DEFER, a SLEEP* timer or a REGISTER-IO handle, not canceled;
- a function queued by WAKE-CALL that has not run;
- a SUBMIT task: until its thunk has finished, normally or by an error, and the
  callback or error callback has run. A thunk without a callback counts too.

Work added by a callback, another SUBMIT included, counts like any other.

A SUBMIT thunk that never returns therefore keeps a default RUN going, and so
does an EXECUTOR that drops a task it took. That is intended. The way out is
STOP: it does not wait for outstanding work. A thunk still running then runs
on, and its callback stays queued for the next RUN of LOOP; CLOSE-EVENT-LOOP
drops it.

An ERROR in a callback is a warning and LOOP goes on. Any other
SERIOUS-CONDITION a callback does not handle stops LOOP and is signalled by RUN;
LOOP can RUN again.

The conformance tests in idle.lisp and callbacks.lisp check this."))

(defgeneric stop (backend loop)
  (:documentation "Request loop exit after the current callback. Any thread may call
it; from another thread it wakes a blocked LOOP. EVENT-LOOP-ERROR when LOOP is
closed, except in a callback of LOOP.

On a LOOP that is not running, the stop is kept: the next RUN returns at once,
without waiting for work, and uses the stop up, so the RUN after it runs
normally (libuv's uv_stop). Every backend follows this; the conformance test
STOP-BEFORE-RUN checks it."))

(defgeneric defer (backend loop function &key)
  (:documentation "Schedule FUNCTION on LOOP (next tick). Returns an EVENT-HANDLE."))

(defgeneric call-soon (backend loop function &key)
  (:documentation "Alias of DEFER for asyncio-shaped call sites.")
  (:method ((backend event-backend) loop function &key)
    (defer backend loop function)))

(defgeneric sleep* (backend loop seconds &key &allow-other-keys)
  (:documentation "Schedule a timer that calls :CALLBACK (no arguments) after
SECONDS; returns an EVENT-HANDLE. Facade layers may wrap this as a promise.
&ALLOW-OTHER-KEYS: callers pass :CALLBACK, which every backend method takes,
without a style warning (#30); a method with a bare &KEY stays congruent."))

(defgeneric cancel (backend handle)
  (:documentation "Cancel HANDLE if still pending.")
  (:method ((backend event-backend) (handle event-handle))
    (setf (event-handle-canceled-p handle) t)
    handle))

(defgeneric register-io (backend loop fd direction callback &key)
  (:documentation "Register interest in FD. DIRECTION is :READ, :WRITE, or :READ-WRITE.
Returns an EVENT-HANDLE.

CALLBACK is called on the loop thread as (STATUS &optional CODE) each time
FD is ready, and must accept both forms:

  (funcall callback :ok)          FD is ready for DIRECTION.
  (funcall callback :error)       the poll failed; no backend code.
  (funcall callback :error code)  the poll failed; CODE is the backend's
                                  status (event-backend-libuv: the negative
                                  UV_E* code it got, e.g. UV_EBADF on POLLERR).

After :ERROR the FD is in an unknown state: the owner should treat it as a
connection failure, cancel the handle and close the FD. A backend that
catches an error signalled from CALLBACK only warns, so a CALLBACK that
cannot take two arguments loses the error and its owner never completes
(http-backend-async#62).")
  (:method ((backend event-backend) loop fd direction callback &key)
    (declare (ignore loop fd direction callback))
    (%unsupported backend 'register-io)))

(defgeneric update-io (backend handle direction &key callback)
  (:documentation "Change interest on an existing REGISTER-IO handle without
destroying it. DIRECTION is :READ, :WRITE, :READ-WRITE, or :NONE (stop interest,
keep the handle for later UPDATE-IO). Optional CALLBACK replaces the prior one
and is called the same way as REGISTER-IO's: (STATUS &optional CODE).

Backends that watch FDs (libuv poll / libev io) must implement this — cancel +
re-register-io on the same FD races with async close (libuv UV_EEXIST).")
  (:method ((backend event-backend) handle direction &key callback)
    (declare (ignore handle direction callback))
    (%unsupported backend 'update-io)))

(defgeneric wake (backend loop)
  (:documentation "Wake LOOP from another thread so deferred work can run.
EVENT-LOOP-ERROR when LOOP is closed."))

(defgeneric wake-call (backend loop function)
  (:documentation "Enqueue FUNCTION on LOOP and wake it (thread-safe).
asyncio call_soon_threadsafe. FUNCTION runs on the loop thread.

Signals EVENT-LOOP-ERROR when LOOP is closed, and only when FUNCTION was not
queued: a caller that sees the error knows FUNCTION will not run. A normal
return means it was queued. It may have run by then, and LOOP may even be
closed. A queued FUNCTION that has not run when LOOP is closed is dropped."))

(defun %finish-submitted (backend loop)
  "A task of LOOP is done. The last one wakes LOOP: a default RUN may be idle now."
  (when (zerop (stack-atomic:atomic-integer-decf (%submitted loop)))
    (handler-case (wake backend loop)
      (event-loop-error () nil))))      ; closed meanwhile

(defun %hop-off (backend loop executor task)
  "Give TASK to EXECUTOR; it counts as work of LOOP until it has finished. The
first of TASK starting and EXECUTOR exiting non-locally claims the one
decrement: EXECUTOR may signal after it ran TASK, or handed it to a thread."
  (let ((claimed (stack-atomic:make-atomic-flag))
        (returned nil))
    (flet ((claim () (not (stack-atomic:atomic-flag-test-and-set claimed))))
      (stack-atomic:atomic-integer-incf (%submitted loop))
      (unwind-protect
           (progn
             (funcall executor
                      (lambda ()
                        (let ((counted (claim)))
                          (unwind-protect (funcall task)
                            (when counted
                              (%finish-submitted backend loop))))))
             (setf returned t))
        (when (and (not returned) (claim))
          (%finish-submitted backend loop))))))

(defgeneric submit (backend loop thunk &key callback error-callback executor)
  (:documentation "THUNK off LOOP's thread. CALLBACK/ERROR-CALLBACK on LOOP via WAKE-CALL.

EXECUTOR is a function of one thunk (the hop-off runner), or NIL.
Protocol default: EXECUTOR must be a function — hop-off, then hop-back via WAKE-CALL.
NIL is unsupported here: backends specialize and supply their own default runner
(typically a per-loop pool from cl-stack-executors, or any other thunk runner).
submit does not name a pool type. Do not specialize libuv onto uv_queue_work
for blocking I/O.

The task is work of LOOP until it has finished: a default RUN waits for it (see
RUN, SUBMITTED-WORK-P), so EXECUTOR must run every task it takes. One that
signals before the task started has refused it, and nothing is waited for.

An error in THUNK goes to ERROR-CALLBACK; without one it is a warning on the
thread that ran THUNK. Either way the task has finished.

On a closed LOOP it signals EVENT-LOOP-ERROR before EXECUTOR is called. When LOOP
is closed while THUNK runs, its value or error is dropped without a warning.")
  (:method ((backend event-backend) loop thunk &key callback error-callback executor)
    (check-type thunk function)
    (when callback (check-type callback function))
    (when error-callback (check-type error-callback function))
    (check-event-loop-open loop)
    (unless executor
      (%unsupported backend 'submit loop))
    (check-type executor function)
    (flet ((hop-back (function value)
             (handler-case (wake-call backend loop (lambda () (funcall function value)))
               (event-loop-error (e)
                 (unless (event-loop-closed-p loop) (error e))))))
      (%hop-off backend loop executor
                (lambda ()
                  (handler-case
                      (let ((value (funcall thunk)))
                        (when callback (hop-back callback value)))
                    (error (e)
                      (cond ((event-loop-closed-p loop))
                            (error-callback (hop-back error-callback e))
                            (t (warn "event-protocol submit: unhandled error: ~A" e))))))))
    (values)))

(defmethod make-event-loop :around ((backend event-backend) &key)
  (let ((loop (call-next-method)))
    (check-type loop event-loop)
    loop))
