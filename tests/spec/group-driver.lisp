(in-package #:event-protocol/spec/tests)

;;; Replays TASK-GROUP-SPEC traces on the real TASK-GROUP, through its public
;;; interface only.

;;; A backend whose loop is a list: NEXT-TICK runs the oldest live function.

(defclass tick-backend (event-backend) ())

(defclass tick-loop (event-loop)
  ((queue :initform '() :accessor tick-queue :documentation "(handle . function), oldest first.")))

(defmethod make-event-loop ((backend tick-backend) &key)
  (make-instance 'tick-loop :backend backend))

(defmethod defer ((backend tick-backend) (loop tick-loop) function &key)
  (let ((handle (make-instance 'event-handle :loop loop)))
    (setf (tick-queue loop) (append (tick-queue loop) (list (cons handle function))))
    handle))

(defun live-ticks (loop)
  (remove-if #'event-handle-canceled-p (tick-queue loop) :key #'car))

(defun run-tick (loop)
  (let ((ticks (live-ticks loop)))
    (setf (tick-queue loop) (rest ticks))
    (funcall (cdr (first ticks)))))

;;; The system under test

(define-condition child-failure (error) ())
(define-condition body-failure (error) ())
(define-condition group-canceled (event-canceled) ())

(defstruct kid promise startedp resolve reject)

(defstruct sut
  loop group
  (token (make-cancel-token))           ; the group's parent
  (cancel-reason (make-condition 'group-canceled))
  (kids (make-array 0 :adjustable t :fill-pointer t))
  ;; TASK-GROUP runs its body to the end in one call. Until the trace ends the
  ;; body, each step replays the body so far on a fresh group and looks at it
  ;; from inside.
  (script '())                          ; newest first
  (body-running t)
  (settled nil)                         ; (state result) of the group's promise
  (observed nil))

(defclass group-driver (mbt:mbt-driver) ())

(defun sut-kid (sut i) (aref (sut-kids sut) (1- i)))

(defun spawn-kid (sut)
  (let ((kid (make-kid)))
    (setf (kid-promise kid)
          (spawn-task (sut-group sut)
                      (lambda (token)
                        (declare (ignore token))
                        (setf (kid-startedp kid) t)
                        (multiple-value-bind (promise resolve reject) (make-promise)
                          (setf (kid-resolve kid) resolve
                                (kid-reject kid) reject)
                          promise))))
    (vector-push-extend kid (sut-kids sut))))

(defun perform (sut action i)
  (cond ((string= action "spawn") (spawn-kid sut))
        ((string= action "cancelChild") (cancel-promise (kid-promise (sut-kid sut i))))
        ((string= action "cancelGroup") (request-cancel (sut-token sut) (sut-cancel-reason sut)))
        ((string= action "settleChild") (funcall (kid-resolve (sut-kid sut i)) i))
        ((string= action "failChild")
         (funcall (kid-reject (sut-kid sut i)) (make-condition 'child-failure)))
        ((string= action "nextTick") (run-tick (sut-loop sut)))
        (t (error 'spec:spec-error :message (format nil "unmapped action ~a" action)))))

(defun kid-state (kid)
  (let ((promise (kid-promise kid)) (condition nil))
    (ecase (promise-state promise)
      (:pending (if (kid-startedp kid) :started :queued))
      (:resolved :settled)
      (:rejected
       (on-settled promise (lambda (state result) (declare (ignore state)) (setf condition result)))
       (etypecase condition
         (child-failure :failed)
         (event-canceled :canceled))))))

(defun group-outcome (sut)
  "The model's outcome, or a list saying what is wrong with the group's result."
  (destructuring-bind (&optional state result) (sut-settled sut)
    (let ((states (map 'list #'kid-state (sut-kids sut))))
      (cond ((null state) :undecided)
            ((eq state :resolved)
             (let ((values (loop for s in states for i from 1 collect (and (eq s :settled) i))))
               (if (equal values (first result)) :resolved (list :values result :expected values))))
            ((typep result 'task-group-error)
             (let ((child-failures (count-if (lambda (c) (typep c 'child-failure))
                                             (task-group-errors result))))
               (if (= child-failures (count :failed states))
                   :rejected-errors
                   (list :failures child-failures :expected (count :failed states)))))
            ((eq result (sut-cancel-reason sut)) :rejected-reason)
            (t (list :reason result))))))

(defun group-state (sut)
  "The group's state; outside :RUNNING it must refuse a new child."
  (let ((state (task-group-state (sut-group sut))))
    (if (or (eq state :running)
            (handler-case (progn (spawn-task (sut-group sut) (constantly nil)) nil)
              (task-group-closed () t)))
        state
        (list :spawned-while state))))

(defun observe (sut)
  `(("group" . ,(group-state sut))
    ("body" . ,(sut-body-running sut))
    ("children" . ,(apply #'spec:make-map
                          (loop for kid across (sut-kids sut)
                                for i from 1 collect (cons i (kid-state kid)))))
    ("queue" . ,(length (live-ticks (sut-loop sut))))
    ("outcome" . ,(group-outcome sut))))

(defun run-body (script end)
  "A SUT whose body did SCRIPT. END: :LOOK observes it from inside the body,
:RETURN and :FAIL end the body and observe the group after it."
  (let* ((backend (make-instance 'tick-backend))
         (sut (make-sut :loop (make-event-loop backend) :script script))
         (promise (task-group (lambda (group)
                                (setf (sut-group sut) group)
                                (loop for (action i) in (reverse script)
                                      do (perform sut action i))
                                (ecase end
                                  (:look (setf (sut-observed sut) (observe sut)))
                                  (:return (setf (sut-body-running sut) nil))
                                  (:fail (setf (sut-body-running sut) nil)
                                   (error 'body-failure))))
                              :token (sut-token sut) :backend backend :loop (sut-loop sut))))
    (on-settled promise (lambda (state result) (setf (sut-settled sut) (list state result))))
    (unless (eq end :look) (setf (sut-observed sut) (observe sut)))
    sut))

(defmethod mbt:mbt-init ((driver group-driver) state)
  (declare (ignore state))
  ;; A cell: a step inside the body replaces the SUT.
  (list (run-body '() :look)))

(defmethod mbt:mbt-apply ((driver group-driver) cell action picks state)
  (declare (ignore state))
  (let ((sut (first cell)) (i (cdr (assoc :i picks))))
    (cond ((string= action "endBody") (setf (first cell) (run-body (sut-script sut) :return)))
          ((string= action "failBody") (setf (first cell) (run-body (sut-script sut) :fail)))
          ((sut-body-running sut)
           (setf (first cell) (run-body (cons (list action i) (sut-script sut)) :look)))
          (t (perform sut action i)
             (setf (sut-observed sut) (observe sut))))))

(defmethod mbt:mbt-observe ((driver group-driver) cell)
  (sut-observed (first cell)))

(defmethod mbt:mbt-compare ((driver group-driver) variable expected actual)
  (if (equal variable "queue")
      (= (spec:seq-length expected) actual)
      (call-next-method)))
