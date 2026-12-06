"""Gold outcomes for event-protocol task groups, from asyncio.TaskGroup.

Run from the repo root:
    uv run --no-project python tests/conformance/gold/gen_task_group_gold.py

Writes tests/conformance/gold/task-group-gold.sexp. Stdlib only. Each
scenario has a twin of the same name in tests/conformance/task-group.lisp.
Gold holds outcomes and sets of child names, never completion orders.
Child names: a child that returns is "completed", one that is cancelled is
"canceled". Errors are their messages; a nested group error is (:group ...).
"""

import asyncio
import sys
import warnings
from pathlib import Path

# A task canceled before its first step never awaits the coroutine it got
# (body-fails); that is the behaviour under test, not a mistake.
warnings.filterwarnings("ignore", "coroutine .* was never awaited")

OUT = Path(__file__).with_name("task-group-gold.sexp")
LONG = 1.0
SHORT = 0.01


class Boom(Exception):
    pass


def track(log, name, coro):
    async def run():
        try:
            value = await coro
        except asyncio.CancelledError:
            log["canceled"].add(name)
            raise
        log["completed"].add(name)
        return value

    return run()


async def sleep_then(seconds, value):
    await asyncio.sleep(seconds)
    return value


async def sleep_then_fail(seconds, message):
    await asyncio.sleep(seconds)
    raise Boom(message)


async def fail_now(message):
    raise Boom(message)


def errors_of(eg):
    out = []
    for e in eg.exceptions:
        if isinstance(e, BaseExceptionGroup):
            out.append([":group"] + errors_of(e))
        else:
            out.append(str(e))
    return out


def new_log():
    return {"completed": set(), "canceled": set()}


async def outcome(log, body):
    """Run BODY (an async fn of the log); return the scenario's plist."""
    result = {"outcome": ":ok", "errors": [], "results": None}
    try:
        result["results"] = await body(log)
    except BaseExceptionGroup as eg:
        result["outcome"] = ":group-error"
        result["errors"] = errors_of(eg)
    except TimeoutError:
        result["outcome"] = ":timeout"
    except asyncio.CancelledError:
        result["outcome"] = ":canceled"
    result["completed"] = sorted(log["completed"])
    result["canceled"] = sorted(log["canceled"])
    return result


async def group(log, specs):
    """A TaskGroup of (name, coroutine) specs; results in spawn order."""
    async with asyncio.TaskGroup() as tg:
        tasks = [tg.create_task(track(log, n, c)) for n, c in specs]
    return [t.result() for t in tasks]


async def scenario_all_ok():
    return await outcome(new_log(), lambda log: group(log, [
        ("a", sleep_then(SHORT, 1)),
        ("b", sleep_then(2 * SHORT, 2)),
        ("c", sleep_then(0, 3))]))


async def scenario_one_fails():
    return await outcome(new_log(), lambda log: group(log, [
        ("a", sleep_then_fail(SHORT, "boom-a")),
        ("b", sleep_then(LONG, 2)),
        ("c", sleep_then(0, 3))]))


async def scenario_two_fail_same_tick():
    return await outcome(new_log(), lambda log: group(log, [
        ("a", fail_now("boom-a")),
        ("b", fail_now("boom-b")),
        ("c", sleep_then(LONG, 3))]))


async def scenario_body_fails():
    async def body(log):
        async with asyncio.TaskGroup() as tg:
            tg.create_task(track(log, "a", sleep_then(LONG, 1)))
            raise Boom("boom-body")
    return await outcome(new_log(), body)


async def scenario_parent_cancel():
    log = new_log()
    task = asyncio.create_task(outcome(log, lambda log: group(log, [
        ("a", sleep_then(LONG, 1)),
        ("b", sleep_then(LONG, 2))])))
    await asyncio.sleep(SHORT)
    task.cancel()
    try:
        return await task
    except asyncio.CancelledError:
        return {"outcome": ":canceled", "errors": [], "results": None,
                "completed": sorted(log["completed"]),
                "canceled": sorted(log["canceled"])}


