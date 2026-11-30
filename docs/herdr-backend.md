# Herdr runtime backend

Herdr is an experimental agent-native terminal backend with native per-pane agent state and push events.
Squad requires Herdr protocol 14 or newer; broad backend verification covers versions 0.7.1, 0.7.3, 0.7.4, 0.7.5, and 0.8.0, while protocol-16 features remain gated by availability.
Default-on presentation spaces have a higher floor of Herdr 0.8.0 for the reason given under [Presentation spaces](#presentation-spaces).
Herdr provides the terminal session while FOB continues to provide task worktrees.
[`configuration.md`](configuration.md#runtime-backend-configbackend--squad_backend) owns shared backend selection and metadata semantics.

## Setup

Pick Herdr when you want native busy, idle, and blocked state and accept the experimental limits below.

Prerequisites:

- Herdr protocol 14 or newer, installed from [herdr.dev](https://herdr.dev).
- `jq` for JSON responses.
- The universal harness and toolchain requirements in [`configuration.md`](configuration.md#toolchain).
- `python3` only for optional protocol-16 presentation-space ordering and native event subscription.

Herdr is dual-licensed AGPL-3.0-or-later or commercial.
Squad invokes its CLI as a separate process.

Select Herdr with local `config/backend` containing `herdr`, `SQUAD_BACKEND=herdr` for one launch, or an explicit request to Squad.
A remote second-mate agent is the one case with no choice: it always runs on Herdr, and [`remote-XOs.md`](remote-XOs.md) owns that requirement and the readiness its host must meet.
It is also auto-detected when the primary runs natively under `HERDR_ENV=1` and is not inside tmux.
A tmux pane nested inside Herdr resolves to tmux because the innermost multiplexer wins.
An auto-detected Herdr spawn prints an opt-out notice.

Spawn stops before creating a Herdr container or acquiring a task worktree when `herdr`, `jq`, or the protocol floor is unavailable.
No separate first-run provisioning is required.

The required CI lane installs Herdr from its pinned release and fob from the vendored source via `bin/sq-install-herdr.sh` and `bin/sq-install-fob.sh`.
Those script headers own their exact install contracts (release assets, checksums, download bounds, build prerequisites, and post-install gates).
Real harness credential tests remain opt-in rather than part of default CI.

## Watching and task containers

The ordinary topology puts one task tab per endpoint in the exact workspace of the Squad or XO that launches it.
When the launcher has no Herdr workspace to inherit, the adapter maintains one durable base-labeled workspace instead.
The primary base label is `Squad`.
An XO base label is `xo-<XO-id>`, derived from its validated `.sq-xo-home` marker.
An XO launched by the primary receives a narrowly scoped base override during container creation.

Attach to the selected named Herdr session and switch to the relevant base workspace to watch its task tabs.
Routine supervision uses `bin/sq-peek.sh <id>` and `SQUAD_BASE=<home> bin/sq-send.sh <id> '<text>'` without attaching.

Workspace and tab creation use `--no-focus`.
The first workspace in a completely empty Herdr session must become focused because no prior target exists, but later task creation does not intentionally steal focus.

Herdr does not enforce workspace or tab label uniqueness, so a label can never decide where a worker goes.
Herdr 0.7.5 exports `HERDR_ENV`, `HERDR_PANE_ID`, `HERDR_SESSION`, `HERDR_SOCKET_PATH`, `HERDR_TAB_ID`, and `HERDR_WORKSPACE_ID` into every process it manages a pane for, and a Squad or XO agent's own commands inherit them.
Older injection shapes are unverified, so a claimed launcher pane without the injected socket identity cannot be trusted.
With presentation spaces disabled, an operator or recon is created in the exact workspace that identity currently resolves to, read live from Herdr rather than from the injected snapshot, so the worker always appears beside the agent that launched it.
Duplicate labels elsewhere in the session are irrelevant, and the globally focused workspace is never the target.
A `--xo` launch is the deliberate exception: it stands up that XO base's own workspace instead of joining the launcher's.

A claimed parent identity that cannot be resolved exactly stops the spawn before any worker endpoint exists, rather than falling back to a label search.
That covers a missing or unusable socket identity, a closed or unreadable launcher pane, a pane and tab that disagree about their workspace, a workspace missing from the session, and a pane belonging to another named session or Herdr server.

Squad running outside Herdr entirely has no launcher workspace to inherit, so its workers use this base's own labeled workspace, created on first use.
That path needs the base label to identify exactly one workspace: two workspaces sharing it are an unresolvable placement and refuse rather than adopting either.
Avoid naming a personal workspace `Squad` or `xo-<id>` for that reason, and because the adapter cannot distinguish that label collision from its own container.
An older XO workspace using `Squad-<id>` is not migrated automatically; rename it manually before expecting new tasks or recovery to use it.
Recovery and list-live still scan the first workspace matching the base label, because they address panes they already recorded rather than choosing where new work goes.

Existing task operations use recorded endpoint ids and do not move a live task when labels change.
The per-base workspace is reused while it has task tabs.
Closing its last tab can remove the workspace, and the next spawn recreates it.

## Presentation spaces

Each new operator or recon is placed in a disposable one-task workspace by default, on Herdr 0.8.0 and newer.
A base opts out by writing `off` into local gitignored `config/herdr-presentation-spaces`, and forces the projection on by writing `on`.
An absent file leaves the choice to the version floor below, an empty file and the value `on` are both a deliberate opt-in, values are compared with whitespace stripped and case ignored, and an unrecognized value warns and follows the unconfigured default rather than failing a spawn over a purely visual setting.
The empty file is the historical presence-based opt-in form, so every base that had already enabled the projection stays enabled with no migration step, and no previously enabled base can be turned off by the default or by the floor.
A base that never created the file gains the projection at its next Herdr spawn on a supported release; that flip is deliberate, and it reaches only the Herdr backend because no other runtime backend has a projection path.

Projecting each task into its own workspace makes every task cleanup a workspace-emptying removal, which is the only removal shape Herdr's pre-0.8.0 focus defect touches, and the focus-safe removal plan below can only avoid it while the closing pane's shell can be proved lone, childless, and idle.
A persistent child of that shell - a `gitstatusd`, a `zsh-async` worker, or `direnv` - fails that proof permanently and forces the plain explicit close, which on those releases moves the active workspace for roughly a seventh of a second before the restore backstop pulls it back, once per task cleanup.
An unconfigured base is therefore projected only on a release at or above the 0.8.0 floor, where every workspace-removal primitive preserves focus and that proof stops being load-bearing.
Below the floor an unconfigured base uses the ordinary flat per-base layout instead and warns once per base per detected release, naming the running release and the upgrade that restores the projection.
That one-warning-per-release record is a `state/.herdr-presentation-floor-<release>` marker; deleting it only makes the same warning appear again, and an upgrade or downgrade re-announces itself because the release is part of the key.
The floor reads both the installed client's protocol and version and the selected named session's server signals while that server is running, requires both applicable releases to pass, and uses only the client when status positively reports no running server because that client will start it.
The unconfigured default is rechecked after the server is started or adopted and before any presentation journal or workspace is created, while an unreadable server state or release is treated as unsupported rather than guessed at.
An explicit `on` is honored below the floor, so a base that deliberately opted in is never silently downgraded; it accepts that documented focus move, and the exact prior-tab restore stays its backstop.
The floor has a single owner, the spawn-time gate, so cleanup for a projection that already exists always runs and never strands a workspace, whatever release the base is on now.
Upgrading Herdr to 0.8.0 or newer is the fix; writing `off` is the immediate mitigation for a base that cannot upgrade yet.
The setting is inherited into XO bases through the normal configuration-convergence owner, and the default needs no special convergence: the primary's absent file and the XO's absent file both mean the same unconfigured default, so leaving it converges an XO to that same default rather than turning it off, and only an explicit primary `off` propagates the opt-out.
An XO agent itself always stays in its ordinary parent workspace; only children launched by that base are eligible.
An unconverged opt-out keeps the default projection in that base until convergence.

Presentation is a best-effort visual projection, never task ownership or lifecycle authority.
Only a fresh task with neither metadata nor an existing presentation journal is eligible for projected creation.
Squad atomically publishes a three-field version 1 journal containing a random 128-bit base64url token before asking Herdr to create anything.
After the new workspace converges to one exact task endpoint beneath one exact parent workspace id, the journal advances to a version 2 binding that records the physical base, named session, endpoint, parent, and immutable expected labels.
Another parent with the same presentation label does not prevent publication or participate in restart reclaim.
The token is visible in the workspace title because Herdr exposes no verified hidden persistent field, but neither token, title, nor journal authorizes send, capture, task ownership, FOB return, or general recovery.

The owning parent is the launcher's own exact workspace, resolved from the same identity the flat path uses, and falls back to a unique base-label lookup only for a Squad outside Herdr.
Projected children are never collapsed back into that parent; it is the placement and ordering reference the projection is bound under.
The normal `sq-<id>` task tab is created in the exact new workspace returned by Herdr.
Only the exact seeded default tab returned by the same workspace-create response can be pruned.
Before and after create, prune, order, abort cleanup, and normal cleanup, Squad verifies exact workspace, tab, pane, and active-focus ids.
An ambiguous response grants no mutation or cleanup authority.

Protocol 16 exposes `workspace.move` over the named session socket but no CLI subcommand.
`bin/backends/herdr-workspace-move.py` sends only that whitelisted method and verifies the complete returned workspace order.
Projected children are placed in one contiguous block immediately after their owning base when the session layout, protocol, socket, `python3`, and machine-private per-session lock are all verifiable.
Existing legacy child labels may extend an already adjacent block read-only but are never renamed or migrated.
A foreign, ambiguous, detached, or manually interleaved child makes ordering skip with a warning rather than rewriting the layout.

Ordering failure never fails the task spawn.
Squad does not retry, adopt, reuse, close, delete, or rename anything in response to an unavailable method, lock contention, ambiguous socket, lost response, failed move, or verification mismatch.
The worker remains on the ordinary flat or Herdr-current-order path.

Normal task metadata remains the sole endpoint authority after creation.
Cleanup closes only the exact recorded task pane and never calls `workspace close`.
Herdr 0.7.5's explicit close moves focus to a neighbor whenever it empties a non-focused workspace, while its pane-death removal preserves the focused workspace whenever the dying workspace sits behind it or the focused workspace is last; both behaviors are fixed in Herdr 0.8.0, and the exact rules live in the adapter header of `bin/backends/herdr.sh`.
Projected cleanup therefore runs under the same session lock, captures the exact active tab, refuses to delete the active tab, and treats a workspace-emptying close as a focus-safe removal: it verifies the close would empty the workspace, repositions the doomed workspace behind the focused one through the verified `workspace.move` transport when needed, proves the pane holds one lone idle shell, and ends that shell so Herdr removes the emptied workspace through its focus-preserving pane-death path.
The repositioning move-to-last preserves every surviving workspace's relative order, and removal is confirmed against the exact moved workspace rather than inferred from pane disappearance before an unconfirmed removal makes one verified attempt under the same session lock to roll the doomed workspace back to its exact original position.
If that rollback cannot restore the verified original order, cleanup warns loudly and leaves the retained records for inspection rather than retrying the shared-layout mutation.
The pane-death signals are pid-exact: the escalation re-reads the pane's process information and refuses unless the same shell pid still passes the strict bare-idle ownership proof, so an exited and reused pid is never signaled.
Any ambiguity, unsupported or failed move, or unproved shell falls back to the plain explicit close, and the exact prior-tab restore remains the backstop behind every close, so degraded behavior is never worse than the pre-mitigation sub-second restore.
Ordinary non-projected task removal serializes through the same session lock, applies the same focus-safe plan when its close would empty a non-focused workspace, keeps the legitimate plain close when the target is the active tab, and refuses an unlocked close if the lock cannot be acquired.
Task cleanup acquires that session lock before the task's isolated copy is returned, so a contended lock refuses up front while the copy, every durable record, and the endpoint are all intact for a plain rerun.
Forced XO cleanup recursively preflights every Herdr child endpoint and acquires every affected named-session lock before mutating any child, then retains each child's durable identity unless that exact pane returns structured not-found after its close.
Durable task records are erased only once the exact pane is confirmed gone through its structured presence: after every close path, only a structured not-found response counts as gone, while a present or unknown result retains every record with a visible, retryable error.
Missing or malformed endpoint identity and missing confirmation machinery are ambiguity, never proof of a gone pane, and refuse record removal the same way.
If lock, snapshot, pane identity, or restoration is ambiguous, cleanup warns and preserves the journal for manual inspection.

Recovery is deliberately conservative and presentation-only.
An existing journal suppresses another projected create.
Before any recovery mutation, Squad holds both the task spawn lock and the named-session presentation lock.
A same-identity version 2 binding may replace one exact agent-free restart husk in place only when the physical base, session, metadata endpoint, unique token match, workspace shape and labels, parent identity and placement, and non-target focus snapshot all agree.
The replacement tab and pane are created and verified before the old pane is rechecked and closed, then the journal advances atomically to the replacement endpoint before metadata publication.
The reclaim path never moves, closes, deletes, or renames a workspace and never touches a parent, sibling, commander, or foreign pane.
A failed replacement rolls back only the exact response-derived new pane when focus-safe verification permits it.
Version 1 journals, dead or missing panes, duplicate or absent tokens, renamed or detached spaces, cross-base mismatches, inconsistent endpoint bindings, active target tabs, and ambiguous identity or focus fall back flat without mutating the old projection when duplicate-agent risk is positively absent.
A live or unknown recorded or token-matched endpoint refuses duplicate launch.

Locked session start has one narrower cleanup for a restored projected child that is no longer current task state.
It runs only when the current base has at least one ordinary presentation journal and considers only that base; a primary never recursively sweeps an XO base.
Discovery starts from the exact current `└ <concise-task> · p:<22-character-token>` grammar, but a title or token alone is never mutation authority.
The title must contain exactly one token occurrence across the named-session snapshot and must equal the title derived from exactly one valid presentation journal in this base's own `state/`; a version 2 journal additionally must bind this exact physical base, named session, workspace, tab, and pane.
The task's ordinary metadata must be absent, and the candidate must have exactly one tab and exactly one pane.
Before cleanup, Squad acquires the existing task-id spawn lock and then the shared named-session presentation lock.
Inside both locks it takes one exact snapshot, requires one unambiguous non-target focus and the exact title, token, tab, and pane shape, positively confirms no registered agent, and reads Herdr's process information for the exact named-session pane.
The process proof requires one recognized idle shell as both the shell process and the sole foreground process-group member, an operating-system process-table row for that shell, no child process, and a sleeping or idle shell state.
The proof retries strict single samples for a bounded settle window because an idle interactive shell transiently hosts short-lived prompt helpers; a genuinely busy pane fails every sample.
Any foreground command, child process, active shell job, unknown shell, unreadable process table, missing field, or API error preserves the pane.
Squad immediately revalidates the same journal, metadata absence, workspace title and token uniqueness, one-tab and one-pane topology, exact pane relationship, absent agent, process proof, and non-target focus before calling the existing exact-pane focus-preserving close helper.
It closes only that pane, never a workspace.
The matching journal is retired only after the exact pane is positively confirmed gone; an unconfirmed close retains the journal, while a confirmed close may retire it even when focus restoration reported an error after the close.
A second run finds no matching title or journal and is a no-op.
A malformed or missing title or token, duplicate token, zero or multiple journal matches, cross-base version 2 binding, current metadata, registered or unknown agent, extra tab or pane, active target, busy lock, changed revalidation, unreadable check, or any error preserves the candidate and lets session startup continue with at most a concise warning.

Operational compromises:

- Grouping is best-effort; only an exact same-identity version 2 binding survives a Herdr restart in place.
- A failed journal publication or projected workspace create stops that spawn instead of falling back flat, so a Herdr create failure surfaces as a spawn failure in every Herdr base rather than only in bases that opted in; every earlier degradation on the fresh projected-create path (no session server, contended presentation lock, absent or ambiguous parent) still warns and continues flat.
- Recovery of an existing presentation journal deliberately refuses the spawn when the shared presentation lock is contended rather than falling back flat, and default-on makes that refusal reachable in any Herdr base.
- Existing layouts are not force-renamed or rearranged.
- Missing or ambiguous restart bindings fall back to the ordinary base workspace while the old projection remains untouched.
- Crashes, lost responses, failed exact-pane cleanup, or human renames can leave quarantined spaces; session start removes only the exact base-local, uniquely journal-correlated, childless idle-shell shape above.
- Spaces have no cross-base cleanup path, and an XO child can clean up only from its exact base.
- Every stale-looking space outside that narrow startup proof still requires manual cleanup in Herdr's UI after human inspection.
- Regaining a dedicated space after degradation requires stopping the flat task, manually checking the stale projection, and clearing its journal before a genuinely fresh launch.
- The visible token is only a restart-stable correlator and never substitutes for the exact binding.

`tests/sq-backend-herdr-presentation-e2e.test.sh` covers multi-base ordering, concurrency, lock contention, legacy coexistence, focus preservation, exact same-identity restart replacement, ambiguous bindings and tokens, execution-state released-task refusal, and exact-pane cleanup through the guarded lab path.
`tests/sq-herdr-session-cleanup.test.sh` covers every discovery, ownership, topology, process, locking, revalidation, focus, retirement, and continue-on-error boundary.
`tests/sq-herdr-session-cleanup-e2e.test.sh` covers the restored-shell cleanup in a guarded non-default named lab.
`tests/sq-backend-herdr-focus-flash-e2e.test.sh` reproduces the raw explicit-close focus steal on the installed release and proves the focus-safe emptying-close plan removes a doomed workspace with no wrong-focus interval; [`verification/runtime-backends.md`](verification/runtime-backends.md#workspace-removal-focus-safety) owns the active versioned evidence.

## Default-tab prune safety

`herdr workspace create` seeds one default tab.
Squad prunes it only after a real task tab exists and only when the same create response supplied the seeded tab id.
An adopted workspace never supplies that id and can never enter the prune path, regardless of labels or tab count.
Immediately before close, Squad rechecks the exact tab, expected seed label, and native agent state.
A working seed pane is never closed.

This created-versus-adopted gate is a destructive safety boundary.
A prior label heuristic could adopt a commander-owned workspace named `Squad` and close its live seed-shaped tab.
The current structural gate removes label inference from cleanup authority.
`tests/sq-backend-herdr-prune-safety-e2e.test.sh` reproduces the collision in an isolated named session and proves the adopted pane remains untouched.

## Endpoint metadata

```text
backend=herdr
window=<session>:<pane-id>
herdr_session=<session>
herdr_workspace_id=<workspace-id>
herdr_tab_id=<tab-id>
herdr_pane_id=<pane-id>
```

A Herdr pane id contains a colon, so the adapter splits `window=` on the first colon only.
The recorded pane is the operational fast path.
Workspace and tab ids support verification and cleanup but are not inferred from mutable labels during normal operation.

## Current transport behavior

The adapter starts and polls a named server before workspace, tab, pane, or agent calls.
Every Herdr invocation goes through `fm_backend_herdr_cli`, which sets the environment and passes an explicit trailing `--session <name>`.
An environment variable alone is not reliable when another Herdr server is running.

For backend-routed ordinary steers, literal text and Enter are separate operations.
Spawn-time fixed commands may use Herdr's atomic run primitive.
Enter, Escape, and Ctrl-C are supported.
Slash and dollar-prefixed input uses the shared harness-aware settle before the first Enter so a completion popup cannot consume it.
Text is typed once; only Enter is retried.

On an idle or done native baseline, submit confirmation waits for `working` or `blocked` across a bounded polling window.
On an already active or unreadable baseline, it falls back to conservative composer clearance.
A fully unreadable target stops retrying and reports unknown.
The poll density bounds the residual possibility of an extremely fast complete turn; a missed transition can cause only a redundant Enter on an empty composer, never duplicate message text.

`pane read --lines N` can return empty output when N is below the viewport height.
The capture owner requests at least 200 lines from Herdr and trims locally to the caller's bound.
This generous floor is required for small composer and peek reads.

Herdr's native agent state can read idle while a harness waits on its own long foreground tool.
The shared crew-state path therefore accepts a native `busy` as evidence of activity but never a native `idle` as evidence that a worker has stopped; the task's own semantic busy state (`bin/sq-busy-lib.sh`) decides that.
A human-blocked permission dialog has no busy banner and still surfaces.

## Composer and injection safety

Herdr has no direct cursor-row primitive.
The adapter locates the bottom-most recognized bordered row, Claude `❯` row, Codex `›` row, or a Pi separator region admitted only when native identity is exactly Pi and state is idle, done, or blocked.
A working Pi, pending middle row, missing identity, incomplete separator pair, or over-tall candidate remains pending or unknown.

ANSI capture preserves de-emphasized placeholder style.
`bin/sq-composer-lib.sh` is the unit-wide owner that strips dim or faint runs and dark truecolor placeholders while retaining bright typed input.
If a future Herdr version strips ANSI style, ghost suggestions become pending rather than empty, which safely defers injection and eventually raises the wedge alarm.

A bare shell prompt is never an empty agent composer.
Away-mode injection proceeds only on an affirmative `empty` result, never on unknown.
This prevents a dead agent pane from receiving and possibly executing an escalation as shell input.

The current operational envelope starts with U+2063 and `SQUAD_OP: `.
The separate routed-request carrier uses `[sq-from-squad]` plus U+2063.
U+2063 survives Herdr terminal input as text, unlike the legacy ASCII control separator that could erase the visible routing label.
`bin/sq-operational-input.sh` owns current operational construction and parsing, and the AFK skill owns legacy away-input compatibility.
No Herdr-specific copy of that protocol exists.

## Restart and liveness behavior

Stopping and restarting a named Herdr server preserves workspace, tab, pane, and label ids, but the underlying harness processes and live agent registrations do not survive.
A restored same-labeled tab with a missing pane or no registered agent is a husk.
Create replaces only a confidently dead or no-agent husk, creates the replacement before closing the old tab, and refuses live or unknown states.
This prevents closing the workspace's last tab before a replacement exists.

The generic Herdr agent-liveness probe reuses the same classifier.
A structurally gone pane becomes `missing`, a restored agent-less shell becomes `dead`, a registered agent becomes `alive`, and an unexpected read becomes `unreadable`.
Unlike tmux process-name inspection, native registration can classify Pi without guessing from a generic interpreter name.

The session-start sweep uses this probe.
Mid-session XO liveness is not implemented because idle XOs are deliberately exempt from stale-pane escalation and need a separate periodic identity signal.

## Push events and polling fallback

Protocol 16 can subscribe to `pane.agent_status_changed` over one bounded Unix-socket reader.
`bin/sq-transition-lib.sh` owns the backend-neutral transition vocabulary and policy.
The Herdr adapter subscribes before reconciling current levels, buffers edges during reconciliation, and returns fresh blocked transitions for this base's panes.
The sentry maps the pane back to the task and skips XO endpoints and declared `paused:` waits.

The push path only shortens latency.
Polling runs every cycle and remains the permanent fallback when protocol 16, the event schema, Python, connection, subscription, or repeated reader execution is unavailable.
That fallback is never silent: `EVENT_CAP_FAIL_MAX` consecutive event-path failures (reader failures or failed capability probes on a confirmed path) publish the durable degradation record `state/.event-path-degraded` (backend, failure count, the reader's own reason, and when a live sentry last confirmed it), which `bin/sq-guard.sh` reports as a degraded supervision warning rather than an all-clear, while the splice retries on a bounded exponential backoff.
A verified recovery says RECOVERED and clears the record: a reader wait that returns a working result after a passed capability re-probe.
A re-probe that passes while degraded only re-arms the reader; if the reader then fails again, the backoff keeps widening rather than resetting.
A degradation that ends because the path no longer applies (the push-capable window set disappeared, or the backend:session key changed) says CLOSED with that reason and clears the record. A window set that disappears keeps the path's confirmation for its backend:session, so the returning window re-probes and a failure on that confirmed path still counts toward the threshold. A backend:session change does not discard the earlier key's confirmation either: the new key must pass its own probe, and the earlier key keeps its confirmation for when its window returns.
Only a path whose capability probe has passed for its backend:session key can be reported degraded; a probe that never passed for that key stays silent and poll-only, and is retried on the same bounded backoff (no probe inside the window) until it passes or the key changes.
A failed probe on a confirmed path counts toward the same threshold as a reader failure.
Confirmation is persisted per backend:session in `state/.event-path-confirmed` as a bounded set (the eight most recently confirmed keys, the oldest evicted first), so a sentry that restarts keeps it and a confirmed key whose probe or reader later fails still degrades visibly. A failed capability probe's degradation reason is that probe's own first stderr line (the herdr status, api schema or TUIOS catalog step that failed), so the record and guard line name the cause. When the push target moves to another backend:session while the degraded key still has push windows, that degradation is parked in `state/.event-path-parked` (a bounded set of keys) and the guard keeps reporting it DEGRADED; it resumes as the push target if that key becomes the first push window again, and closes loudly with CLOSED only once that key has no push windows left. A new sentry carries an inherited degradation forward: it keeps the record, says DEGRADED, and re-probes at once, so a path that is still down stays visible and a recovery says RECOVERED (`bin/sq-supervision-lib.sh` owns the record and confirmation contract, `bin/sq-sentry.sh` the retry).
The guard prints the degraded line whenever the sentry supervision verdict is healthy and the record is current, whether or not work is in flight, so an idle unit with a live sentry is never reported as all-clear; when the sentry is down, the sentry-down banner owns the report and the degraded line is suppressed.
An unusable event reader also writes its first stderr line (capped at 200 bytes) to the caller, so the recorded reason is the reader's own words rather than a generic label.
This supersedes the earlier fail-closed latch that disabled the fast path after consecutive failures with no record.
There is still one sentry process; the event reader is a bounded child of that sentry.

`tests/sq-backend-herdr-eventwait-smoke.test.sh`, `tests/sq-transition-lib.test.sh`, and `tests/sq-supervision-events.test.sh` cover capability, subscribe-then-reconcile ordering, dedupe, exemptions, polling fallback, and the reported-degraded-then-recovered contract.

## Away-mode supervisor support

The away daemon supports tmux, Herdr, and TUIOS supervisor panes, plus a native-only Orca primary whose Pi receiver publishes native readiness, selected from the runtime-issued terminal identity or an explicit override ([`orca-backend.md`](orca-backend.md#away-mode-supervision)).
It refuses Zellij and cmux as supervisor backends rather than applying the wrong transport.
For Herdr, target existence, native state, capture, composer state, and verified submit all route through the shared backend dispatcher and the explicit named-session CLI owner.
A TUIOS supervisor pane prefers the Pi-native follow-up handoff, and [`tuios-backend.md`](tuios-backend.md#away-mode-supervision) owns that fallback delivery contract.
The pane-independent max-defer alert is configured in [`wedge-alarm.md`](wedge-alarm.md).

Harnesses with native tracked background execution can run the daemon in their terminal.
Pi has no such mechanism.
`bin/sq-afk-launch.sh` therefore creates a dedicated unfocused Herdr workspace, runs the daemon there with an explicit supervisor target and backend, records the exact daemon pane, and closes only that pane on stop.
It never splits the commander's active tab and never uses shell `&`.
Recovery reconciles only the recorded exact id.

On stop, the daemon receives termination while `state/.afk` still exists so its final flush can run, the recorded terminal is closed, and the AFK flag is removed last.
A fresh entry clears stale transient escalation caches, while durable queue and task records remain authoritative.

## Destructive lab safety

Never use ambient `herdr server stop` for Squad verification.
An environment-only session selection can silently reach a different running server, and the ambient stop command has no explicit target.

`bin/sq-herdr-lab.sh` is the sole supported lifecycle helper for isolated verification.
It provisions only non-default names beginning with `sq-lab-`, appends an explicit `--session` to allowed task commands, refuses caller-supplied session flags and server/session lifecycle subcommands, and performs destructive stop/delete only through its guarded lifecycle actions.
Immediately before every destructive call it re-queries the named session and refuses empty, missing, literal `default`, or `default:true` identities.
Its before/after tripwire requires the live default-session snapshot to remain byte-identical.

The helper's header and `--help` own exact commands.
Tests use thin compatibility wrappers in `tests/herdr-test-safety.sh` and never duplicate the destructive policy.

## Active limits

- Herdr remains experimental.
- Presentation ordering needs protocol 16 and Python and is best-effort only.
- Mutable labels can collide; they are never placement or destructive authority.
- A Squad outside Herdr cannot resolve a launcher workspace, so a colliding base label refuses new spawns until the collision is cleared.
- Ghost and placeholder recognition depends on ANSI de-emphasis and fails safely to pending when unavailable.
- Mid-session XO liveness is not implemented.
- OpenCode 1.18.4 can accept Enter while busy without clearing the composer.
  The tmux backend has a busy-queue fallback, but Herdr still reports this case as submit pending and needs a separate adapter fix.
- Only tmux, Herdr, TUIOS, and a native-only Orca primary can host the away-mode supervisor terminal.
- Busy-expiry cannot be evaluated: the complete-viewport read is unverified, so a static busy claim logs a named limitation and never escalates from a tail ([architecture](architecture.md)).

## Regression entry points

```sh
tests/sq-backend-herdr.test.sh
tests/sq-backend-herdr-smoke.test.sh
tests/sq-backend-herdr-prune-safety-e2e.test.sh
tests/sq-backend-herdr-respawn-idem-e2e.test.sh
tests/sq-backend-herdr-workspace-per-home-e2e.test.sh
tests/sq-backend-herdr-launcher-workspace-e2e.test.sh
tests/sq-backend-herdr-presentation-e2e.test.sh
tests/sq-backend-herdr-eventwait-smoke.test.sh
tests/sq-herdr-session-cleanup.test.sh
tests/sq-herdr-session-cleanup-e2e.test.sh
tests/sq-afk-inject-herdr-e2e.test.sh
tests/sq-afk-pi-herdr-return-e2e.test.sh
```

Real Herdr tests use the named lab helper and default-session tripwire.
[`verification/runtime-backends.md`](verification/runtime-backends.md#herdr) records the active version, CLI, projection, event, and lifecycle evidence without task-specific chronology.
