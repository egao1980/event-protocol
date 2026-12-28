(in-package #:event-protocol)

;;; What every backend's loop does alike: who may close and stop it, its wake
;;; queue and the conditions of its callbacks (#61). A backend writes RUN inside
;;; WITH-EVENT-LOOP-RUN, calls user code with CALL-EVENT-CALLBACK and gives the
;;; four hooks; CLOSE-EVENT-LOOP, STOP, WAKE and WAKE-CALL then work as documented.

(defgeneric signal-event-loop (backend loop)
  (:documentation "Backend hook: make the native loop of LOOP call RUN-WAKE-CALLS
soon. Any thread. LOOP's state lock is held and its native handles are alive.")
  (:method ((backend event-backend) loop)
    (%unsupported backend 'wake loop)))

(defgeneric break-event-loop (backend loop)
  (:documentation "Backend hook: the native loop of LOOP returns after the current
callback. Called on LOOP's thread, inside RUN.")
  (:method ((backend event-backend) loop)
    (%unsupported backend 'stop loop)))

(defgeneric cancel-event-handles (backend loop)
  (:documentation "Backend hook: cancel all that is scheduled on LOOP and stop its
submit pool without waiting for it. On LOOP's thread, or after its last RUN. May be
called again.")
  (:method ((backend event-backend) loop)
    (declare (ignore loop))
    nil))

(defgeneric release-event-loop (backend loop)
  (:documentation "Backend hook: free LOOP's native resources. Called once, after
CANCEL-EVENT-HANDLES, when no RUN is left and no thread can wake LOOP.")
  (:method ((backend event-backend) loop)
    (declare (ignore loop))
    nil))

(defun event-loop-thread-p (loop)
  "True on the thread that is in RUN of LOOP. *EVENT-LOOP* does not tell: any
thread can bind it."
  (eq (%runner loop) (stack-concurrency:current-thread)))

(defmacro with-open-event-loop ((loop) &body body)
  "Run BODY while no other thread can close LOOP; EVENT-LOOP-ERROR when it is
closed. BODY is short: it holds LOOP's state lock, so it must not call WAKE,
WAKE-CALL, STOP or CLOSE-EVENT-LOOP."
  (let ((open (gensym "LOOP")))
    `(let ((,open ,loop))
       (stack-concurrency:with-lock ((%state-lock ,open))
         (check-event-loop-open ,open)
         ,@body))))

;;; Wake queue

(defmethod wake ((backend event-backend) (loop event-loop))
  (with-open-event-loop (loop)
    (signal-event-loop backend loop))
  loop)

(defmethod wake-call ((backend event-backend) (loop event-loop) function)
  ;; An awake loop can run FUNCTION before the signal; its close waits for the lock.
  (with-open-event-loop (loop)
    (stack-atomic:atomic-push function (%wake-queue loop))
    (signal-event-loop backend loop))
  loop)

(defun event-loop-work-pending-p (loop)
  "True while a SUBMIT task of LOOP is not finished or a WAKE-CALL function is
queued. In this order: a task queues its callback, then stops counting."
  (or (submitted-work-p loop)
      (not (null (stack-atomic:atomic-reference-value (%wake-queue loop))))))

(defun call-event-callback (loop kind function &rest arguments)
  "Call FUNCTION from the native loop of LOOP. No condition unwinds through it: an
ERROR is a warning that names KIND; any other SERIOUS-CONDITION breaks the loop, and
WITH-EVENT-LOOP-RUN signals it."
  (handler-case
      (handler-case (apply function arguments)
        (error (e) (warn "~A callback error: ~A" kind e)))
    (serious-condition (c)
      (unless (%escaped loop)
        (setf (%escaped loop) c))
      (break-event-loop (event-loop-backend loop) loop))))

(defun run-wake-calls (loop)
  "Call the functions WAKE-CALL has queued on LOOP, oldest first, until one closes it."
  (loop for function in (nreverse (stack-atomic:atomic-pop-all (%wake-queue loop)))
        until (event-loop-closed-p loop)
        do (call-event-callback loop "wake" function))
  ;; Another thread closed LOOP and signalled it.
  (when (event-loop-closed-p loop)
    (%end-run (event-loop-backend loop) loop)))

;;; RUN, STOP and CLOSE-EVENT-LOOP

(defun %end-run (backend loop)
  "On the thread of LOOP, which is closing: nothing more runs, and RUN returns."
  (cancel-event-handles backend loop)
  (break-event-loop backend loop))

(defun %release (backend loop)
  "LOOP is closing and has no runner, so one thread gets here."
  (unwind-protect
       (progn (cancel-event-handles backend loop)
              (release-event-loop backend loop))
    (stack-concurrency:with-lock ((%state-lock loop))
      (setf (%state loop) :closed)
      (stack-concurrency:condition-broadcast (%closed-cv loop)))))

(defun %enter-run (loop)
  "Make this thread the runner of LOOP. Returns the runner before: this thread when
RUN is called in a callback of LOOP, else NIL."
  (with-open-event-loop (loop)
    (unless (or (null (%runner loop)) (event-loop-thread-p loop))
      (error 'event-loop-error :loop loop :message "event loop is in RUN on another thread"))
    (shiftf (%runner loop) (stack-concurrency:current-thread))))

(defun %leave-run (backend loop outer)
  (when (stack-concurrency:with-lock ((%state-lock loop))
          (setf (%runner loop) outer)
          (event-loop-closed-p loop))
    (if outer
        (break-event-loop backend loop)
        (%release backend loop))))

(defun %call-in-run (backend loop function)
  (let ((outer (%enter-run loop)))
    (unwind-protect (with-event-loop-var (loop) (funcall function))
      (%leave-run backend loop outer))
    (let ((escaped (shiftf (%escaped loop) nil)))
      (when escaped (error escaped)))
    loop))

(defmacro with-event-loop-run ((backend loop) &body body)
  "The body of a backend's RUN: BODY drives the native loop of LOOP and undoes what
it set up. Binds *EVENT-LOOP*, refuses a closed LOOP and a second thread, releases
LOOP when it was closed meanwhile, then signals what a callback left
(CALL-EVENT-CALLBACK). Returns LOOP."
  `(%call-in-run ,backend ,loop (lambda () ,@body)))

(defmethod stop ((backend event-backend) (loop event-loop))
  (if (event-loop-thread-p loop)
      (break-event-loop backend loop)
      ;; Waits in the wake queue while LOOP is not running.
      (wake-call backend loop (lambda () (break-event-loop backend loop))))
  loop)

(defun %start-close (backend loop)
  "Mark LOOP closing. Returns what the calling thread has to do."
  (stack-concurrency:with-lock ((%state-lock loop))
    (let ((first (eq :open (%state loop))))
      (when first
        (setf (%state loop) :closing))
      (cond ((eq :closed (%state loop)) :nothing)
            ((event-loop-thread-p loop) :end-run)
            ((and first (null (%runner loop))) :release)
            (t (when first
                 (signal-event-loop backend loop))
               :wait)))))

(defun %wait-closed (loop)
  (stack-concurrency:with-lock ((%state-lock loop))
    (loop until (eq :closed (%state loop))
          do (stack-concurrency:condition-wait (%closed-cv loop) (%state-lock loop)))))

(defmethod close-event-loop ((backend event-backend) (loop event-loop))
  (ecase (%start-close backend loop)
    (:nothing)
    (:end-run (%end-run backend loop))
    (:release (%release backend loop))
    (:wait (%wait-closed loop)))
  loop)
