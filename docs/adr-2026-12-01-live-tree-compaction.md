# ADR 2026-12-01: compacting the live tree

Status: accepted, implemented in the commits that follow this one.

## Context

### The growth

A relist that adds or removes one entry rebuilds the folder's whole child
block: it appends a fresh block at the end of every column and marks the old
block `.removed` (`LiveTree.relist`, `NodeStore.reattach`). A folder that
disappears is flagged and its subtree is left where it is (`markVanished`,
`markRemoved`). Nothing ever takes a removed row back out of the store, so the
store's row count only grows.

In the owner's session of 2026-11-21/22 the live tree went from 15.5 M to
111.5 M nodes in 18 hours: about 96 M dead rows, roughly 5.3 M an hour, while
the live tree stayed near its starting size. The median flush outside the
hard-link resolve was 13 s. (Figures from the owner's `metrics.jsonl`, as reported
by the owner; not re-measured here.) A row costs 48 bytes of columns plus
its name bytes, and a relist appends names without interning, so 96 M dead rows
are several gigabytes held for nothing. Every pass that walks the columns front
to back — the hard-link candidate scan over `fileID`, `resumeScan`'s sweep for
`.notScanned`, the signature cache sized to `store.count` — pays for the dead
rows as well.

The README said "Memory grows slowly; a rescan compacts". At these rates that
understated it.

### The rule compaction must not break

A node id is an `Int32` index into the columns, and ids are held all over the
app: the tick list (`checked`, `ticksSetAside`), the map's selection,
navigation history, expanded rows and row-cap pages, the report rows
(`largeFiles`, `duplicates`, `folderMatches`, `matchGroups`), the keys of
`openMatches`, `verifications` and `verifyPrints` (a hash of the match's node
ids), space suggestions, the files table, search results, `pendingTrash`, the
review sheet's groups and plan, `InodeSet` keepers, the signature cache
(arrays sized to `store.count`), the layout caches (`info: [Int32: CellInfo]`),
the views' `hovered` node that their context menu acts on, and async work in
flight (report and suggestion loads, verifications, layouts, `resumeScan`).

The deletion path rests on one promise: **a node id never becomes a different
file.** A relist keeps it by appending rather than overwriting; a rescan keeps
it by clearing every holder (`AppModel.adopt`, `newScan`). `performTrash`
builds the URL from the store at the moment of the click, and the comment on
`NodeStore.superseded` explains why a tick follows an unchanged file to its new
row and never onto different bytes. Any reclaiming of rows must keep this true
for every holder above, including work that started before the reclaim and
finishes after it.

## Options

1. **Slot reuse with generation counters.** Keep a free list of dead rows and
   put new rows into them; every holder stores `(id, generation)` and every
   read checks the generation.
2. **Compaction with an exact old→new remap applied to every holder.** Build a
   copy of the live rows off the main thread, then in one short main-thread
   step swap it in and rewrite every held id through the remap (or drop it when
   its node is gone). Work in flight is cancelled or guarded so it cannot
   apply an old-numbered result.
3. **Compaction as a silent re-adopt.** Build the compacted copy as a new
   `LiveTree`, adopt it the way a rescan is adopted, and carry state over by
   path rather than by id. Work in flight keeps the old tree object and is
   discarded by the existing `tree === live` style checks.
4. **Periodic rescans.** Re-walk the disk on a timer or a threshold and adopt
   the result.
5. **Grow less at the source.** Flag a deleted entry in place instead of
   rebuilding the block; leave slack after each rebuilt block so additions
   land in place. Lowers the rate; renames, replacements and additions past the
   slack still append.
6. **Status quo.** Leave it to the user to rescan.

### Axes

| | Safety on the deletion path | Size of change | Main-thread pause | Memory peak during the operation | What the user loses |
|---|---|---|---|---|---|
| 1 Slot reuse + generations | An id of the old generation must be checked on *every* read, in every module; one missed check reads another file's row. Same-size blocks are rare, so reuse needs a block allocator | Every holder's type changes from `Int32` to a handle; every store read gains a check | None | None | Nothing |
| 2 Remap in place | Holders are rewritten in one main-actor turn, so no reader on the main thread ever sees an old id with the new store; off-main work is cancelled and range-guarded | New core code in `NodeStore`/`LiveTree`; a `remap` per module that holds ids (about 8 files) | The swap plus the remap of held ids, proportional to what is held, not to the tree | Old store + new store + a 4-byte remap per old row | Nothing that still exists; ids of nodes already gone are dropped, which is what the next reload would do anyway |
| 3 Re-adopt by path | Safe for in-flight work (old object stays consistent); a path lookup per held id. Ambiguity where a path now names a replaced file must be handled per holder | Same per-holder code as 2, plus moving the watcher, pending events, hold-offs, unresolved inodes and stats to a new object | Path lookups for every held id on main | Old store held until the slowest in-flight task ends — minutes for a copy pass | Same as 2 if paths resolve; anything mid-flight is restarted |
| 4 Periodic rescan | Every holder is cleared, as `newScan` does today | Small | None on main, but minutes of disk walk and CPU | Two full trees | Ticks, selection, open matches, verdicts, undo — everything a rescan drops |
| 5 Grow less | Unchanged rule | Small to moderate | None | None | Nothing |
| 6 Status quo | Unchanged | None | None | Unbounded growth | Memory, and flush time that grows with the store |

