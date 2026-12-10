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
- Backends against this checkout (`CL_SOURCE_REGISTRY`, resolved 0.6.0): event-backend-libuv `cl-repo test` 14/14 green;
  event-backend-libev green; event-backend-nio on ABCL (`cl-repo abcl`, `asdf:test-system`) green.

Open:
- event-backend-nio#8: non-ABCL branch does not compile on SBCL (pre-existing, unrelated).
