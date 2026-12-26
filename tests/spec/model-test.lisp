(in-package #:event-protocol/spec/tests)

(defun repository-file (name)
  (asdf:system-relative-pathname "event-protocol" name))

(defun trace-files ()
  (uiop:directory-files (repository-file "tests/spec/traces/")))

(defun apply-model (model action &rest args)
  "ACTION is the trace's name. One the model does not allow signals SPEC-ACTION-DISABLED."
  (let ((decl (find action (spec:module-actions (spec:find-spec 'task-group-spec))
                    :key #'spec:decl-name :test #'string=)))
    (apply #'spec:apply-action model (spec:decl-lisp-name decl) args)))

(defun model-trace (steps)
  "The trace of STEPS, each (action [i]), on the model's class."
  (let ((model (make-instance 'task-group-spec :max-children 3)))
    (make-instance
     'itf:itf-trace
     :vars '("group" "body" "children" "queue" "outcome")
     :states (loop for (action i) in (cons '("init") steps)
                   for index from 0
                   do (apply #'apply-model model action (and i (list i)))
                      (spec:check-invariants model)
                   collect (let ((values (make-hash-table :test #'equal)))
                             (loop for (name . value) in (spec:spec-state-alist model)
                                   do (setf (gethash (spec:mangle-name name) values) value))
                             (setf (gethash "actionTaken" values) action
                                   (gethash "nondetPicks" values)
                                   (if i (spec:rec :i (cons :some i)) (spec:rec)))
                             (make-instance 'itf:itf-state :index index :values values))))))

(defun replay (trace)
  (nth-value 1 (mbt:replay-trace (make-instance 'group-driver) trace)))

;; The scenarios of tests/conformance/task-group.lisp, whose outcomes come from
;; asyncio.TaskGroup, and the corners between them.
(deftest-parametrize scenario
    ((steps outcome)
     :ids ("all-ok" "empty" "one-fails" "two-fail-same-tick" "last-one-fails" "body-fails"
           "parent-cancel" "parent-cancel-before-start" "cancel-in-body" "cancel-then-body-fails"
           "child-canceled-alone" "child-canceled-before-start" "all-canceled-alone"
           "spawn-later" "spawn-while-abort-queued" "cancel-while-abort-queued")
     ('(("spawn") ("spawn") ("endBody") ("nextTick") ("settleChild" 2) ("settleChild" 1)) :resolved)
     ('(("endBody")) :resolved)
     ('(("spawn") ("spawn") ("spawn") ("endBody") ("nextTick") ("settleChild" 3) ("failChild" 1) ("nextTick"))
      :rejected-errors)
     ('(("spawn") ("spawn") ("spawn") ("endBody") ("nextTick") ("failChild" 1) ("failChild" 2) ("nextTick"))
      :rejected-errors)
     ('(("spawn") ("endBody") ("nextTick") ("failChild" 1)) :rejected-errors)
     ('(("spawn") ("failBody")) :rejected-errors)
     ('(("spawn") ("spawn") ("endBody") ("nextTick") ("cancelGroup")) :rejected-reason)
     ('(("spawn") ("endBody") ("cancelGroup")) :rejected-reason)
     ('(("spawn") ("cancelGroup") ("endBody")) :rejected-reason)
     ('(("spawn") ("cancelGroup") ("failBody")) :rejected-errors)
     ('(("spawn") ("spawn") ("endBody") ("nextTick") ("cancelChild" 1) ("settleChild" 2)) :resolved)
     ('(("spawn") ("spawn") ("cancelChild" 1) ("endBody") ("nextTick") ("settleChild" 2)) :resolved)
     ('(("spawn") ("endBody") ("cancelChild" 1)) :resolved)
     ('(("spawn") ("endBody") ("nextTick") ("spawn") ("settleChild" 1) ("nextTick") ("settleChild" 2)) :resolved)
     ('(("spawn") ("spawn") ("endBody") ("nextTick") ("failChild" 1) ("spawn") ("nextTick")) :rejected-errors)
     ('(("spawn") ("spawn") ("endBody") ("nextTick") ("failChild" 1) ("cancelGroup")) :rejected-errors))
  (let ((trace (model-trace steps)))
    (ok (eq outcome (itf:state-value (first (last (itf:trace-states trace))) "outcome")) "the model")
    (ok (eq :ok (replay trace)) "TASK-GROUP agrees at every step")))

(deftest frozen-traces
  (let ((files (trace-files)))
    (ok (= 8 (length files)))
    (dolist (file files)
      (let ((trace (itf:read-itf file)))
        (ok (eq :ok (nth-value 1 (mbt:replay-trace (mbt:make-clos-driver 'task-group-spec) trace)))
            (format nil "~A: the model's class" (pathname-name file)))
        (ok (eq :ok (replay trace)) (format nil "~A: TASK-GROUP" (pathname-name file)))))))

;;; A group that breaks a rule must not pass: here a failed child reports success.

(defclass forgiving-driver (group-driver) ())

(defmethod mbt:mbt-apply ((driver forgiving-driver) cell action picks state)
  (call-next-method driver cell (if (string= action "failChild") "settleChild" action) picks state))

(deftest a-wrong-group-is-caught
  (let ((trace (model-trace '(("spawn") ("spawn") ("endBody") ("nextTick") ("failChild" 1) ("nextTick")))))
    (ok (equal '(5 "children")
               (handler-case (mbt:replay-trace (make-instance 'forgiving-driver) trace)
                 (spec:spec-conformance-divergence (c)
                   (list (spec:divergence-step-index c) (spec:divergence-variable c))))))))

(deftest golden-quint
  (ok (string= (uiop:read-file-string (repository-file "spec/TaskGroup.qnt") :external-format :utf-8)
               (spec-backend-quint:emit-to-string (spec:find-spec 'task-group-spec)))))

(deftest fresh-traces
  (if (not (spec-backend-quint:quint-available-p))
      (skip "quint is not on PATH")
      (let ((result (spec:simulate 'task-group-spec :invariants :all :seed 38 :n-traces 200
                                                    :max-samples 5000 :max-steps 20)))
        (ok (eq :ok (spec:result-status result)) "no invariant violated")
        (ok (loop for trace in (spec:result-traces result) always (eq :ok (replay trace)))
            (format nil "TASK-GROUP follows ~D traces" (length (spec:result-traces result)))))))

(deftest every-state
  (if (not (and (spec-backend-quint:quint-available-p) (spec-backend-quint:java-available-p)))
      (skip "needs quint and Java")
      (ok (eq :ok (spec:result-status (spec:verify 'task-group-spec :invariants :all :checker :tlc)))
          "TLC: every invariant holds in every reachable state")))

(defun freeze-spec ()
  "Rewrite spec/TaskGroup.qnt and tests/spec/traces/."
  (with-open-file (out (repository-file "spec/TaskGroup.qnt")
                       :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string (spec-backend-quint:emit-to-string (spec:find-spec 'task-group-spec)) out))
  (loop for trace in (spec:result-traces
                      (spec:simulate 'task-group-spec :invariants :all :seed 38 :n-traces 8
                                                      :max-samples 5000 :max-steps 20))
        for i from 1
        do (itf:write-itf trace (ensure-directories-exist
                                 (repository-file (format nil "tests/spec/traces/~2,'0D.itf.json" i))))))
