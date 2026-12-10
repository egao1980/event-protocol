# Ledger

## E1: promise gaps (0.6.0, 2026-12-10)

Plan: cl-workspace `docs/PYTHON-INTEROP-PLAN-2026-12-10.md`, phase E1.

Done:
- `make-promise` (`&key loop backend on-cancel token`) → `(values promise resolve reject)`; settle is thread-safe, first call wins (returns T).
- `wait-promise` (`promise &key timeout loop backend`): lock + condition variable; `await-timeout` on timeout.
- `cancel-promise` on a `make-promise` promise goes through the settle path; `on-cancel` once.
- `promise-state` → `:pending` / `:resolved` / `:rejected` (any Blackbird promise).
- `request-cancel-on-loop` (core, `event-protocol`): `request-cancel` through `wake-call`.
- `event-protocol/promises` depends on `bordeaux-threads` (bt2).
- README section "Promises settled from any thread (0.6.0)"; version 0.6.0.

Evidence:
- `cl-repo test` (SBCL 2.6.11, macOS arm64): all green, 4 runs. New file `tests/promises/make-promise-test.lisp`:
  `make-promise-first-settle-wins` (8 threads × 200 rounds), `wait-promise-wakes-every-waiter`,
  `wait-promise-resignals-rejection`, `wait-promise-timeout`,
  `cancel-promise-runs-on-cancel-once-and-wakes-waiters`, `on-cancel-dropped-after-resolve`,
  `resolve-rejects-a-promise-value`, `make-promise-without-loop-delivers-on-settling-thread`,
  `make-promise-loop-hop`, `make-promise-token-link`, `request-cancel-on-loop-from-another-thread`,
  `wait-promise-on-blackbird-promise`, `make-promise-stress` (2000 promises, 4 settlers + 1 waiter).
- ECL 26.5.5 local (`cl-repo ecl`, `asdf:test-system "event-protocol/promises"`): green after the test threads moved to BT v1.
- Backends against this checkout (`CL_SOURCE_REGISTRY`, resolved 0.6.0): event-backend-libuv `cl-repo test` 14/14 green;
  event-backend-libev green; event-backend-nio on ABCL (`cl-repo abcl`, `asdf:test-system`) green.

- PR #40 merged (4c89d03); CI run 48448261656 green (ubuntu, macos, windows, ecl); first run 48446866058 failed on ECL (bt2 thread wrapper, below).
- Publish run 48449209361 green; `cl-repo info event-protocol:0.6.0` shows version 0.6.0.

Open:
- bordeaux-threads 0.9.4: `bt2:make-thread` on ECL 26.5.5 signals "Attempted to recursively lock" in its own thread wrapper (repro: 200 × 8 threads of `(lambda () i)`, compiled). Tests use `bt:make-thread`; library uses only bt2 locks and condition variables. Upstream report not filed (needs the user's OK).
- event-backend-nio#8: non-ABCL branch does not compile on SBCL (pre-existing, unrelated).

## on-settled (0.7.0, 2026-12-10)

For python-backend-cffi P4: Python awaiting a Lisp promise must observe it
without blocking a thread per promise, from the asyncio thread.

Done:
- `(on-settled promise function &key loop backend)`: FUNCTION of (state result) once settled.
  `make-promise` promises: thread-safe; runs on the settling thread before Blackbird delivery,
  or at once when settled. Others: attached through `wake-call` on `:loop` (as `wait-promise`).
  An observer error is warned and dropped. `cancel-promise` goes through the same path.
- Tests in `tests/promises/make-promise-test.lisp`: settling-thread delivery (8 observers),
  already settled, cancel, warned error, 200-round add/settle race, plain promise via a hop loop.
- README row; version 0.7.0.