On the deletion-path axis, 1 is the riskiest (a missed generation check is a
wrong file) and 4 the simplest (clear everything). On size of change, 4 and 5
are smallest. On what the user loses, 1, 2, 3 and 5 lose nothing and 4 loses
the most. Option 5 does not bound the growth on its own; it is compatible with
any of the others.

## Decision

Option 2, with three refinements.

**Order-preserving.** The compacted copy keeps every live row in its old
relative order: new id = rank among live rows. A child block was a contiguous
run, and its live members stay contiguous; any list sorted by id, or by a
traversal through child runs, comes out in the same order after the compaction
as before. That matters for one holder in particular: a match is keyed by a
hash of its node ids *in order* (`matchKey`). With order preserved, the key a
reload computes for a match after compaction equals the key obtained by
remapping the old one, so open matches and verdicts carry over.

**Superseded rows follow their successor.** A removed row that a relist
recorded as "came back unchanged" (`NodeStore.supersede`) maps to its
successor's new id, exactly what `store.current(_:)` already did for it.
Every other dead row maps to nothing. The compacted store starts with an empty
supersede table.

**The tree's epoch.** Each compaction increments `NodeStore.epoch` (and
`LiveTree.epoch`) and the tree's `changeCount`, so revision-keyed caches
(signatures, layouts) are invalidated, and a value captured before can be told
from one captured after.

### How it runs

