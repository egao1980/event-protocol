(in-package #:event-protocol/promises)

;;; Thin Blackbird wrappers over callback + cancel. Protocol core stays
;;; callback-only; this secondary system is the App DX layer.

(defclass event-promise (blackbird:promise)
  ((cancel-entry :initform nil :accessor %cancel-entry
                 :documentation "While pending: (backend . event-handle) to
cancel, or a function of the cancel reason (a task-group child)."))
  (:documentation "Promise from DEFER-PROMISE / SLEEP-PROMISE. It carries its
own event-handle for CANCEL-PROMISE: no shared table, so loops on many
threads use promises at once (#34)."))

(defun %remember-handle (promise backend handle)
  (when handle
    (setf (%cancel-entry promise) (cons backend handle)))
  promise)

(defun %forget-handle (promise)
  "Take PROMISE's (backend . handle) entry, or NIL."
  (when (typep promise 'event-promise)
    (shiftf (%cancel-entry promise) nil)))

(defun %event-promise (start)
  "An EVENT-PROMISE settled by START, called with (resolve reject) like
   BLACKBIRD:WITH-PROMISE: an error START signals rejects the promise."
  (let* ((promise (make-instance 'event-promise))
         (resolve (lambda (&rest vs) (apply #'blackbird-base:finish promise vs)))
         (reject (lambda (c) (blackbird:signal-error promise c))))
    (if blackbird:*debug-on-error*
        (funcall start resolve reject)
        (handler-case (funcall start resolve reject)
          (error (e) (funcall reject e))))
    promise))

(defun %require-backend (backend)
  (or backend
      (error 'event-error :message "*event-backend* is not bound")))

(defun %event-context ()
  (let ((eb *event-backend*)
        (el *event-loop*))
    (unless (and eb el)
      (error 'event-error
             :backend eb :loop el
             :message "bind *event-backend* and *event-loop*"))
    (values eb el)))

(define-condition await-timeout (event-error)
  ((seconds :initarg :seconds :reader await-timeout-seconds :initform nil))
  (:documentation "AWAIT / RUN-PROMISE gave up after :TIMEOUT seconds. The
promise itself is left as it is (cancel it with CANCEL-PROMISE)."))

(defun %starter (promise)
  "(lambda (resolve reject)) that settles with PROMISE: a Blackbird promise,
   or already such a starter function."
  (etypecase promise
    (function promise)
    (blackbird:promise
     (lambda (resolve reject)
       (blackbird:attach-errback promise (lambda (c) (funcall reject c)))
       (blackbird:attach promise (lambda (&rest values) (apply resolve values)))))))

(defun %implicit-backend ()
  (or *event-backend*
      (let ((maker *default-event-backend-maker*))
        (when maker (funcall maker)))))

(defun %call-with-fresh-loop (backend thunk)
  (%require-backend backend)
  (let ((loop (make-event-loop backend)))
    (unwind-protect
         (with-event-backend (backend)
           (with-event-loop-var (loop)
             (funcall thunk)))
      (close-event-loop backend loop))))

(defun %await-bound (promise timeout token)
  (multiple-value-bind (eb el) (%event-context)
    (let ((values nil)
          (err nil)
          (done nil)
          (running nil)
          (timer nil)
          (registration nil))
      (labels ((release ()
                 (let ((h (shiftf timer nil)))
                   (when h
                     (ignore-errors (cancel eb h))))
                 (let ((r (shiftf registration nil)))
                   (when r
                     (remove-on-cancel token r))))
               (settle ()
                 (setf done t)
                 (release)
                 ;; Not running yet: a STOP now would end the loop's next RUN.
                 (when running
                   (stop eb el))))
        (unwind-protect
             (progn
               (funcall (%starter promise)
                        (lambda (&rest vs)
                          (unless done
                            (setf values vs)
                            (settle)))
                        (lambda (c)
                          (unless done
                            (setf err c)
                            (settle))))
               (when (and token (not done))
                 (setf registration
                       (on-cancel token (lambda (reason)
                                          (unless done
                                            (setf err reason)
                                            (settle))))))
               (when (and timeout (not done))
                 (setf timer
                       (sleep* eb el timeout
                               :callback (lambda ()
                                           (unless done
                                             (setf timer nil
                                                   err (make-condition
                                                        'await-timeout
                                                        :seconds timeout
                                                        :backend eb :loop el
                                                        :message (format nil "await timed out after ~A s" timeout)))
                                             (settle))))))
               (unless done
                 (setf running t)
                 (run eb el :stop-when-idle nil)))
          (setf running nil)
          (release))
        (when err (error err))
        (values-list values)))))

(defun await (promise &key timeout token)
  "Drive *EVENT-LOOP* until PROMISE settles and return its values or signal
   its rejection. Without a bound loop, open a temporary one on *EVENT-BACKEND*
   or the registered default backend and close it on every exit.

   PROMISE is a Blackbird promise, or a starter (lambda (resolve reject) ...)
   that FUNCALLs one of them. The loop runs with :STOP-WHEN-IDLE NIL and is
   stopped as soon as PROMISE settles, so work still pending on the loop
   (idle pooled connections, timers) does not hold AWAIT. A promise that is
   already settled returns without running the loop.
   TIMEOUT (seconds) signals AWAIT-TIMEOUT when PROMISE has not settled by then.
   TOKEN (a CANCEL-TOKEN) signals its reason once it is canceled; PROMISE is
   left as it is (pass the token to the work too).
   On any exit, a non-local one included, the TIMEOUT timer is canceled and
   the registration on TOKEN is removed.
   Call it from outside the loop, not from one of its callbacks."
  (check-type promise (or function blackbird:promise))
  (flet ((drive () (%await-bound promise timeout token)))
    (if *event-loop*
        (drive)
        (%call-with-fresh-loop (%implicit-backend) #'drive))))

(defun gather (&rest promises)
  "Promise of the values of PROMISES, in argument order (asyncio.gather).
   It rejects with the first rejection; the other promises keep running. A
   non-promise argument stands for its own value. (await (gather a b c))."
  (blackbird:all promises))

(defun run-promise (thunk &key (backend nil backend-p) timeout)
  "Call THUNK with a fresh loop and close it on every exit.
   BACKEND defaults to *EVENT-BACKEND* or the registered default backend.
   Bind *EVENT-BACKEND* and *EVENT-LOOP* around THUNK. If it returns a
   promise, AWAIT it with TIMEOUT. Otherwise return all values as they are."
  (check-type thunk function)
  (%call-with-fresh-loop
   (if backend-p backend (%implicit-backend))
   (lambda ()
     (let ((result (multiple-value-list (funcall thunk))))
       (if (typep (first result) 'blackbird:promise)
           (await (first result) :timeout timeout)
           (values-list result))))))

(defun link-cancel-token (promise token)
  "Cancel PROMISE (CANCEL-PROMISE, with the token's reason) when TOKEN is
   canceled; the link goes away once PROMISE settles. TOKEN NIL does
   nothing. Returns PROMISE."
  (check-type promise blackbird:promise)
  (when token
    (check-type token cancel-token)
    (let ((registration (on-cancel token (lambda (reason)
                                           (cancel-promise promise reason)))))
      (when registration
        (flet ((unlink (&rest ignore)
                 (declare (ignore ignore))
                 (remove-on-cancel token registration)))
          (blackbird:attach-errback promise #'unlink)
          (blackbird:attach promise #'unlink)))))
  promise)

(defun defer-promise (loop fn &key (backend *event-backend*) token)
  "DEFER FN; resolve its value, reject on error. Stores the handle for cancel.
   TOKEN (a CANCEL-TOKEN) cancels it."
  (check-type fn function)
  (let ((backend (%require-backend backend))
        promise
        handle)
    (setf promise
          (%event-promise
           (lambda (resolve reject)
             (setf handle
                   (defer backend loop
                          (lambda ()
                            (%forget-handle promise)
                            (handler-case
                                (apply resolve (multiple-value-list (funcall fn)))
                              (error (e) (funcall reject e)))))))))
    (%remember-handle promise backend handle)
    (link-cancel-token promise token)))

(defun sleep-promise (loop seconds &key (backend *event-backend*) token)
  "SLEEP* as a Blackbird promise. Stores the handle for cancel.
   TOKEN (a CANCEL-TOKEN) cancels it."
  (let ((backend (%require-backend backend))
        promise
        handle)
    (setf promise
          (%event-promise
           (lambda (resolve reject)
             (declare (ignore reject))
             (setf handle
                   (sleep* backend loop seconds
                           :callback (lambda ()
                                       (%forget-handle promise)
                                       (funcall resolve)))))))
    (%remember-handle promise backend handle)
    (link-cancel-token promise token)))

(defun submit-promise (loop thunk &key (backend *event-backend*) executor token)
  "SUBMIT THUNK; resolve the value, reject on error.
   :EXECUTOR is the hop-off runner (function of one thunk), same as SUBMIT.
   TOKEN (a CANCEL-TOKEN) rejects the promise; THUNK itself runs on."
  (check-type thunk function)
  (let ((backend (%require-backend backend)))
    (link-cancel-token
     (blackbird:with-promise (resolve reject)
       (submit backend loop thunk
               :callback (lambda (value) (resolve value))
               :error-callback (lambda (e) (reject e))
               :executor executor))
     token)))

;;; Promises settled from any thread (MAKE-PROMISE). State lives under the
;;; promise's own lock; Blackbird delivery hops to LOOP when there is one.

(defclass shared-promise (event-promise)
  ((lock :initform (stack-concurrency:make-lock :name "event-promise") :reader %lock)
   (cv :initform (stack-concurrency:make-condition-variable :name "event-promise") :reader %cv)
   (state :initform :pending :accessor %state
          :documentation ":PENDING, :RESOLVED or :REJECTED. Under LOCK.")
   (result :initform nil :accessor %result
           :documentation "Values list once resolved, the condition once rejected.")
   (backend :initarg :backend :initform nil :reader %backend)
   (loop :initarg :loop :initform nil :reader %loop
         :documentation "Loop that runs Blackbird callbacks, or NIL (settling thread).")
   (on-cancel :initarg :on-cancel :initform nil :accessor %on-cancel
              :documentation "Function of the reason, taken once by CANCEL-PROMISE.")
   (observers :initform '() :accessor %observers
              :documentation "ON-SETTLED functions, newest first. Under LOCK."))
  (:documentation "Promise from MAKE-PROMISE: settled once, from any thread.
WAIT-PROMISE blocks on its lock and condition variable."))

(defun %deliver (promise state result)
  (if (eq state :resolved)
      (apply #'blackbird-base:finish promise result)
      (blackbird:signal-error promise result)))

(defun %notify-observer (function state result)
  "Call an ON-SETTLED FUNCTION; an error it signals is warned and dropped."
  (handler-case (funcall function state result)
    (error (e)
      (warn "on-settled callback failed: ~A" e))))

(defun %settle (promise state result)
  "Flip PROMISE to STATE once, wake its waiters, then deliver to Blackbird
   (on its loop, or here). Returns T and the ON-CANCEL function it took when
   this call won; NIL when PROMISE was already settled. ON-SETTLED
   observers run here, before delivery."
  (let ((won nil)
        (on-cancel nil)
        (observers '()))
    (stack-concurrency:with-lock ((%lock promise))
      (when (eq (%state promise) :pending)
        (setf won t
              (%state promise) state
              (%result promise) result
              on-cancel (shiftf (%on-cancel promise) nil)
              observers (shiftf (%observers promise) '()))
        (stack-concurrency:condition-broadcast (%cv promise))))
    (when won
      (dolist (function (reverse observers))
        (%notify-observer function state result))
      (let ((loop (%loop promise)))
        (if loop
            (wake-call (%backend promise) loop
                       (lambda () (%deliver promise state result)))
            (%deliver promise state result))))
    (values won on-cancel)))

(defun make-promise (&key loop (backend *event-backend*) on-cancel token)
  "A promise that outside code settles: (values promise resolve reject).

   RESOLVE (&rest values) and REJECT (condition) are safe from any thread;
   the first call wins and returns T, later calls return NIL. Values are
   plain values, not promises. WAIT-PROMISE waiters wake at once.
   LOOP: attached Blackbird callbacks run on LOOP (WAKE-CALL on BACKEND).
   No LOOP: they run on the settling thread, so attach before handing out
   RESOLVE / REJECT, or settle on the thread that attaches.
   ON-CANCEL: function of the reason; CANCEL-PROMISE calls it once while
   the promise is pending (after rejecting it).
   TOKEN (a CANCEL-TOKEN) cancels it, as LINK-CANCEL-TOKEN. Tokens are
   loop-confined: with TOKEN, give LOOP when settling from another thread."
  (when on-cancel (check-type on-cancel function))
  (when loop (setf backend (%require-backend backend)))
  (let* ((promise (make-instance 'shared-promise
                                 :loop loop :backend backend :on-cancel on-cancel))
         (resolve (lambda (&rest values)
                    (when (typep (first values) 'blackbird:promise)
                      (error 'event-error :backend backend :loop loop
                                          :message "make-promise: resolve takes values, not a promise"))
                    (values (%settle promise :resolved values))))
         (reject (lambda (condition)
                   (check-type condition condition)
                   (values (%settle promise :rejected condition)))))
    (link-cancel-token promise token)
    (values promise resolve reject)))

(defun %wait-settled (promise timeout)
  "Block until PROMISE (a SHARED-PROMISE) settles or TIMEOUT seconds pass.
   Returns its state (:PENDING on timeout) and result."
  (let ((deadline (and timeout
                       (+ (get-internal-real-time)
                          (round (* timeout internal-time-units-per-second)))))
        (lock (%lock promise))
        (cv (%cv promise)))
    (stack-concurrency:with-lock (lock)
      (loop while (eq (%state promise) :pending)
            do (if deadline
                   (let ((left (- deadline (get-internal-real-time))))
                     (if (plusp left)
                         (stack-concurrency:condition-wait cv lock
                                                           :timeout (float (/ left internal-time-units-per-second) 1d0))
                         (return)))
                   (stack-concurrency:condition-wait cv lock)))
      (values (%state promise) (%result promise)))))

(defun %shared-twin (promise loop backend)
  "A SHARED-PROMISE settled with PROMISE (a Blackbird promise or a starter).
   It attaches through WAKE-CALL on LOOP when given, else here."
  (multiple-value-bind (twin resolve reject) (make-promise)
    (let ((start (lambda ()
                   (if blackbird:*debug-on-error*
                       (funcall (%starter promise) resolve reject)
                       (handler-case (funcall (%starter promise) resolve reject)
                         (error (e) (funcall reject e)))))))
      (if loop
          (wake-call (%require-backend backend) loop start)
          (funcall start)))
    twin))

(defun wait-promise (promise &key timeout loop (backend *event-backend*))
  "Block the calling thread until PROMISE settles; return its value(s), or
   re-signal the condition it was rejected with. Drives no loop.

   A MAKE-PROMISE promise is waited on directly (lock + condition variable).
   Any other Blackbird promise (or a (lambda (resolve reject)) starter) is
   attached through WAKE-CALL on LOOP (BACKEND) when LOOP is given, else on
   this thread, which is safe only when nothing settles it concurrently.
   TIMEOUT (seconds) signals AWAIT-TIMEOUT; PROMISE is left as it is."
  (check-type promise (or function blackbird:promise))
  (when timeout (check-type timeout (real 0)))
  (let ((target (if (typep promise 'shared-promise)
                    promise
                    (%shared-twin promise loop backend))))
    (multiple-value-bind (state result) (%wait-settled target timeout)
      (ecase state
        (:resolved (values-list result))
        (:rejected (error result))
        (:pending (error 'await-timeout
                         :seconds timeout :backend backend :loop loop
                         :message (format nil "wait-promise timed out after ~A s" timeout)))))))

(defun promise-state (promise)
  "PROMISE's state: :PENDING, :RESOLVED or :REJECTED. A MAKE-PROMISE promise
   reports its own state at once, before delivery to its loop. For any other
   Blackbird promise not yet resolved, each call attaches one errback that does
   nothing (Blackbird exports no rejected-p; an errback runs at once on a
   rejected promise)."
  (check-type promise blackbird:promise)
  (let ((p (blackbird-base:lookup-forwarded-promise promise)))
    (cond ((typep p 'shared-promise)
           (stack-concurrency:with-lock ((%lock p)) (%state p)))
          ((blackbird:promise-finished-p p) :resolved)
          (t
           (let ((rejected nil))
             (blackbird:attach-errback p (lambda (c)
                                           (declare (ignore c))
                                           (setf rejected t)
                                           nil))
             (if rejected :rejected :pending))))))

(defun cancel-promise (promise &optional reason)
  "Cancel the stored event-handle if still pending; reject with REASON (a
   condition, default an EVENT-CANCELED) if still outstanding. A MAKE-PROMISE
   promise settles through its lock (waiters wake), then its ON-CANCEL runs."
  (check-type promise blackbird:promise)
  (let ((reason (or reason (make-condition 'event-canceled :message "promise canceled")))
        (entry (%forget-handle promise)))
    (typecase entry
      (function (funcall entry reason))
      (cons
       (let ((backend (car entry))
             (handle (cdr entry)))
         (when (and backend handle
                    (not (event-handle-canceled-p handle)))
           (cancel backend handle)))))
    ;; A promise that took another promise's result forwards to it.
    (let ((target (blackbird-base:lookup-forwarded-promise promise)))
      (if (typep target 'shared-promise)
          (multiple-value-bind (won on-cancel) (%settle target :rejected reason)
            (when (and won on-cancel)
              (funcall on-cancel reason)))
          (unless (blackbird:promise-finished-p target)
            (blackbird:signal-error target reason)))))
  promise)

(defun on-settled (promise function &key loop (backend *event-backend*))
  "Call FUNCTION with (state result) once PROMISE settles, without blocking:
   STATE :RESOLVED with RESULT the list of values, or :REJECTED with RESULT
   the condition. Returns PROMISE.

   A MAKE-PROMISE promise: safe from any thread. FUNCTION runs on the
   settling thread (before Blackbird delivery), or here at once when PROMISE
   is settled already. Any other Blackbird promise (or a (lambda (resolve
   reject)) starter) is attached through WAKE-CALL on LOOP (BACKEND) when
   LOOP is given, else on this thread, as WAIT-PROMISE does. An error
   FUNCTION signals is warned and dropped."
  (check-type promise (or function blackbird:promise))
  (check-type function function)
  (let ((target (if (typep promise 'blackbird:promise)
                    (blackbird-base:lookup-forwarded-promise promise)
                    promise)))
    (if (typep target 'shared-promise)
        (multiple-value-bind (state result)
            (stack-concurrency:with-lock ((%lock target))
              (if (eq (%state target) :pending)
                  (progn (push function (%observers target))
                    (values :pending nil))
                  (values (%state target) (%result target))))
          (unless (eq state :pending)
            (%notify-observer function state result)))
        (on-settled (%shared-twin promise loop backend) function)))
  promise)