async def scenario_nested():
    async def inner(log):
        return await group(log, [
            ("y", sleep_then_fail(SHORT, "boom-y")),
            ("z", sleep_then(LONG, 2))])

    async def body(log):
        async with asyncio.TaskGroup() as tg:
            tg.create_task(track(log, "x", sleep_then(LONG, 1)))
            tg.create_task(inner(log))
    return await outcome(new_log(), body)


async def scenario_timeout():
    async def body(log):
        async with asyncio.timeout(10 * SHORT):
            return await group(log, [
                ("a", sleep_then(LONG, 1)),
                ("b", sleep_then(SHORT / 2, 2))])
    return await outcome(new_log(), body)


async def scenario_child_canceled_alone():
    async def body(log):
        async with asyncio.TaskGroup() as tg:
            a = tg.create_task(track(log, "a", sleep_then(LONG, 1)))
            b = tg.create_task(track(log, "b", sleep_then(3 * SHORT, 2)))
            await asyncio.sleep(SHORT)
            a.cancel()
        return [None if a.cancelled() else a.result(), b.result()]
    return await outcome(new_log(), body)


async def scenario_spawn_after_done():
    async with asyncio.TaskGroup() as tg:
        pass
    coro = sleep_then(0, 1)
    try:
        tg.create_task(coro)
        return {"spawn": ":ok"}
    except RuntimeError:
        coro.close()
        return {"spawn": ":error"}


async def scenario_spawn_while_canceling():
    seen = {}

    async def b(tg):
        try:
            await asyncio.sleep(LONG)
        except asyncio.CancelledError:
            coro = sleep_then(0, 1)
            try:
                tg.create_task(coro)
                seen["spawn"] = ":ok"
            except RuntimeError:
                coro.close()
                seen["spawn"] = ":error"
            raise

    try:
        async with asyncio.TaskGroup() as tg:
            tg.create_task(sleep_then_fail(SHORT, "boom-a"))
            tg.create_task(b(tg))
    except BaseExceptionGroup as eg:
        seen["errors"] = errors_of(eg)
    return seen


SCENARIOS = [
    ("all-ok", scenario_all_ok),
    ("one-fails", scenario_one_fails),
    ("two-fail-same-tick", scenario_two_fail_same_tick),
    ("body-fails", scenario_body_fails),
    ("parent-cancel", scenario_parent_cancel),
    ("nested", scenario_nested),
    ("timeout", scenario_timeout),
    ("child-canceled-alone", scenario_child_canceled_alone),
    ("spawn-after-done", scenario_spawn_after_done),
    ("spawn-while-canceling", scenario_spawn_while_canceling),
]


def sexp(v):
    if v is None:
        return "nil"
    if v is True:
        return "t"
    if v is False:
        return "nil"
    if isinstance(v, str):
        return v if v.startswith(":") else '"' + v + '"'
    if isinstance(v, (int, float)):
        return repr(v)
    if isinstance(v, (list, tuple)):
        return "(" + " ".join(sexp(x) for x in v) + ")"
    raise TypeError(v)


def plist(d):
    order = ["outcome", "results", "errors", "completed", "canceled", "spawn"]
    keys = [k for k in order if k in d]
    return "(" + " ".join(f":{k} {sexp(d[k])}" for k in keys) + ")"


def main():
    lines = [
        ";;; Generated by tests/conformance/gold/gen_task_group_gold.py",
        f";;; Python {sys.version.split()[0]} asyncio.TaskGroup. Do not edit.",
        "(",
    ]
    for name, fn in SCENARIOS:
        lines.append(f" (:{name} . {plist(asyncio.run(fn()))})")
    lines.append(")")
    OUT.write_text("\n".join(lines) + "\n")
    print(OUT.read_text())


if __name__ == "__main__":
    main()