1. **Trigger.** `LiveTree` counts dead rows exactly as they die (a relisted
   block's old rows, a reattached folder's old row, a vanished or trashed
   subtree, a resumed folder's old contents). After each flush, when
   `dead ≥ max(1,000,000, live / 2)` it calls `onCompactionDue`.
   - *Ratio ½*: the store is never more than 1.5 × the live tree plus the
     floor, and a pass that copies `live` rows reclaims at least `live / 2`, so
     the copying costs at most two row copies per row reclaimed, amortised.
     At the owner's measured rate (5.3 M dead rows an hour, 15.5 M live) that
     is a compaction about every 1.5 hours.
   - *Floor 1 M*: below about 50–70 MB of dead rows the memory is not worth a
     pause and a remap of everything held; a small tree with a busy folder
     would otherwise compact every few minutes.
2. **Prepare (off main, on the tree's apply queue).** Under the lock, take a
   copy-on-write snapshot of the columns (O(1)); release the lock; mark live
   rows by walking child runs from the root; assign ranks; copy live rows into
   a fresh store with names re-interned; build the remap. Running on the apply
   queue means no flush runs meanwhile; after preparing, flushes are *held*
   (events accumulate in `pending`, keyed by path, nothing is lost) until the
   app commits or discards.
3. **Commit (main thread, short).** `tryCommit` takes the lock with
   `NSRecursiveLock.try()` so the main thread never waits behind a long report
   walk; busy → retry shortly. If the tree changed since the snapshot (a trash
   or an undo on the main thread), the prepared copy is discarded. Otherwise:
   swap the store, increment the epoch and `changeCount`, remap the `InodeSet`
   keepers, reset the dead count, release held flushes. The old store is
   released on a background queue, so freeing gigabytes is not on the main
   thread.
4. **Remap (main thread, same turn).** `AppModel.applyCompaction` rewrites or
   drops every holder listed above, cancels every async load in flight (so its
   result is never applied), clears the layout caches and the views' hovered
   node, and rebuilds the map. Cancelled loads are re-run by the ordinary live
   refresh.

### Gates

The app does not start or commit a compaction while any of these is true; it
is asked again after the next flush.

| State | Why it gates |
|---|---|
| Review sheet open (`reviewing != nil`) | The sheet's groups and plan are what the user is approving; they are not rewritten under them |
| Single-item trash confirmation open (`pendingTrash != nil`) | Same, for one item |
| Sync running (`compare.syncRunning`) | Writes to the disk while it runs |
| Content verification running (any running `verifications` entry) | A verdict is about the files it read; keeping the run whole is simpler than carrying it over |
| Scan or resume running | A resume holds node ids across lock releases; `LiveTree` also refuses the commit itself while one runs |
| A menu is open, or closed less than a second ago | A context menu's action captured a node id when it was built; it fires after tracking ends |

As defence in depth, if a compaction is ever applied while one of these is
open (the tests force one), the review sheet and the trash confirmation are
closed and their ticks remapped, running verifications are cancelled and their
rows return to unchecked, and the trash path refuses: `PendingTrash` and the
review plan carry the epoch they were made in, and `performTrash` also checks
that each target's path is still the path that was approved.

### Observability

`metrics.jsonl` gets `live.compact` (rows before and after, dead rows, prepare
and commit milliseconds, outcome: committed / stale / discarded) and
`app.compact` (remap milliseconds, ticks kept and dropped). Counts and
durations only; a test checks that no field is text.

## Failure modes of the choice

- **A holder missed.** An id nobody remapped now names another file. Mitigated
  by the enumeration above, by the trash path's epoch and path checks, and by
  tests that tick, select, open and verify across a compaction and check the
  paths. A holder added later without a remap is the residual risk; the remap
  is in one place (`AppModel.applyCompaction`) so a review can see it.
- **Starvation.** On a disk that never goes quiet, or with gates always open,
  a prepared copy is discarded after 20 s and flushes resume; the store keeps
  growing until a window opens. The flush hold is bounded by the same 20 s.
- **Memory peak.** During prepare: old store + new store + a 4-byte remap per
  old row + an intern table (temporary). With the threshold the old store is at
  most about 1.5 × live + floor, so the peak is about 2.5 × live rows plus
  names. At 15.5 M live that is on the order of 2 GB at the moment of
  compaction, against the unbounded growth it replaces.
- **Main-thread pause** is the swap plus the remap, proportional to what is
  held (ticks, rows, history), not to the tree. Measured figures are in the
  dmbench section of the commit that adds the measurement.
- **Work lost.** A report or suggestion walk in flight is cancelled and re-run;
  on a whole disk the copies pass is minutes of CPU. The trigger is at most
  every hour or two at the measured rate, and a walk holds the tree lock, so a
  commit waits for it (step 3) rather than cancelling it mid-walk.
- **Undo stack** items keep their old node ids; nothing reads them after the
  trash (undo uses the original URL), so they are left as they are.

## Not chosen, and when to reopen

- Option 5 (grow less) is worth doing on top: it would make compactions rarer.
  Reopen when compaction frequency or its pause shows up in `metrics.jsonl`.
- Option 1 would remove the pause entirely. Reopen if the remap pause on a
  real session is long enough to be seen.

## Measurements (added after implementation)

**Provisional.** Taken on 2026-12-01 on an Apple M1 Max (10 cores) with a load
average near 100 from other work, at commit `5b55844`. Rates and times below
depend on that load; the row counts depend much less on it.

Setup: `dmbench fixture tmp/fixture 200 500` (200 folders of 500 files of
100 bytes, 100,202 nodes). Each run is `dmbench live <fixture> 60 --churn`,
with `--compact=50000` for the "after" runs, run with `DISKMAP_METRICS=0` so
nothing is written to the metrics file. The churn adds a file to a random
folder every 10 ms and removes the oldest one once a folder has more than five,
so every change rebuilds a 500-entry block. Runs were interleaved: before,
after, before, after. Leftover churn files (at most five per folder) carry over
from one run to the next, so each run starts a few hundred nodes larger.

| Run | Changes made | Rows at start → end | Peak rows | Dead rows at end | Compactions | Prepare median (max) | Commit median (max) | Footprint at end / peak, over the scanned tree |
|---|---|---|---|---|---|---|---|---|
| before 1 | 1,472 | 100,667 → 457,250 | 457,250 | 356,117 | – | – | – | +26.5 MB / +29.1 MB |
| after 1 | 1,347 | 101,144 → 142,383 | 161,364 | 41,586 | 6 | 16.7 ms (128.0) | 0.59 ms (1.31) | +10.1 MB / +22.8 MB |
| before 2 | 1,055 | 101,246 → 310,513 | 310,513 | 209,026 | – | – | – | +20.7 MB / +20.9 MB |
| after 2 | 1,027 | 101,462 → 128,444 | 155,054 | 26,956 | 3 | 13.9 ms (124.7) | 0.90 ms (3.44) | +18.7 MB / +23.3 MB |

What this shows, within its scope:

- Without compaction the row count grew by 2.1–3.5 times in a minute and kept
  growing with the number of changes. With it, the peak stayed between 1.53 and
  1.60 times the live tree, which is the threshold (dead ≥ half the live tree)
  plus the rows one flush appends before the next check.
- "Commit" here is the tree's own swap (`tryCommit`), not the app's remap of
  the ids it holds; that part was exercised by the tests but not timed on a
  real session. `app.compact` in `metrics.jsonl` records it as `remapMs`.
- Footprint did not separate the two arms clearly at this size: tens of
  megabytes either way, with the allocator keeping freed memory. It is not
  evidence for or against the memory claim on a whole disk.
- Prepare time on a whole disk is not measured. It walks every row, so it is
  expected to grow with the row count; a figure for a 15–25 M-row store needs a
  run on such a tree.
