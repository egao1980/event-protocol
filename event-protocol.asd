(defsystem "event-protocol"
  :version "0.11.0"
  :description "Tiny CLOS event-loop protocol for cl-stack (generics + conditions)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "atomic-protocol" "0.2.0") (:version "concurrency-protocol" "0.1.0"))

  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "conditions")
               (:file "protocol")
               (:file "loop")
               (:file "cancel-token"))
  :in-order-to ((test-op (test-op "event-protocol/tests" "event-protocol/promises/tests"
                                  "event-protocol/spec/tests")))
  :properties
  (:cl-repo (:provides ("event-protocol" "event-protocol/conformance"
                        "event-protocol/promises"))))

(defsystem "event-protocol/tests"
  :depends-on ("event-protocol" (:version "concurrency-protocol" "0.1.0")
               (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "protocol-test")
               (:file "cancel-token-test")
               (:file "cancel-threads-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))

;;; Shared Rove suite — backends set *TEST-BACKEND-MAKER* and call (rove:run this).
(defsystem "event-protocol/conformance"
  :description "Backend-agnostic event-protocol conformance suite (Rove)"
  :depends-on ("event-protocol" "event-protocol/promises" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests/conformance"
  :serial t
  :components ((:file "package")
               (:file "suite")
               (:file "asyncio-call")
               (:file "asyncio-io")
               (:file "wake-thread")
               (:file "submit")
               (:file "idle")
               (:file "libuv-loop")
               (:file "callbacks")
               (:file "close-stop")
               (:file "task-group")
               (:static-file "gold/task-group-gold.sexp")
               (:static-file "gold/gen_task_group_gold.py")))
  ;; Backends set *test-backend-maker* then (rove:run (asdf:find-system "event-protocol/conformance")).

;;; Promise facade — Blackbird stays out of the core system.
(defsystem "event-protocol/promises"
  :description "Blackbird promise facade over event-protocol (callback + cancel)"
  :depends-on ("event-protocol" "blackbird" (:version "concurrency-protocol" "0.1.0"))
  :serial t
  :pathname "src"
  :components ((:file "promises-package")
               (:file "promises")
               (:file "task-group"))
  :in-order-to ((test-op (test-op "event-protocol/promises/tests"))))

(defsystem "event-protocol/promises/tests"
  :depends-on ("event-protocol/promises" "concurrency-protocol" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests/promises"
  :serial t
  :components ((:file "package")
               (:file "promises-test")
               (:file "await-promise-test")
               (:file "await-edge-test")
               (:file "threads-test")
               (:file "retention-test")
               (:file "task-group-test")
               (:file "make-promise-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))

;;; The task group as a formal model (#38); not published.
(defsystem "event-protocol/spec"
  :description "Task-group states as one DEFSPEC: CLOS class and Quint module"
  :depends-on ((:version "spec-protocol" "0.2.1"))
  :pathname "spec"
  :serial t
  :components ((:file "package")
               (:file "task-group-spec")))

(defsystem "event-protocol/spec/tests"
  :depends-on ("event-protocol/spec" "event-protocol/promises"
               (:version "spec-backend-quint" "0.3.0") "process-backend-uiop" "json-backend-jzon"
               (:version "rove" "0.15.1"))
  :pathname "tests/spec"
  :serial t
  :components ((:file "package")
               (:file "group-driver")
               (:file "model-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
