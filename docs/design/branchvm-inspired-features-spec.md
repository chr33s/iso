# BranchVM-inspired features for isolate

**Status:** B1, B2 and B3 implemented; B4 spike record (§7), no-go for now.
Version 0.2.
**Date:** 2026-12-01
**Target:** `chr33s/iso`, `main` branch
**Reference:** "Sandboxes from Zero to One" (Hemant, X, status
`2127188624735457667`) describing BranchVM (`github.com/Heman10x-NGU/branchvm`)

BranchVM's source was not inspected: every BranchVM claim below comes from the
article. Supported behavior is documented in the user guides:
[`iso run --fanout`](../commands.md#fan-out-runs), [`iso fanout`](../commands.md#fanout),
[`run.fanout`](../configuration.md#run), [incremental push](../workspaces.md#incremental-push), and the
[cross-instance isolation rule](../trust-model.md#cross-instance-isolation).
This record keeps the decisions, the evidence and the open items.

## 1. Decision summary

BranchVM runs several coding agents against one prepared repository. Each
agent works in a copy-on-write Firecracker microVM restored from a golden
snapshot, behind a host proxy that injects the credentials, and the winning
branch returns as a Git patch. Most of that design already existed in
isolate. We borrowed the workflow and one threat-model lesson, not the
Linux-host mechanics.

| ID | Feature | Decision | Status |
|---|---|---|---|
| B1 | Fan-out runs: N disposable branches, one task, review, apply one | Implement first | Implemented (§3) |
| B2 | Cross-instance isolation invariant (no shared mutable host service) | Implement now | Implemented (§4) |
| B3 | Incremental `iso push` | Only if the §6 gate passes | Gate passed; implemented (§6) |
| B4 | Warm VM snapshot restore | Spike only | Spike record in §7: no-go for now |

**Rejected** (Linux-host specific, or weaker than what isolate already has):
cgroup v2 limits, since each VM already has hard memory and vCPU caps;
userfaultfd and fadvise paging; `MAP_PRIVATE` shared guest memory, which
Virtualization.framework does not offer; one network namespace per branch so
identical IPs can coexist; the Firecracker jailer.

## 2. Baseline and non-goals

### 2.1 What already existed

The implementation extends these facilities rather than duplicating them:

- **Copy-on-write disks:** `clonefile(2)` in
  `iso-sandbox/Sources/IsoSandboxCore/Layout.swift`, the APFS equivalent of
  BranchVM's XFS reflinks.
- **Golden images:** `iso setup`, then `iso commit` and `iso restore` for cold
  checkpoints.
- **Credentials kept out of the guest:** `iso-proxy` binds host loopback; each
  instance holds only a per-instance capability token. Upstreams are fixed by
  host configuration, so the guest cannot pick a target URL. This closes the
  SSRF class that BranchVM patched later.
- **Egress control:** `--egress none | filtered | open`, with `iso-egress`
  enforcing filtered mode.
- **Patch return:** staged pulls with tree validation, review, an exact
  `--stage-id`, named approval of execution-sensitive paths, and policy
  guards. This is stronger than `git apply --check`.
- **One-command, disposable sessions:** `iso run <agent> [--rm]` and
  `iso run-cleanup`.
- **Sibling instances:** each with its own disk, workspace copy and
  `10.231.N.0/24` subnet.
- **Host resource accounting:** VM leases in `~/.iso/run/leases`.
- **No VM snapshot feature** ([paravirtualized-coreai.md §11](paravirtualized-coreai.md)).

### 2.2 Non-goals

- Picking a winner automatically. Guest-reported results are advisory (§3.5).
- Interactive fan-out, meaning N attached terminals.
- Sharing memory pages between VMs.
- Any host mount, cache or service shared between branches (§4).

## 3. B1 — Fan-out runs (implemented)

### 3.1 Command surface

```
iso run <agent> --fanout N [--image NAME | --profile LIST]
        [--egress MODE] [--allow-host HOST]... [--prepare]
        [--check -- CMD...] [--dry-run] [--json] -- AGENT_ARGS...

iso fanout list
iso fanout status  <SESSION> [--json]
iso fanout logs    <SESSION> --branch K [--follow]
iso fanout review  <SESSION> [--stat] [--branch K]
iso fanout apply   <SESSION> --branch K --stage-id ID [--approve-sensitive PATH]...
iso fanout cleanup <SESSION> [--keep K]
```

Decisions made while implementing:

- `--fanout` is mutually exclusive with `--name`, `--rm` (always disposable)
  and `--ask` (no terminal to prompt on). N is in `2...run.fanout.max`;
  `run.fanout.max` defaults to 4 and accepts at most 16.
- **Headless mode** is declared by the adapter contract
  (`AgentAdapterContract.headless`), not inferred: Claude runs `claude -p`,
  Codex `codex exec` (the bypass flag after the subcommand), a definition
  with adapter `none` only with `launch.terminal: "never"`, and Antigravity
  declares none. A missing headless mode or an empty prompt is a usage error
  (exit 2) before any VM starts.
- **`--check -- CMD... -- AGENT_ARGS...`:** Swift Argument Parser takes one
  terminator, so `--check` is a flag and the tokens after the terminator are
  split at the next `--`. Both halves stay argv arrays.
- `--dry-run` prints the planned instance names, per-branch resources and the
  admission decision; `--json` emits `kind: "fanout_preview"`.
- The session id is 12 hex characters (`FanoutSessionID`), short enough to
  name instances `<project>-fo<SESSION>-b<K>` within the 64-character limit.

### 3.2 Resolution

1. One immutable host snapshot is captured with `iso push`'s input rules
   (`SharedWorkspaceInput` wraps `InputSnapshot`) under the session
   directory, and `CreationRequest.sharedInput` makes every branch's first
   boot send those bytes instead of capturing the directory again.
2. Admission runs before anything starts (§3.4).
3. Each branch is created by `RunWorkflow.createDisposable`, the one
   creation path `iso run --rm` also uses: `Instance.allocate`, a disposable
   marker, `startInstance` (own `clonefile` disk, subnet, SSH host-key pin,
   proxy token and egress process), then the sandbox record is marked
   disposable. Branches get no configured `forward_ports`, which sibling VMs
   cannot share. The workload session and invocation come from
   `RunWorkflow.workload`, shared with `iso run`. Branches boot in turn; a
   failure is recorded and audited, and the others continue.
4. Agents then run concurrently (`DispatchQueue.concurrentPerform`) through
   `InteractiveSSH.runCaptured`: no PTY, stdin `/dev/null`, the same
   readiness revalidation and supervision as an attached launch, and output
   to `FanoutLog` (owner-only, `O_EXCL`, 4 MiB cap, C0 controls and DEL
   replaced; readers neutralize again). The guest shell records its PID,
   which sshd makes a process-group leader, so a command whose ssh ended
   without an exit status (an interrupt, a lost readiness proof) is stopped
   in the guest with its whole group. A `b<K>-done` marker tells
   `logs --follow` the branch has finished.
5. After the agent, the `--check` command runs the same way; then each branch
   is staged through `WorkspaceTransfer.stage`, so each instance keeps its
   single selected stage.

### 3.3 State and lifecycle

`<stateRoot>/fanout/<SESSION>.json` (`FanoutSessionRecord`, written through
`StateStore`/`AtomicFile`) owns the branches. Each branch also has its own
`RunSessionRecord` and disposable marker, so the ownership proof that
`iso run-cleanup` applies to `--rm` applies unchanged to every branch.

```
pending → booting → running → exited(code) → checked(code) → staged(id) → applied(id)
        ↘ failed(reason: admission | boot | bootstrap | agent | stage | interrupted)
any     → destroyed
```

`FanoutBranchState.next` is the one transition table; `exited`/`checked`
may go straight to `staged` (no `--check`), review may restage, and
`failed(stage)` may be retried. `interrupted` and `apply` were added to the
proposed reasons so a signal or a partly written apply is not reported as
another failure, and `kept` records a branch `cleanup --keep` handed over.

- **Partial failure:** a branch failing never stops the others.
- **SIGINT, SIGTERM or SIGHUP:** agents and checks are stopped (ssh killed,
  then the recorded guest process group, every branch at once with one
  15 s-bounded ssh each; a pid file that is not a regular file is never
  read); instances are kept, and the
  session id and `iso fanout cleanup` are printed. A boot a signal cut short
  is recorded `interrupted`; a branch whose agent had finished stays
  `exited` for review.
- **Lost transport:** ssh's own failure status (255) is never recorded as
  an agent exit: the branch is `failed(agent)`, its guest command is
  stopped, and it is not staged.
- **Running session:** the `iso run --fanout` process holds a `flock` on
  `<SESSION>.active` for its life. Review, apply, cleanup and
  `iso run-cleanup` (by fan-out id, or by a branch's own run-session id)
  refuse the session while it is held, so they never race the run's
  record writes or destroy a running branch. `logs --follow` stops once it
  is released. Only running sessions' records are read for this check, so
  one unreadable record never blocks `run-cleanup` of another session.
- **`apply`:** the branch must be `staged(id)` with the exact id given; it
  calls `WorkspaceTransfer.applyStage`, the installer behind
  `iso pull --apply --stage-id`, under a per-session lock.
  `appliedBranch` is recorded before the installer writes anything and is
  cleared only when the failure began no apply attempt (no
  `ApplyAttemptRecord`, which the installer creates before its first
  write): a policy refusal, a declined confirmation, a lock or preflight
  error. A second branch is never applied over a partial first; a failure
  after the attempt began leaves the branch `failed(apply)`.
- **`cleanup`:** destroys each branch through `RunSessionStore.reconcile`
  and the shared `RunSessionStore.destroy`, recording `cleanup.observed`
  linked by the branch's session. A non-applied stage is discarded only
  after a dry-run reconcile passed every identity check. `--keep K`
  removes branch K's disposable marker, marks its sandbox record `kept` (an
  ordinary instance used by name that project affinity never adopts, since
  it shares the project directory) and records the branch `kept`, which
  later cleanups skip. The record and logs go
  once every branch is destroyed or kept. Cleanup decides on the typed
  `RunSessionStore.LeaveReason`, never on message text.
- **`iso run-cleanup --session <fan-out id>`:** stops leftover agents and
  reconciles each branch like a disposable run (a branch with a stage is
  kept); `--dry-run` also lists fan-out sessions.
- The command exits 1 when no branch produced a stage.

### 3.4 Resource admission

`FanoutAdmission` compares N × (`vm.mem_size_mib`, `vm.vcpu_count`,
`vm.template_size_gib` as clone headroom) with physical memory, active CPUs
and the data volume's free space, minus live leases (a lease counts only
while another process holds its `flock`, as iso-ci reads them) and minus
`run.fanout.reserve` (default 4096 MiB, 2 vCPUs, 20 GiB). Subtraction
saturates at zero. Any shortfall refuses the whole run with the numbers and
the largest N that fits; there is no partial admission. A host-wide
`<stateRoot>/fanout/admission.lock` is held from the capacity check until
every admitted branch has booted and holds its lease, so concurrent
fan-outs are admitted one at a time. The shared input snapshot is removed
once every branch has its copy. BranchVM's
20 × 1 GiB clones on a 6 GiB host is a unit test case (refused, largest
fit 6).

### 3.5 Review output and trust

`iso fanout review` stages branches not yet staged whose instance is running,
then prints per branch: state, agent and check exit codes, files added,
modified and type-changed (stages never delete), text line counts (counted
from each file's whole edit script, after the session lock is released;
a trailing `+` marks a lower bound when some changed file was binary, too
large or otherwise not counted), and
whether the stage withholds execution-sensitive entries. Every one of those
values comes from the guest: the header and a `*` on each column say so.
Selection and apply stay human actions, guarded by the staged-pull policy.

### 3.6 Audit

Each branch is an ordinary audited `run` invocation (`AuditInvocation`)
whose `invocation.requested` carries `fanout: {session_id, branch}` (absent,
not null, elsewhere), and whose environment names the branch's disposable
session. `iso audit --run ID` shows `Fan-out: session S, branch K`.

## 4. B2 — Cross-instance isolation invariant (implemented)

In OpenAI's July 2026 evaluations, as the article summarizes them, the VM and
container boundaries held, yet agents coordinated across sandboxes and reached
host infrastructure through one mutable shared service, a package-cache
proxy, used as a message board and as an SSRF pivot.

- The rule and the audit of current surfaces are in
  [trust-model.md](../trust-model.md#cross-instance-isolation). The
  `iso-egress` question is answered: one process per instance boot, with
  its own port, capability, readiness key and lease process.
- The stop-and-confirm lists in `AGENTS.md` and the trust model name "adds a
  host service, cache or path reachable from more than one instance."
- Fault: `iso-proxy` is excluded from `scripts/swift-host-fault-injection.py`
  (it has its own package and gate), so the cross-token fault lives in
  `scripts/test-swift-proxy-mutations.py`: "capability accepts another
  instance's token" replaces the HMAC check with a length check. It is killed
  by `anotherInstancesCapabilityIsRefused`, which holds two instances'
  proxies and tokens (run by hand: the test passes, and fails with the fault).

## 5. Shared requirements

- Every subprocess goes through `ProcessRunner`; guest commands are argv
  arrays rendered with `shellEscape`. `AGENT_ARGS` and `CMD` are never
  interpolated into a host shell.
- State writes go through `StateStore`/`AtomicFile`; logs are created
  `O_EXCL | O_NOFOLLOW`, mode 0600. Diagnostics go to stderr; stdout carries
  only the session id, review tables and `--json` documents.
- `run.fanout.max` and `run.fanout.reserve` are in `config.example.jsonc`,
  `ConfigTemplate` and `docs/configuration.md`; the CLI inventory fixture
  (`tests/fixtures/contracts/cli-inventory.json`) and the iso skill list the
  new surface.
- Host faults in `scripts/swift-host-fault-injection.py`:
  `fanout-admission-all-or-nothing`, `fanout-second-apply`,
  `fanout-apply-exact-stage`, `fanout-log-controls`,
  `fanout-headless-prompt`; the captured launch shares the
  `workload-launch-revalidate` site with every other launch. Incremental
  push: `push-guest-hashes-asked-only`, `push-skip-needs-host-record`,
  `push-skip-needs-guest-hash`, `push-first-is-full`,
  `push-hash-regular-files-only`. Review fixes:
  `fanout-running-refuses-mutation`,
  `fanout-branches-skip-configured-forwards`, `fanout-stop-numeric-pid`,
  `fanout-apply-refusal-returns-apply`, `fanout-stop-regular-pid-file`,
  `fanout-ssh-failure-not-exit`, `fanout-unrelated-record-blocks`,
  `fanout-kept-branch-affinity`, `fanout-follow-dead-run`,
  `fanout-admission-serialized`, `fanout-cleanup-proves-identity`,
  `push-hash-no-linked-parent`.

## 6. B3 — Incremental push (implemented after the gate)

Every `iso push` sent one tar of the whole selected snapshot. BranchVM keeps a
manifest of file hashes and sends only changes.

**Gate:** measure `iso push` on a representative large repository (50k files,
1 GiB). Proceed only if a one-file change takes more than 5 s end to end.

**Measurement (2026-12-01, this Mac, macOS 27.2, Apple Silicon; VM 4 vCPUs,
4096 MiB; vmnet; 50,000 random 21 KiB files, 1,073,678,535 bytes; debug
build).** A one-file change pushed in 26.8, 25.2 and 21.2 s, then 29.7,
25.8 and 39.3 s in a second run: **the gate passed**. Verbose logs of one
25.8 s push split it into ~3.5 s resolving the instance and the guest clean
check (`git status`), 11.2 s capturing the snapshot (copying and hashing
1 GiB), 6.9 s on the tar transfer, and 4.3 s on the tracked-deletion pass and
the guest's `git add -u` and commit.

**After the change** (same workload, one run): the first push, with no
record, 26.6 s; the next two one-file pushes 16.8 and 14.6 s, sending 101 of
50,100 entries (the changed file and the 100 directories) in 0.13 s instead
of 6.2 s, after ~2 s of guest hashing; `--full` in the same run 20.6 s. The
remaining time is snapshot capture (8–10 s) and guest Git (~7 s), which this
design does not change; a copy-on-write capture (`fclonefileat` from the
already-open source) and a cheaper guest bookkeeping step are the next
candidates and are not implemented.

**Implementation** (`Sources/IsoHost/Workspace/IncrementalPush.swift`,
`WorkspaceTransfer.pushSnapshot`; user guide:
[incremental push](../workspaces.md#incremental-push)):

- The snapshot builder now keeps each entry's kind, mode, size and the
  SHA-256 it already computed while copying.
- After a successful send the host records the manifest
  (`{path, kind, mode, size, digest}`, plus host root and guest path) in
  `<instance>/push-manifest.json`, owner-only, read with a 64 MiB bound. It
  is a separate file, not a `workspace.json` member as proposed: a 50k-entry
  manifest exceeds the 1 MiB control-file bound.
- Only regular files the record says were sent with the same mode, size and
  hash are candidates; their names go to the guest on stdin, which hashes
  only those that are regular files, not links, under no linked directory,
  with the expected executable bit, so a FIFO cannot stall it and a guest
  `chmod`, link swap or directory replaced by a link is undone (the extract
  replaces the link, so every file under it must be in that send). The guest gets 30 s plus 64 MiB/s of the candidates' bytes.
  Lines count only when well formed and naming a candidate; conflicting
  answers count as none. Names `sha256sum` would escape are never
  candidates.
- The host sends everything except verified candidates — new and changed
  files, files missing or different in the guest, every directory and link —
  as one tar stream named by a `./`-prefixed, NUL-separated list
  (`--null --no-recursion -T`).
- Deletions were left as they were (the tracked files the host deleted, with
  the existing `--force` conflict rules) rather than derived from the
  manifest, so an incremental push deletes exactly what a full one does.
- The first push, a push from another directory, an unreadable record and
  `--full` send everything.

**Trust argument:** the guest's hashes only remove names from the host's
own send list. A lying guest can at worst keep content it could have written
anyway. No host path, host command or host credential depends on them.

## 7. B4 — Warm snapshot restore (spike record)

**Goal:** restore a booted, bootstrapped and quiesced VM in well under a
second instead of cold-booting it. This only improves latency:
Virtualization.framework shares no memory between VMs, so it does not let
more branches fit on one host.

**Mechanism evaluated:** `VZVirtualMachine.saveMachineStateTo(url:)` and
`restoreMachineStateFrom(url:)` on the iso-sandbox Linux VM configuration.

| # | Question | Answer |
|---|---|---|
| 1 | Support in the pinned runtime and device set | Answered by inspection, not by a run. The pinned `apple/containerization` 0.54.0 (`baf212e5`) exposes `pause()`/`resume()` on `VirtualMachineInstance` and nothing that saves or restores state; its `VZVirtualMachine` is built privately in `VZVirtualMachineInstance.init` from `toVZ`, reachable only through a `VZInstanceExtension.didCreate` hook. The configuration it builds has a virtio entropy device, a virtio socket (vsock) device, a virtio console serial port, NAT or vmnet network devices, block devices and, for mounts, virtiofs. Whether that set passes `VZVirtualMachineConfiguration.validateSaveRestoreSupport()` is **open**: it needs a signed probe with the virtualization entitlement. vsock connections (iso-sandbox's control and exec channel) do not survive a save and must be re-established. |
| 2 | Duplicated identity | Every clone wakes with the image's SSH host keys, boot id, MAC and IP. isolate pins host keys per instance and binds readiness proofs to the boot id (`IsolationGate`, `FilteredHandoff`), so a restore needs a *restore epoch* that re-mints host keys, the boot id and network identity and re-runs readiness, before any proof is issued. Not designed. |
| 3 | Duplicated entropy | Hard blocker. Virtualization.framework exposes no VM generation ID to a Linux guest; without one, or a forced reseed before any key, nonce or token is generated, clones share kernel RNG state. Open. |
| 4 | Secrets in the memory image | A snapshot must be taken before any credential, capability token or workspace reaches the guest; isolate injects all three during first boot, so the only safe point is a fresh image boot with no provisioning. The file must be owner-only under the instance directory and deleted with it. |
| 5 | Quiescing | `sync` plus a checkpoint of each project service before saving; after restore, readiness must probe each service, never trust a saved flag. Both were real BranchVM bugs. Not designed. |
| 6 | Payoff | Not measured: the spike stops before a prototype because of 1 and 3. |

**Decision: no-go for now.** Revisit when the pinned runtime exposes save and
restore, a signed probe shows the device set validates, and the guest can be
forced to reseed (question 3). No user-facing flag ships from the spike.

## 8. Acceptance and evidence

| ID | Evidence | Status |
|---|---|---|
| B1 | Unit (`tests/swift/IsoHostTests/FanoutTests.swift`, `WorkloadHandoffTests.swift`, `LoaderTests.swift`): branch-state transitions and refusals, record round trips, admission arithmetic (including the 20 × 1 GiB case), lease parsing and lock probing, a second apply refused across a reload, a foreign session refused, instance naming, log sanitizing and cap, headless refusal and argv, the audit `fanout` member, the captured launch, `run.fanout` decoding. Contract: CLI inventory and `test-cli-surface.py`; the read contract adds `fanout list` and `fanout status` (text, `--json`, missing and malformed ids); the lifecycle, data-root, machine and audit contracts pass unchanged. The `fanout_preview` JSON carries host-dependent capacity, so its shape is checked by the integration phase rather than a fixture. Integration (macOS 27+): the `fanout` phase of `tests/integration-apple-sandbox.sh`. | Done. `--only iso,fanout` on this Mac (macOS 27.2, 2026-12-01): 205 passed, 0 failed, 2 skipped (secret store needs Touch ID; desktop needs a kernel). The fanout phase covers usage errors, dry run, admission refusal starting no VM, a three-branch run whose check fails on at least one branch, review, a wrong stage id and a second apply refused, apply, cleanup, SIGINT mid-run and `run-cleanup`; the iso phase adds incremental push on a real guest. |
| B2 | Trust-model text merged; `iso-egress` answered; the cross-token mutation killed. | Done |
| B3 | Gate measurement (§6). Unit and end-to-end tests through the fake ssh (`IncrementalPushTests.swift`): strict parsing, candidates, planning, a second push sending only what the guest lacks, an unreadable record, and a lying `sha256sum` that answers for unasked names and forged digests with no host-side effect (host tree, manifest and paths unchanged; everything re-sent). The delete-conflict rules are unchanged and covered by `anUnforcedRemovalKeepsWhatTheGuestRepositoryDoesNotHoldUnchanged`. Real-guest run: §6. | Done |
| B4 | Spike record. | §7 |

Fault injection: each new host fault listed in §5 was run with `scripts/swift-host-fault-injection.py --only ID` and detected; the proxy cross-token mutation was applied by hand and killed by `anotherInstancesCapabilityIsRefused`. The full `scripts/test-swift-proxy-mutations.py` sweep was not run.

## Sources

- Hemant, "Sandboxes from Zero to One", X post `2127188624735457667`:
  BranchVM architecture, the benchmarks (6.2 s cold boot, 190 ms restore,
  10 × 1 GiB clones in 620 MiB, a 20-clone failure on a 6 GiB host), the
  readiness and two-phase startup bugs, and the gateway SSRF fix.
- OpenAI incident report (2026-08-26) and its November 10 follow-up, as
  summarized in the article: Artifactory used as a cross-sandbox channel and
  an SSRF pivot.
