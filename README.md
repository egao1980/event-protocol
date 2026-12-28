# event-protocol

MIT. Tiny CLOS **event-loop protocol** for [cl-stack](https://github.com/egao1980/cl-stack).

Generics + conditions + shared conformance suite. **No natives here.**

| Layer | Repo |
|-------|------|
| Protocol | this repo |
| Default backend (Windows-primary) | [`egao1980/event-backend-libuv`](https://github.com/egao1980/event-backend-libuv) |
| Second backend (Unix) | [`egao1980/event-backend-libev`](https://github.com/egao1980/event-backend-libev) |
| Optional BT pools (backends, not this protocol) | [`egao1980/cl-stack-executors`](https://github.com/egao1980/cl-stack-executors) |

**Brief:** [cl-stack `docs/capabilities/event-protocol.md`](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/event-protocol.md)

App DX (promises) is the secondary ASDF system `event-protocol/promises`
(package `event-protocol/promises`, nickname `stack-event-promises`):
`defer-promise`, `sleep-promise`, `submit-promise`, `cancel-promise`, `await`,
`gather`, `run-promise`, `make-promise`, `wait-promise`, `promise-state`, `on-settled`.
Blackbird and bordeaux-threads live only in that system. **Backends stay
callback + cancel tokens.**

## Default event backend

Loading a backend registers a zero-argument constructor with
`event-protocol:register-event-backend-maker`. The first one wins.
Libuv passes `:preferred t` so it takes precedence in either load order.
Registration stores a function in `event-protocol:*default-event-backend-maker*`
without creating a backend or loop. Bind this variable to nil to disable
the fallback.

`run-promise` uses an explicit `:backend`, then a bound `*event-backend*`,
then the registered constructor. It always opens a fresh loop. With no loop
bound, `await` also opens a temporary loop for a starter or an existing
promise. Both bind the backend and loop during the call and close any loop
they created on every exit. A bound loop stays with its owner. Work already
scheduled on another loop still needs that loop to run.

Without a backend, both operations signal `event-error`. Timeouts and
cancellation keep their existing conditions. No new restarts are needed.

## Promises from synchronous code (asyncio shape)

| Python | event-protocol/promises |
|--------|-------------------------|
| `asyncio.run(main())` | `(run-promise (lambda () …promise…) :backend b)` (fresh loop, bound, awaited, closed) |
| `await aw` / `loop.run_until_complete(aw)` | `(await promise :timeout s)` on the bound loop |
| `asyncio.gather(a, b, c)` | `(gather a b c)` (promise of the values, in argument order) |
| `asyncio.wait_for(aw, s)` timeout | `await-timeout` (an `event-error`, `await-timeout-seconds`) |

```lisp
(asdf:load-system "event-protocol/promises")
(asdf:load-system "event-backend-libuv")
(asdf:load-system "cl-stack-http")

(stack-event-promises:run-promise
 (lambda ()
   (stack-event-promises:gather
    (stack-http:get-async "https://httpbin.org/get")
    (stack-http:get-async "https://httpbin.org/uuid")))

 :timeout 30)
;; => (#<HTTP-RESPONSE> #<HTTP-RESPONSE>)
```

`await` takes a Blackbird promise or a `(lambda (resolve reject) …)` starter.
It runs the loop with `:stop-when-idle nil` and stops it as soon as the
promise settles, so idle pooled connections or timers left on the loop do
not hold it. A plain `(run backend loop)` waits for those. Its timeout timer
is canceled when the promise settles first. `run-promise` closes its loop on
every exit, which cancels any handles still pending on it. A THUNK that
returns a plain value gets that value back.

Threads (0.4.0): each thread may drive its own loop with these promises at
once. `defer-promise` / `sleep-promise` return an `event-promise` that holds
its own cancel handle; there is no shared table (#34).

## Promises settled from any thread (0.6.0)

For code outside the loop: a worker thread, a foreign runtime (Python's
asyncio thread), a plain thread with no loop.

| Python / JS | event-protocol/promises |
|-------------|-------------------------|
| `fut = loop.create_future()` / `new Promise((res, rej) => …)` | `(make-promise :loop l)` → `(values promise resolve reject)` |
| `loop.call_soon_threadsafe(fut.set_result, v)` | `(funcall resolve v)` from any thread; first call wins (→ `t`) |
| `fut.set_exception(e)` | `(funcall reject condition)` |
| `concurrent.futures.Future.result(timeout)` | `(wait-promise p :timeout s)` (blocks; no loop driven) → `await-timeout` |
| `fut.add_done_callback` on cancel / `AbortSignal` | `:on-cancel (lambda (reason) …)`, `:token tok` |
| `fut.done()` / `fut.exception()` | `(promise-state p)` → `:pending` / `:resolved` / `:rejected` |
| `cf.add_done_callback(f)` (any thread, 0.7.0) | `(on-settled p (lambda (state result) …))`: settling thread, or at once |
| `loop.call_soon_threadsafe(task.cancel)` | `(request-cancel-on-loop tok loop :backend b)` |

- `resolve` / `reject` flip the state under the promise's own lock and wake
  `wait-promise` waiters at once. Blackbird callbacks then run on `:loop`
  (through `wake-call`), or on the settling thread when there is no loop.
- `cancel-promise` takes the same path: waiters wake, then `:on-cancel`
  runs once (not after a resolve).
- `wait-promise` on any other Blackbird promise attaches through
  `wake-call` on `:loop` when given (else on the calling thread).
- `on-settled` (0.7.0) observes without blocking and from any thread: for a
  bridge that must not hold a thread per pending promise (Python awaiting a
  Lisp promise). `result` is the values list or the condition. Other
  promises attach through `wake-call` on `:loop`, as for `wait-promise`.

## Cancel tokens and task groups (0.5.0)

Structured concurrency (#32). Python `asyncio.TaskGroup` / `asyncio.timeout`,
Java `StructuredTaskScope`, Node `AbortController` are the models.

| Python / Node | event-protocol |
|---------------|----------------|
| `AbortController()` / `.abort(reason)` | `(make-cancel-token)` / `(request-cancel tok reason)` |
| `signal.addEventListener("abort", f)` | `(on-cancel tok f)` → registration, `(remove-on-cancel tok reg)` |
| `signal.throwIfAborted()` | `(check-cancel tok)` |
| `AbortSignal.timeout(ms)` / `asyncio.timeout(s)` | `(make-cancel-token :timeout s)` / `(cancel-after tok s)` → `event-timeout` |
| `AbortSignal.any([parent])` | `(make-cancel-token :parent tok)` |
| `async with TaskGroup() as tg:` | `(with-task-group (g) …)` (sync) / `(task-group (lambda (g) …))` (promise) |
| `tg.create_task(coro)` | `(spawn-task g (lambda (tok) …promise…))` |
| `ExceptionGroup` | `task-group-error`, `task-group-errors` |

```lisp
(with-task-group (g :timeout 5)
  (spawn-task g (lambda (tok) (stack-http:get-async url-1)))       ; values in spawn order
  (spawn-task g (lambda (tok) (sleep-promise *event-loop* 1 :token tok))))
;; first failure cancels the other children, then signals TASK-GROUP-ERROR
```

- Core (`event-protocol`, needs only atomic-protocol and concurrency-protocol): `cancel-token`, `make-cancel-token`,
  `request-cancel`, `on-cancel`, `remove-on-cancel`, `check-cancel`,
  `cancel-after`, `close-cancel-token`, condition `event-timeout` (an
  `event-canceled`).
- Threads (0.10.0, [#53](https://github.com/egao1980/event-protocol/issues/53)):
  `on-cancel`, `remove-on-cancel`, `check-cancel`, `cancel-token-canceled-p` and
  `cancel-token-reason` work from any thread. `request-cancel` runs the callbacks
  on its caller's thread, so it belongs on the loop's: from another thread,
  `(request-cancel-on-loop tok loop :backend b)` (a `wake-call`). See below.
- Promises: `:token` on `defer-promise`, `sleep-promise`, `submit-promise`,
  `await`; `link-cancel-token`; `cancel-promise` takes a reason.
- Groups: children start on the next tick, in spawn order. Each child gets
  its own token (canceled with the group's); pass it on so canceling reaches
  the work. The first failure cancels the rest; failures in the same tick
  are all kept. A canceled child is no failure. `spawn-task` on a canceling
  or done group signals `task-group-closed`. `:token` cancels the group from
  outside (rejects with the reason); `:timeout` rejects with `event-timeout`.
- Gold: `tests/conformance/gold/` holds `asyncio.TaskGroup` outcomes from
  `uv run --no-project python tests/conformance/gold/gen_task_group_gold.py`;
  the conformance suite replays each scenario on the backend under test.
- Cancellation is cooperative: a child that ignores its token is still
  rejected when the group cancels, but its work runs on.

### A worker blocked in a call

The worker registers its own way out and needs only the token, no loop:

```lisp
(let ((reg (on-cancel tok (lambda (reason)
                            (declare (ignore reason))
                            (shut-down socket)))))        ; wakes the blocked read
  (unwind-protect (progn (read-sequence buffer stream)
                         (check-cancel tok))
    (remove-on-cancel tok reg)))
```

- The function runs once, on the thread that cancels (normally the loop's), so
  it may only do what is safe from there. On a token that is already canceled it
  runs at once on the registering thread, and `on-cancel` returns NIL.
- `remove-on-cancel` returns true when the function has not run and never will.
  NIL: it ran, is running on another thread, or was removed before. It does not
  wait for a running function. .NET: `CancellationTokenRegistration.Unregister`.
- `make-cancel-token`, `cancel-after` and `close-cancel-token` stay on the loop's
  thread: they touch its timers.

## Task groups as a formal model

`event-protocol/spec` ([#38](https://github.com/egao1980/event-protocol/issues/38),
in the repo, not published) is one
[`defspec`](https://github.com/egao1980/spec-protocol) of the group's states:
`spec/task-group-spec.lisp`, with its Quint text in `spec/TaskGroup.qnt`.

- State: the group (running, canceling, done), whether the body still runs, each
  child (queued, started, settled, failed, canceled), what the group has deferred
  on the loop, and the outcome of its promise.
- Invariants: a done group has no pending child; a failure ends the group on the
  next tick at the latest; a canceling group has no pending child, so nothing was
  spawned after the cancel; a queued child will start.
- `event-protocol/spec/tests` replays traces on the real `task-group` and compares
  every step: the conformance scenarios, 8 frozen traces, and 200 fresh ones when
  `quint` is on `PATH`. With `JAVA_HOME` set, TLC checks every reachable state
  (172 with three children).
- After a change to the model: `(event-protocol/spec/tests:freeze-spec)`.

## Load / test

```bash
cl-repo test        # event-protocol/tests + promises/tests + spec/tests
```

Conformance suite: ASDF system `event-protocol/conformance` (0.5.0: needs
`event-protocol/promises`, so Blackbird; set
`event-protocol/conformance:*test-backend-maker*` from a backend test system).
Provenance: [`tests/conformance/PROVENANCE.md`](tests/conformance/PROVENANCE.md).

## Which thread may do what

0.11.0, [#61](https://github.com/egao1980/event-protocol/issues/61):

| Call | From another thread | On a loop that is not running | On a closed loop |
|------|---------------------|-------------------------------|------------------|
| `run` | `event-loop-error` while the loop is in `run` | runs it | `event-loop-error` |
| `stop` | wakes the loop, `run` returns | kept: the next `run` returns at once and uses it up | `event-loop-error` |
| `wake`, `wake-call`, `submit` | yes | kept for the next `run` | `event-loop-error` |
| `close-event-loop` | that `run` returns and frees the loop; the close waits for it | frees it | nothing |
| the rest (`defer`, `sleep*`, `cancel`, `register-io`, `update-io`) | no, use `wake-call` | yes | `event-loop-error` when they schedule |

- `close-event-loop` in a callback of the loop returns at once. No other callback
  runs, and `run` frees the loop when it returns. `(event-loop-closed-p loop)` is
  true from the start of the close.
- It does not wait for a `submit` thunk that is still running. The late result is
  dropped without a warning.
- An error in a callback is a warning and the loop goes on. Any other serious
  condition stops the loop, `run` signals it, and the loop can `run` again.

Conformance tests: `tests/conformance/close-stop.lisp`, `callbacks.lisp`, `submit.lisp`.

## When a default `run` returns

`run` with `:stop-when-idle t` (the default) returns on `stop` or when the loop
is idle. These are work (0.9.0,
[#54](https://github.com/egao1980/event-protocol/issues/54)):

- a deferred function, timer or IO handle that is not canceled;
- a queued `wake-call`;
- a `submit` task, until its thunk has finished and its callback has run. A
  thunk without a callback, or one that signals, counts until it is done.
  Work submitted from a callback counts too.

A `submit` thunk that never returns keeps a default `run` going, and so does an
`:executor` that drops a task it took. The way out is `stop`: it does not wait
for outstanding work, and a callback that comes later is kept for the next
`run`. With `:stop-when-idle nil` only `stop` or a close ends `run`.

`submit`'s default method does the counting; a backend asks
`(event-loop-work-pending-p loop)` in its idle check.
Conformance tests: `tests/conformance/idle.lisp`.

## When `wake-call` signals

`wake-call` signals `event-loop-error` when the loop is closed, and only when
the function was not queued (0.9.1,
[#56](https://github.com/egao1980/event-protocol/issues/56)). A normal return
means it was queued: it may have run by then, and the loop may even be closed.
A queued function that has not run when the loop is closed is dropped.
Conformance tests: `tests/conformance/wake-thread.lisp`.

## Adding backend C later

1. New repo `event-backend-<name>` depending on `event-protocol` (+ natives/overlays as needed).
2. Subclass `event-backend` and `event-loop`. Implement `make-event-loop`, `run`, `defer`, `sleep*`, `cancel`, `register-io`, `update-io`, and four hooks: `signal-event-loop` (wake the native loop from any thread), `break-event-loop` (leave it), `cancel-event-handles`, `release-event-loop`. `stop`, `wake`, `wake-call` and `close-event-loop` are inherited (`src/loop.lisp`, 0.11.0).
   - `run`: its body goes in `(with-event-loop-run (backend loop) …)`. The native wake callback calls `(run-wake-calls loop)`. User code runs through `(call-event-callback loop kind function …)`, so no condition unwinds through C.
   - A batch of callbacks stops at `(event-loop-closed-p loop)`. What schedules starts with `(check-event-loop-open loop)`.
   - `submit`: the default method is hop-back only (`:executor` a function of one thunk) and counts the task. The default hop-off runner is a backend choice, typically a per-loop [`cl-stack-executors`](https://github.com/egao1980/cl-stack-executors) thread pool made inside `(with-open-event-loop (loop) …)`. Do not put a pool in this repo; do not specialize libuv onto `uv_queue_work` for blocking I/O.
3. Test system sets `event-protocol/conformance:*test-backend-maker*` to a zero-arg thunk that returns a fresh backend, then `(asdf:test-system …)` / `rove:run` of `event-protocol/conformance`.
4. CI: pull `event-protocol` from `ghcr.io/egao1980/cl-systems` via cl-repo (OCI includes `event-protocol/conformance`). Install natives / overlays, run conformance. Optional OCI publish via cl-repository reusable workflow (`native-<os>-<arch>` artifacts; nested `lib/` + `grovel/` when shipping `cffi-grovel-output`).
5. Document the system in the cl-stack event brief; do **not** add a plugin registry.

## CI

CI: canned [`cl-repository`](https://github.com/egao1980/cl-repository) (`test-system.yml` / `setup-client` + `ci`). Deps from `ghcr.io/egao1980/cl-systems`. Backend CI lives in the backend repos.

Tracking: [cl-stack#15](https://github.com/egao1980/cl-stack/issues/15) · [#2](https://github.com/egao1980/cl-stack/issues/2) · [#18](https://github.com/egao1980/cl-stack/issues/18).

## Publish

Owning-repo canned [`publish-source.yml`](https://github.com/egao1980/cl-repository/blob/main/.github/workflows/publish-source.yml):

```bash
gh workflow run publish-checkout.yml -R egao1980/event-protocol
```

