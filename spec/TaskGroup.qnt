module TaskGroup {
  const maxChildren: int
  type GroupState = Running | Canceling | Done
  type Child = Queued | Started | Settled | Failed | Canceled
  type Tick = Start | Abort
  type Outcome = Undecided | Resolved | RejectedErrors | RejectedReason
  var group: GroupState
  var body: bool
  var children: (int -> Child)
  var queue: List[Tick]
  var outcome: Outcome
  pure def isPending(c: Child): bool = ((c == Queued) or (c == Started))
  pure def anyIn(cs: (int -> Child), c: Child): bool = cs.keys().exists((i => (cs.get(i) == c)))
  pure def anyPending(cs: (int -> Child)): bool = cs.keys().exists((i => isPending(cs.get(i))))
  pure def cancelPending(cs: (int -> Child)): (int -> Child) = cs.keys().mapBy((i => (if (isPending(cs.get(i))) Canceled else cs.get(i))))
  pure def startQueued(cs: (int -> Child)): (int -> Child) = cs.keys().mapBy((i => (if ((cs.get(i) == Queued)) Started else cs.get(i))))
  pure def finalOutcome(cs: (int -> Child), canceled: bool): Outcome = (if (anyIn(cs, Failed)) RejectedErrors else (if (canceled) RejectedReason else Resolved))
  pure def hasTick(q: List[Tick], k: Tick): bool = (q.select((x => (x == k))).length() > 0)
  action init = all {
    group' = Running,
    body' = true,
    children' = Map(),
    queue' = [],
    outcome' = Undecided,
  }
  action spawn = all {
    (group == Running),
    (children.keys().size() < maxChildren),
    {
      val n = (children.keys().size() + 1)
      all {
        children' = children.keys().union(Set(n)).mapBy((i => (if ((i == n)) Queued else children.get(i)))),
        queue' = (if (hasTick(queue, Start)) queue else queue.append(Start)),
      }
    },
    group' = group,
    body' = body,
    outcome' = outcome,
  }
  action endBody = all {
    body,
    if (anyPending(children)) all {
      body' = false,
      outcome' = outcome,
      group' = group,
      queue' = queue,
    } else all {
      body' = false,
      group' = Done,
      queue' = [],
      outcome' = finalOutcome(children, (group == Canceling)),
    },
    children' = children,
  }
  action failBody = all {
    body,
    body' = false,
    group' = Done,
    queue' = [],
    children' = cancelPending(children),
    outcome' = RejectedErrors,
  }
  action nextTick = all {
    not(body),
    (queue.length() > 0),
    if ((queue.head() == Start)) all {
      children' = startQueued(children),
      queue' = queue.tail(),
      outcome' = outcome,
      group' = group,
    } else all {
      children' = cancelPending(children),
      group' = Done,
      queue' = [],
      outcome' = RejectedErrors,
    },
    body' = body,
  }
  action settleChild(i: int): bool = all {
    i.in(children.keys()),
    (children.get(i) == Started),
    {
      val cs = children.set(i, Settled)
      if (anyPending(cs)) all {
        children' = cs,
        outcome' = outcome,
        group' = group,
        queue' = queue,
      } else all {
        children' = cs,
        group' = Done,
        queue' = [],
        outcome' = finalOutcome(cs, false),
      }
    },
    body' = body,
  }
  action failChild(i: int): bool = all {
    i.in(children.keys()),
    (children.get(i) == Started),
    {
      val cs = children.set(i, Failed)
      if (anyPending(cs)) all {
        children' = cs,
        queue' = (if (hasTick(queue, Abort)) queue else queue.append(Abort)),
        outcome' = outcome,
        group' = group,
      } else all {
        children' = cs,
        group' = Done,
        queue' = [],
        outcome' = RejectedErrors,
      }
    },
    body' = body,
  }
  action cancelChild(i: int): bool = all {
    i.in(children.keys()),
    isPending(children.get(i)),
    {
      val cs = children.set(i, Canceled)
      if ((body or anyPending(cs))) all {
        children' = cs,
        outcome' = outcome,
        group' = group,
        queue' = queue,
      } else all {
        children' = cs,
        group' = Done,
        queue' = [],
        outcome' = finalOutcome(cs, false),
      }
    },
    body' = body,
  }
  action cancelGroup = all {
    (group == Running),
    {
      val cs = cancelPending(children)
      if (body) all {
        children' = cs,
        group' = Canceling,
        outcome' = outcome,
        queue' = queue,
      } else all {
        children' = cs,
        group' = Done,
        queue' = [],
        outcome' = finalOutcome(cs, true),
      }
    },
    body' = body,
  }
  val doneHasNoPendingChild = (group == Done).implies(not(anyPending(children)))
  val doneIffDecided = (group == Done).iff((outcome != Undecided))
  val failureEndsTheGroup = anyIn(children, Failed).implies(((group == Done) or hasTick(queue, Abort)))
  val resolvedHasNoFailure = (outcome == Resolved).implies(not(anyIn(children, Failed)))
  val cancelingHasNoPendingChild = (group == Canceling).implies((body and not(anyPending(children))))
  val childrenWaitForTheBody = body.implies(children.keys().forall((i => ((children.get(i) == Queued) or (children.get(i) == Canceled)))))
  val queuedChildWillStart = anyIn(children, Queued).implies(hasTick(queue, Start))
  action step = any {
    spawn,
    endBody,
    failBody,
    nextTick,
    cancelGroup,
    {
      nondet i = 1.to(maxChildren).oneOf()
      any {
        settleChild(i),
        failChild(i),
        cancelChild(i),
      }
    },
  }
}

module TaskGroupTest {
  import TaskGroup(maxChildren = 3).*
}
