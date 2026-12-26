(in-package #:event-protocol/spec)

;;; The states of a task group (#38): asyncio.TaskGroup's rules, not the code's.
;;; The body runs first and to its end; children start on a later tick. A failed
;;; child queues the abort for the next tick, so failures of one tick are all
;;; kept. The parent token cancels at once.

(defspec task-group-spec
    (:module "TaskGroup"
     :instance ("TaskGroupTest" (max-children 3))
     :doc "Structured concurrency: running, canceling, done.")
  (const max-children int)

  (type group-state (or :running :canceling :done))
  (type child (or :queued :started :settled :failed :canceled))
  (type tick (or :start :abort))
  (type outcome (or :undecided :resolved :rejected-errors :rejected-reason))

  (var group group-state)
  (var body bool)                       ; the body is still running
  (var children (map int child))        ; numbered from 1 in spawn order
  (var queue (list tick))               ; what the group has deferred on the loop
  (var outcome outcome)                 ; of the group's promise

  (pure-def is-pending ((c child)) (:returns bool)
            (or (= c :queued) (= c :started)))
  (pure-def any-in ((cs (map int child)) (c child)) (:returns bool)
            (exists (keys cs) (lambda (i) (= (get cs i) c))))
  (pure-def any-pending ((cs (map int child))) (:returns bool)
            (exists (keys cs) (lambda (i) (is-pending (get cs i)))))
  (pure-def cancel-pending ((cs (map int child))) (:returns (map int child))
            (map-by (keys cs) (lambda (i) (if (is-pending (get cs i)) :canceled (get cs i)))))
  (pure-def start-queued ((cs (map int child))) (:returns (map int child))
            (map-by (keys cs) (lambda (i) (if (= (get cs i) :queued) :started (get cs i)))))
  (pure-def final-outcome ((cs (map int child)) (canceled bool)) (:returns outcome)
            (if (any-in cs :failed)
                :rejected-errors
                (if canceled :rejected-reason :resolved)))
  (pure-def has-tick ((q (list tick)) (k tick)) (:returns bool)
            (> (length (select q (lambda (x) (= x k)))) 0))

  (action init
    (setf group :running body t children (map-lit) queue (list) outcome :undecided))

  ;; from the body, or from anything that holds the group later
  (action spawn
          (:guard (= group :running) (< (size (keys children)) max-children))
          (let ((n (+ (size (keys children)) 1)))
            (setf children (map-by (union (keys children) (set n))
                                   (lambda (i) (if (= i n) :queued (get children i))))
                  queue (if (has-tick queue :start) queue (append queue :start)))))

  (action end-body
    (:guard body)
    (if (any-pending children)
        (setf body nil)
        (setf body nil group :done queue (list)
              outcome (final-outcome children (= group :canceling)))))

  (action fail-body
    (:guard body)
    (setf body nil group :done queue (list)
          children (cancel-pending children)
          outcome :rejected-errors))

  ;; the loop runs the oldest function the group has deferred
  (action next-tick
    (:guard (not body) (> (length queue) 0))
    (if (= (head queue) :start)
        (setf children (start-queued children) queue (tail queue))
        (setf children (cancel-pending children) group :done queue (list)
              outcome :rejected-errors)))

  (action settle-child ((i int))
    (:guard (in i (keys children)) (= (get children i) :started))
    (let ((cs (put children i :settled)))
      (if (any-pending cs)
          (setf children cs)
          (setf children cs group :done queue (list) outcome (final-outcome cs nil)))))

  (action fail-child ((i int))
    (:guard (in i (keys children)) (= (get children i) :started))
    (let ((cs (put children i :failed)))
      (if (any-pending cs)
          (setf children cs
                queue (if (has-tick queue :abort) queue (append queue :abort)))
          (setf children cs group :done queue (list) outcome :rejected-errors))))

  ;; one child alone: no failure
  (action cancel-child ((i int))
    (:guard (in i (keys children)) (is-pending (get children i)))
    (let ((cs (put children i :canceled)))
      (if (or body (any-pending cs))
          (setf children cs)
          (setf children cs group :done queue (list) outcome (final-outcome cs nil)))))

  ;; the parent token, or the group's deadline
  (action cancel-group
    (:guard (= group :running))
    (let ((cs (cancel-pending children)))
      (if body
          (setf children cs group :canceling)
          (setf children cs group :done queue (list) outcome (final-outcome cs t)))))

  (invariant done-has-no-pending-child
    (implies (= group :done) (not (any-pending children))))
  (invariant done-iff-decided
    (iff (= group :done) (/= outcome :undecided)))
  (invariant failure-ends-the-group
    (implies (any-in children :failed) (or (= group :done) (has-tick queue :abort))))
  (invariant resolved-has-no-failure
    (implies (= outcome :resolved) (not (any-in children :failed))))
  ;; so no child was spawned after the cancel
  (invariant canceling-has-no-pending-child
    (implies (= group :canceling) (and body (not (any-pending children)))))
  (invariant children-wait-for-the-body
    (implies body (forall (keys children)
                          (lambda (i) (or (= (get children i) :queued)
                                          (= (get children i) :canceled))))))
  (invariant queued-child-will-start
    (implies (any-in children :queued) (has-tick queue :start)))

  (:spec-only
   (action step
     (any spawn end-body fail-body next-tick cancel-group
          (nondet (i (one-of (to 1 max-children)))
            (any (settle-child i) (fail-child i) (cancel-child i)))))))
