(in-package #:event-protocol/conformance)

;;; Cancel tokens and task groups (#32) on a real backend.
;;; Each TG-* scenario twins the one of the same name in
;;; gold/gen_task_group_gold.py (asyncio.TaskGroup) and checks the gold file.

(defparameter *task-group-gold*
  (with-open-file (in (asdf:system-relative-pathname
                       "event-protocol/conformance"
                       "tests/conformance/gold/task-group-gold.sexp"))
    (with-standard-io-syntax
      (let ((*read-eval* nil)
            (*package* (find-package '#:event-protocol/conformance)))
        (read in)))))

(defun tg-gold (scenario)
  (let ((entry (assoc scenario *task-group-gold*)))
    (assert entry () "no gold scenario ~S" scenario)
    (cdr entry)))

(defparameter +long+ 1.0)
(defparameter +short+ 0.01)

(define-condition tg-boom (error)
  ((text :initarg :text :reader tg-boom-text))
  (:report (lambda (c s) (format s "~A" (tg-boom-text c)))))

(defstruct tg-log (completed '()) (canceled '()))

(defun tg-track (log name promise)
  "PROMISE, noting NAME as completed or canceled in LOG (gold `track`)."
  (blackbird:catcher
   (blackbird:attach promise (lambda (&rest vs)
                               (push name (tg-log-completed log))
                               (values-list vs)))
   (event-canceled (e)
                   (push name (tg-log-canceled log))
                   (error e))
   ;; CATCHER resolves an error no clause matches to NIL: pass it on.
   (error (e) (error e))))

(defun tg-sleep-then (token seconds value)
  (blackbird:attach (sleep-promise *event-loop* seconds :token token)
                    (lambda () value)))

(defun tg-sleep-then-fail (token seconds text)
  (blackbird:attach (sleep-promise *event-loop* seconds :token token)
                    (lambda () (error 'tg-boom :text text))))

(defun tg-child (log name maker &rest args)
  "Spawnable child: (track LOG NAME (MAKER token . ARGS))."
  (lambda (token) (tg-track log name (apply maker token args))))

(defun tg-errors (condition)
  (mapcar (lambda (e)
            (if (typep e 'task-group-error)
                (cons :group (tg-errors e))
                (tg-boom-text e)))
          (task-group-errors condition)))

(defun tg-outcome (log thunk)
  "Run THUNK (a WITH-TASK-GROUP); the scenario plist, as the gold has it."
  (let ((outcome :ok) (results nil) (errors '()))
    (handler-case (setf results (funcall thunk))
      (task-group-error (e) (setf outcome :group-error errors (tg-errors e)))
      (event-timeout () (setf outcome :timeout))
      (event-canceled () (setf outcome :canceled)))
    (list :outcome outcome :results results :errors errors
          :completed (sort (copy-list (tg-log-completed log)) #'string<)
          :canceled (sort (copy-list (tg-log-canceled log)) #'string<))))

(defmacro with-tg-loop ((backend loop) &body body)
  `(with-fixtures ((,backend test-backend) (,loop test-loop))
     (declare (ignorable ,backend))
     (with-event-backend (,backend)
       (with-event-loop-var (,loop)
         ,@body))))

(defun tg-check (scenario actual)
  (let ((gold (tg-gold scenario)))
    (loop for (key value) on gold by #'cddr
          do (ok (equal value (getf actual key))
                 (format nil "~(~A~) ~S: gold ~S, got ~S"
                         scenario key value (getf actual key))))))

(deftest tg-all-ok
  (let ((log (make-tg-log)))
    (with-tg-loop (backend loop)
      (tg-check :all-ok
                (tg-outcome log (lambda ()
                                  (with-task-group (g)
                                    (spawn-task g (tg-child log "a" #'tg-sleep-then +short+ 1))
                                    (spawn-task g (tg-child log "b" #'tg-sleep-then (* 2 +short+) 2))
                                    (spawn-task g (tg-child log "c" #'tg-sleep-then 0 3)))))))))

(deftest tg-one-fails
  (let ((log (make-tg-log)))
    (with-tg-loop (backend loop)
      (tg-check :one-fails
                (tg-outcome log (lambda ()
                                  (with-task-group (g)
                                    (spawn-task g (tg-child log "a" #'tg-sleep-then-fail +short+ "boom-a"))
                                    (spawn-task g (tg-child log "b" #'tg-sleep-then +long+ 2))
                                    (spawn-task g (tg-child log "c" #'tg-sleep-then 0 3)))))))))

(deftest tg-two-fail-same-tick
  (let ((log (make-tg-log)))
    (flet ((fail-now (text)
             (lambda (token) (declare (ignore token)) (error 'tg-boom :text text))))
      (with-tg-loop (backend loop)
        (tg-check :two-fail-same-tick
                  (tg-outcome log (lambda ()
                                    (with-task-group (g)
                                      (spawn-task g (fail-now "boom-a"))
                                      (spawn-task g (fail-now "boom-b"))
                                      (spawn-task g (tg-child log "c" #'tg-sleep-then +long+ 3))))))))))

(deftest tg-body-fails
  (let ((log (make-tg-log)))
    (with-tg-loop (backend loop)
      (tg-check :body-fails
                (tg-outcome log (lambda ()
                                  (with-task-group (g)
                                    (spawn-task g (tg-child log "a" #'tg-sleep-then +long+ 1))
                                    (error 'tg-boom :text "boom-body"))))))))

(deftest tg-parent-cancel
  (let ((log (make-tg-log))
        (parent (make-cancel-token)))
    (with-tg-loop (backend loop)
      (sleep* backend loop +short+ :callback (lambda () (request-cancel parent)))
      (tg-check :parent-cancel
                (tg-outcome log (lambda ()
                                  (with-task-group (g :token parent)
                                    (spawn-task g (tg-child log "a" #'tg-sleep-then +long+ 1))
                                    (spawn-task g (tg-child log "b" #'tg-sleep-then +long+ 2)))))))))

(deftest tg-nested
  (let ((log (make-tg-log)))
    (with-tg-loop (backend loop)
      (tg-check :nested
                (tg-outcome log (lambda ()
                                  (with-task-group (g)
                                    (spawn-task g (tg-child log "x" #'tg-sleep-then +long+ 1))
                                    (spawn-task g (lambda (token)
                                                    (task-group
                                                     (lambda (inner)
                                                       (spawn-task inner (tg-child log "y" #'tg-sleep-then-fail +short+ "boom-y"))
                                                       (spawn-task inner (tg-child log "z" #'tg-sleep-then +long+ 2)))
                                                     :token token))))))))))

(deftest tg-timeout
  (let ((log (make-tg-log)))
    (with-tg-loop (backend loop)
      (tg-check :timeout
                (tg-outcome log (lambda ()
                                  (with-task-group (g :timeout (* 10 +short+))
                                    (spawn-task g (tg-child log "a" #'tg-sleep-then +long+ 1))
                                    (spawn-task g (tg-child log "b" #'tg-sleep-then (/ +short+ 2) 2)))))))))

(deftest tg-child-canceled-alone
  (let ((log (make-tg-log)))
    (with-tg-loop (backend loop)
      (tg-check :child-canceled-alone
                (tg-outcome log (lambda ()
                                  (with-task-group (g)
                                    (let ((a (spawn-task g (tg-child log "a" #'tg-sleep-then +long+ 1))))
                                      (spawn-task g (tg-child log "b" #'tg-sleep-then (* 3 +short+) 2))
                                      (sleep* backend loop +short+
                                              :callback (lambda () (cancel-promise a)))))))))))

(deftest tg-spawn-after-done
  (with-tg-loop (backend loop)
    (let (group)
      (with-task-group (g) (setf group g))
      (ok (eq (getf (tg-gold :spawn-after-done) :spawn)
              (handler-case (progn (spawn-task group (lambda (tok) (declare (ignore tok)) 1)) :ok)
                (task-group-closed () :error)))))))

(deftest tg-spawn-while-canceling
  (with-tg-loop (backend loop)
    (let ((seen (list :spawn nil)))
      (handler-case
          (with-task-group (g)
            (spawn-task g (lambda (token) (tg-sleep-then-fail token +short+ "boom-a")))
            (spawn-task g (lambda (token)
                            (on-cancel token
                                       (lambda (reason)
                                         (declare (ignore reason))
                                         (setf (getf seen :spawn)
                                               (handler-case
                                                   (progn (spawn-task g (lambda (tok) (declare (ignore tok)) 1))
                                                          :ok)
                                                 (task-group-closed () :error)))))
                            (sleep-promise *event-loop* +long+ :token token))))
        (task-group-error (e) (setf (getf seen :errors) (tg-errors e))))
      (tg-check :spawn-while-canceling seen))))

;;; Cancel during I/O: a child waits on a pipe that never gets data.

(deftest tg-cancel-during-io
  (if (%skip-unix-pipe)
      (skip "SBCL Unix pipe smoke; other impls use backend-specific channels")
      (multiple-value-bind (read-fd write-fd) (%unix-pipe)
        (unwind-protect
             (with-tg-loop (backend loop)
               (let* ((io-handle nil)
                      (io-ran nil)
                      (started (get-internal-real-time))
                      (err (handler-case
                               (with-task-group (g)
                                 (spawn-task g (lambda (token)
                                                 (blackbird:with-promise (resolve reject)
                                                   (setf io-handle
                                                         (register-io backend loop read-fd :read
                                                                      (lambda (status &optional code)
                                                                        (declare (ignore code))
                                                                        (setf io-ran t)
                                                                        (resolve status))))
                                                   (on-cancel token
                                                              (lambda (reason)
                                                                (cancel backend io-handle)
                                                                (reject reason))))))
                                 (spawn-task g (lambda (token)
                                                 (tg-sleep-then-fail token +short+ "boom"))))
                             (task-group-error (e) e))))
                 (ok (typep err 'task-group-error))
                 (ok (equal '("boom") (tg-errors err)))
                 (ok (event-handle-canceled-p io-handle))
                 (ng io-ran)
                 (ok (< (/ (- (get-internal-real-time) started)
                           internal-time-units-per-second)
                        +long+)
                     "the group did not wait for the pipe")))
          (%close-fd read-fd)
          (%close-fd write-fd)))))

;;; A worker thread blocked in a call registers its own way out (#53): the
;;; loop's cancel runs it on the loop's thread and the worker goes on.

(deftest on-cancel-from-a-worker-thread
  (let* ((token (make-cancel-token))
         (registered (stack-concurrency:make-semaphore :count 0))
         (blocked (stack-concurrency:make-semaphore :count 0))
         (ran-on '())
         (worker (stack-concurrency:make-thread
                  (lambda ()
                    (let ((dropped (on-cancel token (lambda (r)
                                                      (declare (ignore r))
                                                      (push :dropped ran-on)))))
                      (on-cancel token (lambda (r)
                                         (declare (ignore r))
                                         (push (stack-concurrency:current-thread) ran-on)
                                         (stack-concurrency:signal-semaphore blocked)))
                      (remove-on-cancel token dropped)
                      (stack-concurrency:signal-semaphore registered)
                      (and (stack-concurrency:wait-on-semaphore blocked :timeout 10)
                           (handler-case (check-cancel token)
                             (event-canceled () :canceled)))))
                  :name "on-cancel worker")))
    (stack-concurrency:wait-on-semaphore registered :timeout 10)
    (with-fixtures ((backend test-backend) (loop test-loop))
      (defer backend loop (lambda () (request-cancel token)))
      (run backend loop))
    (ok (eq :canceled (stack-concurrency:join-thread worker)))
    (ok (equal (list (stack-concurrency:current-thread)) ran-on)
        "once, on the thread that ran the loop")))

;;; A token canceled from another thread through WAKE-CALL.

#+sbcl
(deftest tg-cancel-from-other-thread
  (let ((parent (make-cancel-token))
        (thread nil))
    (with-tg-loop (backend loop)
      (setf thread
            (stack-concurrency:make-thread
             (lambda ()
               (sleep (* 2 +short+))
               (backend-wake-call backend loop (lambda () (request-cancel parent))))
             :name "tg-cancel"))
      (ok (signals (with-task-group (g :token parent :timeout 5)
                     (spawn-task g (lambda (token) (sleep-promise *event-loop* +long+ :token token))))
                   'event-canceled))
      (ng (typep (cancel-token-reason parent) 'event-timeout)))
    (ok (not (eq :timeout (handler-case (stack-concurrency:join-thread thread :timeout 5) (stack-concurrency:join-timeout () :timeout))))
        "canceling thread joined")))

#-sbcl
(deftest tg-cancel-from-other-thread
  (skip "SBCL threads only"))
