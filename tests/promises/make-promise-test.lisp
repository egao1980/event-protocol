(in-package #:event-protocol/promises/tests)

;;; MAKE-PROMISE / WAIT-PROMISE / PROMISE-STATE / REQUEST-CANCEL-ON-LOOP.
;;; Threads come from BT (v1): BT2:MAKE-THREAD on ECL 26.5.5 fails with
;;; "recursively lock" in its own wrapper, even for (lambda () 1).

;;; A null loop whose WAKE-CALL is thread-safe: an inbox under a lock.
(defclass hop-backend (null-backend) ())

(defclass hop-loop (null-loop)
  ((lock :initform (stack-concurrency:make-lock :name "hop-loop") :reader hop-lock)
   (inbox :initform '() :accessor hop-inbox)))

(defmethod make-event-loop ((backend hop-backend) &key)
  (make-instance 'hop-loop :backend backend))

(defmethod wake-call ((backend hop-backend) (loop hop-loop) function)
  (stack-concurrency:with-lock ((hop-lock loop))
    (push function (hop-inbox loop)))
  loop)

(defmethod run ((backend hop-backend) (loop hop-loop) &key (stop-when-idle t))
  (setf (null-loop-running-p loop) t)
  (with-event-loop-var (loop)
    (loop while (null-loop-running-p loop)
          do (let ((fns (stack-concurrency:with-lock ((hop-lock loop))
                          (shiftf (hop-inbox loop) '()))))
               (cond (fns (mapc #'funcall (reverse fns)))
                     (stop-when-idle (setf (null-loop-running-p loop) nil))
                     (t (sleep 0.001))))))
  loop)

(deffixture hop-loop-fixture ()
  "A HOP-LOOP running on its own thread; yields (LIST BACKEND LOOP THREAD)."
  (let* ((backend (make-instance 'hop-backend))
         (loop (make-event-loop backend))
         (thread (stack-concurrency:make-thread (lambda () (run backend loop :stop-when-idle nil))
                                                :name "hop-loop")))
    (yield (list backend loop thread))
    (wake-call backend loop (lambda () (stop backend loop)))
    (stack-concurrency:join-thread thread)))

(defun start-threads (n fn)
  "N threads calling FN with their index; returns them."
  (loop for i below n
        collect (let ((i i))
                  (stack-concurrency:make-thread (lambda () (funcall fn i)) :name "promise-test"))))

(deftest make-promise-first-settle-wins
  (let ((rounds 200)
        (all-one t)
        (states-ok t))
    (dotimes (r rounds)
      (multiple-value-bind (p resolve reject) (make-promise)
        (let* ((go nil)
               (threads (start-threads
                         8 (lambda (i)
                             (loop until go do (stack-concurrency:thread-yield))
                             (if (evenp i)
                                 (funcall resolve i)
                                 (funcall reject (make-condition 'simple-error
                                                                 :format-control "t~D"
                                                                 :format-arguments (list i))))))))
          (setf go t)
          (let ((wins (count t (mapcar #'stack-concurrency:join-thread threads))))
            (unless (= wins 1) (setf all-one nil)))
          (unless (member (promise-state p) '(:resolved :rejected))
            (setf states-ok nil)))))
    (ok all-one "exactly one of 8 settlers wins, every round")
    (ok states-ok "the promise is settled after the race")))

(deftest wait-promise-wakes-every-waiter
  (multiple-value-bind (p resolve) (make-promise)
    (let ((waiters (start-threads 6 (lambda (i) (declare (ignore i))
                                      (multiple-value-list (wait-promise p :timeout 10))))))
      (sleep 0.05)
      (ok (eq (promise-state p) :pending))
      (ok (eq t (funcall resolve :a :b)))
      (ok (null (funcall resolve :late)) "a second resolve loses")
      (ok (every (lambda (r) (equal r '(:a :b)))
                 (mapcar #'stack-concurrency:join-thread waiters))
          "all waiters get both values")
      (ok (equal (multiple-value-list (wait-promise p)) '(:a :b))
          "a settled promise returns at once"))))

(deftest wait-promise-resignals-rejection
  (multiple-value-bind (p resolve reject) (make-promise)
    (declare (ignore resolve))
    (funcall reject (make-condition 'event-error :message "boom"))
    (ok (eq (promise-state p) :rejected))
    (ok (signals (wait-promise p) 'event-error))))

(deftest wait-promise-timeout
  (let ((p (make-promise)))
    (ok (signals (wait-promise p :timeout 0.05) 'await-timeout))
    (ok (eq (promise-state p) :pending) "the promise is left pending")))

(deftest cancel-promise-runs-on-cancel-once-and-wakes-waiters
  (let ((calls 0)
        (lock (stack-concurrency:make-lock)))
    (multiple-value-bind (p resolve)
        (make-promise :on-cancel (lambda (reason)
                                   (declare (ignore reason))
                                   (stack-concurrency:with-lock (lock) (incf calls))))
      (let ((waiters (start-threads 3 (lambda (i) (declare (ignore i))
                                        (handler-case (wait-promise p :timeout 10)
                                          (event-canceled () :canceled))))))
        (sleep 0.05)
        (mapc #'stack-concurrency:join-thread
              (start-threads 4 (lambda (i) (declare (ignore i)) (cancel-promise p))))
        (ok (= calls 1) "on-cancel ran once")
        (ok (every (lambda (r) (eq r :canceled)) (mapcar #'stack-concurrency:join-thread waiters))
            "waiters woke with the cancel reason")
        (ok (null (funcall resolve 1)) "resolve after cancel loses")
        (cancel-promise p)
        (ok (= calls 1) "a late cancel does not call on-cancel")))))

(deftest on-cancel-dropped-after-resolve
  (let ((called nil))
    (multiple-value-bind (p resolve)
        (make-promise :on-cancel (lambda (r) (declare (ignore r)) (setf called t)))
      (funcall resolve :done)
      (cancel-promise p)
      (ok (not called))
      (ok (eq (wait-promise p) :done)))))

(deftest resolve-rejects-a-promise-value
  (multiple-value-bind (p resolve) (make-promise)
    (ok (signals (funcall resolve (blackbird-base:make-promise)) 'event-error))
    (ok (eq (promise-state p) :pending))))

(deftest make-promise-without-loop-delivers-on-settling-thread
  (multiple-value-bind (p resolve) (make-promise)
    (let ((seen nil))
      (blackbird:attach p (lambda (v) (setf seen (list v (stack-concurrency:current-thread)))))
      (let ((settler (stack-concurrency:make-thread (lambda () (funcall resolve 7) (stack-concurrency:current-thread)))))
        (let ((thread (stack-concurrency:join-thread settler)))
          (ok (equal seen (list 7 thread))))))))

(deftest make-promise-loop-hop
  (with-fixture (hop hop-loop-fixture)
    (destructuring-bind (backend loop thread) hop
      (multiple-value-bind (p resolve) (make-promise :loop loop :backend backend)
        (multiple-value-bind (seen done) (make-promise)
          (blackbird:attach p (lambda (v) (funcall done (list v (stack-concurrency:current-thread)))))
          (stack-concurrency:join-thread (stack-concurrency:make-thread (lambda () (funcall resolve :hop))))
          (ok (eq (promise-state p) :resolved) "state flips before delivery")
          (ok (equal (wait-promise seen :timeout 10) (list :hop thread))
              "callback ran on the loop thread"))))))

(deftest make-promise-token-link
  (let ((token (make-cancel-token))
        (reason nil))
    (multiple-value-bind (p) (make-promise :token token
                                           :on-cancel (lambda (r) (setf reason r)))
      (request-cancel token)
      (ok (eq (promise-state p) :rejected))
      (ok (typep reason 'event-canceled) "on-cancel got the token's reason")
      (ok (signals (wait-promise p) 'event-canceled))))
  (let ((token (make-cancel-token)))
    (request-cancel token)
    (ok (eq (promise-state (make-promise :token token)) :rejected)
        "a canceled token rejects at once")))

(deftest request-cancel-on-loop-from-another-thread
  (with-fixture (hop hop-loop-fixture)
    (destructuring-bind (backend loop thread) hop
      (declare (ignore thread))
      (let ((token (make-cancel-token)))
        (multiple-value-bind (p) (make-promise :loop loop :backend backend :token token)
          (stack-concurrency:join-thread
           (stack-concurrency:make-thread
            (lambda ()
              (request-cancel-on-loop token loop :backend backend
                                                 :reason (make-condition 'event-canceled
                                                                         :message "from python")))))
          (ok (signals (wait-promise p :timeout 10) 'event-canceled))
          (ok (cancel-token-canceled-p token)))))))

(deftest wait-promise-on-blackbird-promise
  (let ((done (blackbird-base:make-promise)))
    (blackbird-base:finish done 1 2)
    (ok (equal (multiple-value-list (wait-promise done)) '(1 2))
        "a finished Blackbird promise, no loop")
    (ok (eq (promise-state done) :resolved)))
  (let ((failed (blackbird-base:make-promise)))
    (blackbird:signal-error failed (make-condition 'event-error :message "x"))
    (ok (eq (promise-state failed) :rejected))
    (ok (signals (wait-promise failed) 'event-error)))
  (ok (eq (promise-state (blackbird-base:make-promise)) :pending))
  (with-fixture (hop hop-loop-fixture)
    (destructuring-bind (backend loop thread) hop
      (declare (ignore thread))
      (let ((p (blackbird-base:make-promise)))
        ;; Settled on the loop, later; attached on the loop through :LOOP.
        (wake-call backend loop (lambda ()
                                  (wake-call backend loop
                                             (lambda () (blackbird-base:finish p :on-loop)))))
        (ok (eq (wait-promise p :loop loop :backend backend :timeout 10) :on-loop))))))

(deftest make-promise-stress
  (let* ((n 2000)
         (promises (make-array n))
         (resolvers (make-array n))
         (wins (make-array n :initial-element 0))
         (lock (stack-concurrency:make-lock)))
    (dotimes (i n)
      (multiple-value-bind (p resolve) (make-promise)
        (setf (aref promises i) p
              (aref resolvers i) resolve)))
    (let ((waiter (stack-concurrency:make-thread
                   (lambda ()
                     (loop for i below n
                           always (eql (wait-promise (aref promises i) :timeout 30) i)))))
          (settlers (start-threads
                     4 (lambda (k) (declare (ignore k))
                         (dotimes (i n)
                           (when (funcall (aref resolvers i) i)
                             (stack-concurrency:with-lock (lock) (incf (aref wins i)))))))))
      (mapc #'stack-concurrency:join-thread settlers)
      (ok (stack-concurrency:join-thread waiter) "the waiter saw every value")
      (ok (every (lambda (w) (= w 1)) wins) "each of 2000 promises won once"))))

;;; ON-SETTLED (0.7.0)

(deftest on-settled-runs-once-on-the-settling-thread
  (multiple-value-bind (p resolve) (make-promise)
    (let* ((lock (stack-concurrency:make-lock))
           (seen '())
           (fn (lambda (state result)
                 (stack-concurrency:with-lock (lock)
                   (push (list state result (stack-concurrency:current-thread)) seen)))))
      (mapc #'stack-concurrency:join-thread (start-threads 8 (lambda (i) (declare (ignore i)) (on-settled p fn))))
      (ok (null seen) "nothing runs while pending")
      (let ((settler (stack-concurrency:make-thread (lambda () (funcall resolve 1 2) (stack-concurrency:current-thread)))))
        (let ((thread (stack-concurrency:join-thread settler)))
          (ok (= (length seen) 8) "every observer ran once")
          (ok (every (lambda (s) (equal s (list :resolved '(1 2) thread))) seen)
              "with the values, on the settling thread"))))))

(deftest on-settled-after-settle-runs-at-once
  (multiple-value-bind (p resolve reject) (make-promise)
    (declare (ignore resolve))
    (let ((c (make-condition 'event-error :message "x"))
          (seen nil))
      (funcall reject c)
      (ok (eq (on-settled p (lambda (state result) (setf seen (list state result)))) p))
      (ok (equal seen (list :rejected c)) "rejected: the condition, here and now"))))

(deftest on-settled-sees-cancel
  (let ((p (make-promise))
        (seen nil))
    (on-settled p (lambda (state result) (setf seen (list state (type-of result)))))
    (cancel-promise p)
    (ok (equal seen '(:rejected event-canceled)))))

(deftest on-settled-error-is-warned
  (multiple-value-bind (p resolve) (make-promise)
    (let ((after nil)
          (warned 0))
      (on-settled p (lambda (s r) (declare (ignore s r)) (error "observer fails")))
      (on-settled p (lambda (s r) (declare (ignore s)) (setf after r)))
      (handler-bind ((warning (lambda (w) (incf warned) (muffle-warning w))))
        (funcall resolve :v))
      (ok (= warned 1) "the failing observer is warned")
      (ok (equal after '(:v)) "later observers still run"))))

(deftest on-settled-race-with-settle
  ;; Observers added while another thread settles: each runs exactly once.
  (let ((ok t))
    (dotimes (r 200)
      (multiple-value-bind (p resolve) (make-promise)
        (let* ((count 0)
               (lock (stack-concurrency:make-lock))
               (fn (lambda (s v) (declare (ignore s v)) (stack-concurrency:with-lock (lock) (incf count))))
               (go nil)
               (adders (start-threads 4 (lambda (i) (declare (ignore i))
                                          (loop until go do (stack-concurrency:thread-yield))
                                          (dotimes (k 5) (on-settled p fn)))))
               (settler (stack-concurrency:make-thread (lambda () (loop until go do (stack-concurrency:thread-yield))
                                                         (funcall resolve r)))))
          (setf go t)
          (mapc #'stack-concurrency:join-thread (cons settler adders))
          (unless (= count 20) (setf ok nil)))))
    (ok ok "20 observers, 20 calls, every round")))

(deftest on-settled-plain-promise-through-loop
  (with-fixture (hop hop-loop-fixture)
    (destructuring-bind (backend loop thread) hop
      (let ((p (blackbird-base:make-promise)))
        (multiple-value-bind (done resolve-done) (make-promise)
          (on-settled p (lambda (state result)
                          (funcall resolve-done (list state result (stack-concurrency:current-thread))))
                      :loop loop :backend backend)
          (wake-call backend loop (lambda () (blackbird-base:finish p :x)))
          (ok (equal (wait-promise done :timeout 5) (list :resolved '(:x) thread))
              "attached and delivered on the loop thread"))))))
