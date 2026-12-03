# Continuous integration

Every change is validated by GitHub Actions (`.github/workflows`), not by hand. Quick checks gate a
pull request; the extended suite runs after the merge; everything runs every night.
Flakes are recorded in the dedicated [CI flake ledger](https://github.com/akshob/homespun/issues/69)
issue with their stable failure signature and workflow run ID, including tests rescued by retries.

| Workflow | When | What |
|---|---|---|
| `pr.yml` | pull request to `main` | quick checks of what it changes (about 20–25 minutes): the server on Linux, the telemetry Worker, the website, the app's build and unit tests (PhotoKit ones included), and two short UI runs side by side: `quick` (iPhone: pair, back up, compare, Keep Original, free up, the viewer, Select All, rename) and `quick-duo` (iPhone Duo open in every pose). Watch, widget, shared-status or project changes also run `watch`. A draft gets the build and unit tests only. `PR / Result` sums it up; `main` requires it. |
| `ci.yml` | after a merge to `main` | the extended suite: what changed, with every UI run, one per machine: iPhone (`iphone`, `library`, `later`, `copies`, `onboarding`, `telemetry`, `resume`, `oldserver`, `oldapp`, `oldapp-copies`, `oldapp-upgrade`), iPhone Duo (`duo-cover`, `duo-grid`, `duo-open`), Try the Demo on both (`demo`, no server), Apple Watch (`watch`), and the server's package tests on macOS; the website goes live when it changed (environment `website`). One run at a time; only the newest waiting merge runs next. A failure opens or updates the issue "main is failing"; a pass closes it. |
| `ci.yml` | Run workflow (any branch) | `build`: one macOS job builds the app, server and test bundles, without running tests; everything with UI runs `none`, `quick` or `full`; an individual UI run builds the app, runs its unit tests and that existing lane only; `copies` also checks both server platforms; `package` runs only the macOS package job |
| `nightly.yml` | every night | everything on `main`, plus long runs (`large`: 3,000 photos). Failures: the issue "nightly is failing". |
| `testflight.yml` | on demand, by the owner, who approves each run | only for a commit that passed the extended suite (`release-guard.py`); archive, sign in Apple's cloud, upload, wait until the build is ready; the symbols stay as the run's `dsyms-<build>` artifact |
| `docker.yml` | `main` when the server changes, and every version tag | the server's Docker image: `main` from main; `X.Y.Z`, `X.Y` and (newest release only) `latest` from a `vX.Y.Z` tag; pre-releases publish only their full version |

Pushing a branch runs nothing: open a draft pull request for the build and unit tests, mark it ready
for the quick checks, or use Run workflow.
Agents: run `gh workflow run ci.yml --ref <branch> -f ui=build` before full lanes when the app
can't be built locally. This checks compilation without spending runners on unit or UI execution;
it does not replace those tests.

### Opt-in backup smoothness reproduction

`ci/local/backup-smoothness.sh <synthetic JPG folder> [8890..8899]` runs
`BackupSmoothnessUITests` once, without automatic retries, against the already-built scratch
checkout and derived data under `~/homespun-agent-run`. It caches 70 full-size synthetic photo
fixtures derived from the read-only source folder and 30 generated 1080p, 10-second videos
(`VIDEO_SECONDS=10..20`, default 10, so full completion fits the 15-minute test cap).
Small grid-test photos are enlarged only as test fixtures so they actually exercise compact-copy
import, rather than being intentionally held unchanged (`PHOTO_MODE=source` preserves them).
It requires an explicitly authorised local Mac,
Xcode 27.2, XcodeGen, FFmpeg and the iPhone 17 Pro simulator runtime. Never use personal media.
The harness records the UI timeline, result bundle and app/server logs under `results/`,
then deletes its fresh simulator and test-server data and stops its recorded server PID.
This long-running regression is opt-in, separate from the short PR UI lanes.
Its status checks span the entire manual selection, including remote encoding and import.
Like CI, it uses the built `.xctestrun` directly instead of resolving SwiftPM again.
The test rejects non-loopback addresses and ports outside 8890–8899 before launching, and
uses the existing Debug discovery allowlist with no entries so setup cannot probe other servers.
`TRACE_QUEUE_ERRORS=1` optionally captures a one-shot, read-only LLDB stack at
`CompactJob.showQueueProblem` in that simulator's exact app process; no app logging or
backup behaviour is changed. It attaches only after pairing and selection, never during app
startup. The normal run needs no debugger.
The scratch server uses two video workers; `VIDEO_WORKERS=1` reproduces a serial encoder backlog.
The existing Debug upload-pacing hook models 5 MB/s home Wi-Fi (`UPLOAD_PACING=1048576,200`);
`UPLOAD_PACING=1048576,0` keeps localhost speed. Activity's `Backing up` card and the bottom
accessory are checked separately: one remaining stable must not mask flicker in the other.
`OUTAGE_SECONDS=60` opts into one mid-backup test-server shutdown and restart on the same
data, port and TLS key (allowed range 30–120 seconds). The test additionally requires waiting
grid badges, matching Activity/accessory waiting words and no more than the five permitted
executing items showing working badges. Waiting screenshots/hierarchies and `outage.txt`
record the outage. Discovery remains disabled: this measures fallback recovery, not Bonjour.

`HOMESPUN_AGENT_SOURCE` and `HOMESPUN_AGENT_DD` select owned scratch paths.
`HOMESPUN_UI_CLASS` selects a regression class (or class/method); `HOMESPUN_SEED_MODE=standard`
uses an existing read-only synthetic seed folder, and `HOMESPUN_RECENT_COUNT=3` adds recent
full-size fixtures for Compact Later (`HOMESPUN_RECENT_SEED_COUNT=1` accounts for an already-recent
seed video, matching `ci/later.sh`). Every local launch disables discovery and validates
loopback-only pairing before launch. Active status identifiers are `job.progress` and
`activity.now`; terminal Done uses `job.done` and `activity.done`, with `activity.phase`
carrying the durable phase. The reproduction still requires constant totals, monotonic
counts, complete verification, no attention/retry notice and no status gap over 1.5 seconds.

### Backup connectivity and retry cadence

The app shares one `NWPathMonitor` and one reference-counted Homespun Bonjour browser.
Path recovery/interface changes, a resolved paired service (matching both its saved service
name and pinned fingerprint hint), and returning to the foreground immediately clear device
deferrals/backoff and kick uploads, bulk result discovery and server-info refresh. The first
successful upload/finalization retry does the same for the rest of the selection; the status
doesn't wait for every previously deferred item to finish before admitting that the connection
has recovered. A Bonjour
hint only wakes the existing client: it neither authorises credentials nor changes its address.
Only the existing pinned-TLS relocation path can move credentials to a verified new address.

No server requests start on an unsatisfied path. A cellular-only path also waits without
requests for RFC 1918, CGNAT, IPv4/IPv6 link-local, IPv6 ULA and `.local` destinations.
Wi-Fi, wired, VPN/other/unknown interfaces and public HTTPS names/IPs remain eligible.
Already-running work is cancelled when a path becomes ineligible. A path event wakes it;
there is no offline polling. Widgets do not contact the server.

| Source | Eligible foreground cadence (delays after completion/failure) | Per-request timeout |
|---|---|---|
| Upload/finalization retry wake | Per operation: 5, 15, 30, 60, then 120 seconds; immediate on an availability/foreground event. At most two upload stages and one finalizer | Default 60 s |
| Bulk result feed/snapshot | Healthy server: 1, 2, 4, 8, 15, then 30 seconds. After failures: 5, 15, 30, 60, then 120 seconds; immediate on an availability/foreground event | Default 60 s |
| Continued processing | Shares the same retry/discovery owners; waits on changes, no separate one-second result/queue poll. An admitted background opportunity can discover healthy server results, but yields on a connection failure rather than retrying in the background | Same requests as above |
| Outbox commands/delivery acknowledgements | Due after 30, 60, 120, 240, 480, 960, 1920, then 3600 s, drained by bulk discovery (never faster than due) | Default 60 s |
| Server information | On foreground, availability event, Automatic Mode or explicit screen refresh; coalesced, no production timer. One immediate confirmation of a known-good result is allowed | 12 s each; capability negotiation uses default 60 s when due (10 min cache) |
| Address relocation | On connection failure, coalesced and at most once per 60 s; only after setup has observed granted Local Network access | Bonjour browse up to 6 s; service resolution up to 8 s; at most 16 candidates, each up to two 4 s unauthenticated pinned health probes |
| Identity recovery (legacy/rotating key only) | Existing 60, 120, 240, 480, then 900 s backoff; the network gate still rejects ineligible paths | Default 60 s verification requests |
| Paired Bonjour presence | OS-driven browse events while foregrounded on a LAN-capable path, only with setup permission evidence; no API polling | Resolution up to 8 s; no token or pairing-options request |
| Originals Folder screen (only while open) | Every 30 s, or 2 s while following a server-side move | Default 60 s |
| Connector sign-in / Mac approval (explicit setup only) | Sign-in polls every 3 s and stops on a transport error; approval polls every 1 s until its ticket expires | Default 60 s / 6 s |
| StatusPublisher | Change-driven, 2 s debounce; widget reloads at most every 30 s; unchanged watch context may resend after 15 min when publishing | **No server requests** |

Fallback retry timers run only while foregrounded and the destination's path is eligible.
Background opportunities may perform their admitted work and healthy result discovery, but
do not poll a missing server. The continued task's one-second system-progress update is local,
not a network poll. Request timeouts also apply to any required unauthenticated TLS pin-gate health probe.
Terminal discovery problems yield the continued opportunity for review instead of immediately
restarting a stopped discovery owner.
Debug's explicit `-probeServerStatus` diagnostic polls every five seconds after completion;
it is never enabled in normal builds.
Legacy identity relocation, when needed, considers at most eight Bonjour candidates using the
same identity-proof client (default 60 s per request); it is not another periodic poll.

Background presence/relocation never initiates the Local Network permission prompt:
it is enabled only after setup's explicit discovery has successfully resolved a service.
Merely explaining the permission or starting a browser is not treated as consent. Manual/IP
pairing without that evidence uses path events and fallback timers instead. The permission
evidence is cleared on Bonjour policy denial. Bonjour browsing shares setup's existing browser
and sends no token; no SSID entitlement or SSID collection is used.

`ci/local/backup-perf.sh <read-only 35000-photo folder>` builds Profile/HomespunPerf into
owned derived data, creates and deletes its own measured large-library simulator, checks five launch
samples against the 1200 ms median budget, and runs PerformanceUITests once against an
isolated loopback server. It never uses or erases an existing performance simulator.
Repeated measurements clone a synthetic-only `HS Agent Perf Source` owned by this harness;
its UDID is recorded in `~/homespun-agent-run/fix-perf-template.txt` and its name is checked
before cloning. After the final measurement, shut down and delete that exact source UDID
and remove the marker. Keep result bundles and launch/budget logs for comparisons.
`HOMESPUN_AGENT_PERF_DD` selects owned derived data; `HOMESPUN_PERF_TEST` selects one existing
test without changing its assertions, and `HOMESPUN_PERF_TRACE=1` captures a bounded Time
Profiler traces of gesture/app-driven paging, autoscrolling and backup on the measured simulator's exact app PID. Backup admission
waits for the profiler's recording-started notification, keeping attachment outside the frame window.
Traced runs
are diagnostic only, never included in A/B medians. `host-before.txt` and `host-after.txt`
record load, CPU consumers and booted simulators. The harness waits up to ten minutes for
no other booted simulator and one-minute load below half the CPU count
(`HOMESPUN_PERF_MAX_LOAD` overrides that threshold), then flags an unquiet run in `budgets.log`.

Keeping UI runs reliable on shared cloud machines:
- A failing test runs once more in place (Xcode's `-retry-tests-on-failure`); one that passes then
  is named as flaky in the summary, and a test that fails twice still fails the run.
- When the simulator can't start or reach the test runner (no test ran), it's rebooted and the run
  tried once more.
- Duo hinge changes cross 25°, 60°, 120° and 155° separately, reading the hinge and display after
  each step. A delayed CoreMotion angle is polled before advancing, not used as the next sweep's
  starting angle. A remaining segment error of at most five degrees gets one counted corrective
  sweep; the two-degree read-back tolerance is unchanged. Calls slower than three seconds trigger
  bounded back-off and slower sweeps.
  A failed pose gets one full-close/reopen re-seat (at most four per lane). If still stuck, the
  test terminates the app, requests app-off recovery (at most twice per lane), and fails that
  attempt with `Duo simulator stuck:` so Xcode's single retry starts clean. Failed recovery
  makes later pose requests return `stuck` immediately. Interrupted sweeps are re-seated before
  releasing their request, including cancelled requests.
- Only after xcodebuild exits, persistent Duo stuck state permits one simulator reboot and one
  rerun of tests whose failures are **all** that stuck message. Mixed/product failures and
  unattributed runner failures still fail the lane. Original results, selected test IDs, first-stuck
  diagnostics and every counter remain in the artifacts and summary's **Duo recoveries** table.
  If Xcode has not created its result database yet, boundary selection first requests the result
  summary to index it; indexing failure cannot erase the original failures.
  `duoctl` exits with 2 for an inactive/unknown display handover; ordinary errors exit with 1.
  An active display that refuses the requested rotation remains an ordinary failure, not `stuck`.
- Each run's test server must be its own: the port must be free first, and the server stopped and
  waited for at the end.
- A known failure is listed in `quarantine.txt` with its issue: it's skipped and the summary says
  so, so the suite stays meaningful while the fix is made. The pull request that fixes it removes
  the line. `suite.yml` holds the jobs all of them share;
`ci/plan.py` decides what a run needs from the files it changes (design files and Markdown alone run
nothing; the website alone runs only its checks), because GitHub gives this account five macOS
machines at once.

All of it runs on GitHub's own machines, free for a public repository: Linux (`ubuntu-24.04`, the
server in the `swift:6.3-noble` container) and macOS (`xcode-27`: Xcode 27.2 with the iOS 27.2
simulators for iPhone 18 Pro and iPhone Duo). The macOS build job builds once and passes the app,
its tests and the release server to the other jobs as an archive (`build`). Every job starts on a
fresh machine. Pull requests from forks run after the owner approves them and never see secrets.

Test jobs unpack the archive and run its **`.xctestrun`**, not a project or scheme, so they do
not regenerate the project, resolve SwiftPM or clone packages. A missing manifest fails CI;
local Macs with older builds keep the project-based fallback in `test_without_building`.
Test selectors, per-test retries and `TEST_RUNNER_*` variables pass through unchanged. Server
flows fail if their log reports a skip for missing runner configuration rather than silently
passing without coverage.

Only the app build and `watch` jobs need XcodeGen. They share the Xcode package checkout cache
(`$CI_STATE/spm`, `xcode-spm-<Package.resolved hash>` with a prefix restore). Homebrew uses its
normal install path; the optional download cache is deferred. The watch job still builds
its own watchOS test bundle, then runs its own `.xctestrun` without resolving the graph a
second time.

The extended `oldserver` run (port 8804, never in the quick PR lanes) uses the immutable
`b35fc1901551ea1b01807a26f6a73cbbf68d8058` server. The build job checks out that commit separately,
caches its release binary by commit and macOS/Xcode image, and includes it in the build archive.
`OldServerUITests` seeds three real v1 backups with a Debug-only use of the retained 1.0 compactor,
checks badges and the update alert, frees/restores through iOS confirmation, then asks the host
watcher to restart the current server on the same data folder and port. It checks unchanged
legacy display/actions and new v2 admission without duplicate grid items. Both servers use
the existing key-pinned HTTPS readiness probe and are stopped before the disposable data and
simulator are removed. The nightly run list includes this lane; its remotely disabled state
is not changed or enabled by this compatibility work.

The extended `oldapp`, `oldapp-copies` and `oldapp-upgrade` runs (ports 8805, 8806 and 8807;
three separate matrix jobs, never in quick PR lanes) use the immutable `b35fc19` **1.0.0 app
and its own UI tests**, not the current app's tests. The build job uses 1.0's
`generate-project.sh --testing` and Debug configuration, as 1.0's CI did. Debug is needed for
the tests' launch hooks; signing and App Group entitlements remain unchanged, with no team
or `CODE_SIGNING_ALLOWED=NO` override. The fixture must have bundle ID
`photos.homespun.app.dev`, version `1.0.0`, build `1` and `HomespunReleaseFeatures=NO`,
exactly one simulator manifest and its UI test runner. Those checks run on cache hits too.
Tests can opt into runtime features, just as 1.0's CI did; the shipping switch stays off.

The fixture's complete `Build/Products` and `BUILD-INFO` travel in the build archive.
The cache key (`app-b35fc19-<OS>-<arch>-xcode-27.2-v1`) pins the commit, runner platform,
Xcode and recipe revision; change the Xcode pin and key together, and bump `v1` for recipe
or product-layout changes. The immutable source's `Package.resolved` is copied into the
generated workspace, sharing `$CI_STATE/spm` with the current build. `BUILD-INFO` records
the commit, Xcode and XcodeGen; only a generation/build failure retries with checksum-pinned
XcodeGen 2.46.0. The log prints fixture and archive sizes. On the first hosted runs, check
both cache-miss and cache-hit paths and the Timing table; if the archive exceeds about
150 MB, split the fixture into a dedicated artifact rather than trimming coverage.

`oldapp` explicitly selects 1.0's ItemViewer, ServerMode and ServerTab server tests against
the current server. `oldapp-copies` runs its one CopyFinder test against imported originals.
`oldapp-upgrade` backs up with 1.0's ItemViewer test1 on the b35fc19 server, then asks the
host to upgrade the server binary on the **same data folder, port and TLS identity**.
Only after pinned HTTPS readiness and the upgrade acknowledgement (within 120 seconds)
does it run ItemViewer test2 (Free Up/Compare download) and ServerMode test3 (Restore),
with the same 1.0 app, simulator and pairing. Pre- and post-upgrade logs/result bundles
are separate; timing stamps cover both test invocations and the server upgrade.

Selection is strict: any runtime skip or missing selected method fails the lane, even if
Xcode exits successfully. `quarantine-oldapp.txt` starts empty and is separate from the
current app's quarantine: an exclusion needs the intended server-change PR/commit, why it
is intended and what a 1.0 user sees. Pairing, Free Up/verify, Restore, Find Compact Copies
and data-safety failures are regressions, never exclusions. Premium, Compact Later
(Automatic Mode was not shipped in 1.0) and serverless tests are outside these lanes.
ServerMode test2's Debug-only Automatic Mode remains selected to preserve the sequence
1.0's CI validated; only an intended change to that unshipped feature can justify an
exclusion, and Restore must still pass. Nightly includes all three runs but stays disabled.

Performance budgets (`perf.sh`) need a Mac with a large iPhone Duo library (`setup-perf-sim.sh`,
35,000 photos) and steady timings, which shared cloud machines don't give; the owner runs them
nightly on a Mac of their own, from a separate private repository, so no self-hosted runner is ever
attached to this public one.

The iPhone demo run also checks app-side redraw counters (`-perfMonitor YES`): eight backups and Select All must not
reload the grid, blank unchanged pictures, or reevaluate the root per item. The filtered variant
checks incremental removals. `grid.visibleImageClears` uses the collection view's display lifecycle:
it must stay zero for unchanged visible pictures. The original `grid.imageClears` total is still
reported and bounded by thumbnail requests; clearing a recycled, not-yet-displayed cell is not
visible flicker. Configuration, thumbnail-request and root-render budgets are unchanged.
Gesture paging runs twelve fixed-pace swipes without querying the app mid-animation and checks
the final page once (≤ 25 ms/s, ≤ 4 frames over 50 ms). `-perfAutopage` also drives twelve pages
in-app, including the landing layout, under Apple's stricter ≤ 10 ms/s and zero > 50 ms budget.
`perf.sh` backs up sixty items against its own disposable HTTPS server (port 18808) and a
disposable clone of the synthetic library. Steady state starts after both 750 ms and the first
working item; it retains the ≤ 5 ms/s, zero > 50 ms, `GridApply` p95 ≤ 2 ms,
at most one `BuildState` per finished item and zero grid-reload budgets. The separate
`backup.start` transition must also have zero frames over 50 ms. The runner sleeps 90 seconds
before its first completion query, including occasional server/Photos delays.
UIKit accessibility getters flag overlapping snapshots:
their frames/time are reported separately, never counted as product hitches; paging and
autopaging require zero, backup permits at most one (including its start). Named windows
accumulate across segments. The last 32 hitch intervals and Instruments signposts support
attribution. Reporting is coalesced while measuring, with file writes off the main thread.
These counters and timings appear in `perf.monitor`.
The native snapshot probe is created only when the monitor is enabled; hiding a disabled
UIKit label is insufficient to keep it out of accessibility and breaks optional UI checks.
The local harness waits for both one- and five-minute host load to fall below half the CPU
count, for at most 30 minutes; otherwise it stops without measuring. This prevents a just-finished
heavy unit suite from passing the quiet-host gate on its fast-decaying one-minute load alone.
Host records include VM counters. Diagnostic `HOMESPUN_PERF_TRACE_OPTIONS` accepts an
`xctrace --recording-options` JSON file for waiting-thread/context-switch capture; traced runs
remain excluded from acceptance statistics.

## The scripts (`ci/`)

All of them work on any Mac with Xcode 27.2, XcodeGen, ffmpeg and the iPhone Duo simulator runtime
(each picks the newest runtime installed for the device):

| Script | Does |
|---|---|
| `build.sh` | typechecks `scripts/demo-media.swift` with `DemoArt.swift`, then release server + `build-for-testing` into `~/ci/dd/<commit>` (once per commit; later jobs reuse it); `generate-project.sh --testing` embeds the retained widgets and Watch app for tests only (the shipping generator omits them in 1.0.0) |
| `unit.sh` | app unit tests on a fresh iPhone simulator with Photos access, and the widgets' (`HomespunWidgetTests`, every size drawn) |
| `watch.sh` | separate watchOS build and timed Crown/swipe regression on a fresh Apple Watch simulator (fresh, stale and arriving status, each crossing a minute boundary); no server or paired iPhone; downloads the watchOS runtime if missing |
| `presim.sh <device type>` | queue the first simulator's boot in the background, overlapping cache/artifact setup; disabled when `SIM_SLOTS_DIR` is set |
| `ui.sh <name> <device> <tests> <port> [open]` | UI tests on a fresh simulator against a temporary server (`EXTRA=`, `DATED=`, `DUO_POSES=1`, `STUB_PORT=`; `SERVERLESS=1`: no server and no Photos access, for the demo) |
| `dated-photos.swift` | small synthetic photos taken over the past months (EXIF dates) for `DATED=`: month headers, scrolling across months |
| `later.sh`, `copies.sh` | the compact-later and copy-finder end-to-end runs |
| `lane.sh <run\|group> ...` | UI runs by name (`quick`, `quick-duo`, `iphone`, `library`, …, `resume`, `oldserver`, `oldapp`, `oldapp-copies`, `oldapp-upgrade`, `large`) or group (`pr`, `iphone-all`, `duo-all`, `full`); `--first-device <run\|group>` selects the device for background boot; `RETRY_UI=1` retries a failed run once |
| `tools/duoctl/` | folds, turns and screenshots the iPhone Duo simulator |
| `perf.sh`, `setup-perf-sim.sh` | performance budgets; the performance simulator (once) |
| `tls-bench.zsh` | opt-in HTTPS upload measurement: a 1 GiB synthetic file, its own data folder and port 18787; never an installed server |
| `plan.py` | what a run needs (see above) |
| `release-guard.py <commit>` | whether a commit may go to TestFlight |
| `site-check.py`, `htmlvalidate.json` | the website's checks |
| `summary.py <results>` | the Markdown report each job adds to its summary (failures, flaky tests, known failures skipped) |
| `timing.py <results> <destination>` | collect phase stamps, logs and each result bundle's SQLite metadata, without its large image/video payloads |
| `quarantine.txt` | known UI test failures, each with its issue, skipped until fixed |
| `quarantine-oldapp.txt` | 1.0 app exclusions only for documented, intended server changes; never for data safety or core compatibility |

Results (`*.xcresult`, logs, Duo screenshots) are in `ci-results/`, uploaded when a job fails or
a unit/UI test needed Xcode's retry. A flaky pass keeps its full snapshots and diagnostics too.
Every test-server stop allows ten seconds for graceful shutdown. Before SIGKILL on macOS,
`server-process.sh` captures `sample <pid> 5`; Linux records the escalation without a stack
sampler. Stack samples and stop logs accompany the lane's results and its always-uploaded
timing artifact, alongside the rendered `summary.log`. The server logs each legacy/v2
job's start, finish and elapsed duration.
Server logs are written directly into the artifact directory, so forced job cancellation
cannot lose them before teardown copies run. A current-server lease still active after
five minutes also triggers one stack sample of the server and its direct workers.

The immutable 1.0 `oldapp` lane isolates ServerTab test8 between its preceding and following
tests on the same simulator. Test8 has no Xcode in-place retry: after a failure, the supervisor
restores the real server's **same data and TLS key on port 8805** (not the rogue on 9805),
waits for pinned HTTPS readiness, and runs it once more. Both result bundles and a
`*-test8-attempts.tsv` manifest are retained and counted in the summary, including a recovered
first failure; failures elsewhere remain failures. Strict selection checks the union of logs.

The app build also archives a `HomespunReleaseScope` test manifest. `unit.sh` runs it with features
off after the normal feature-enabled units, without resolving packages again. The quick iPhone lane
includes the release-scope UI regression; the full iPhone lane keeps all purchase/deep-link tests.
`WidgetGalleryUITests` remains opt-in for screenshots, using the `--testing` project and Debug opt-in.

`ui.sh` also exposes its isolated server's control file to UI tests. Writing `offline` or `online`
stops or restarts that test server; the matching `.ack` file confirms completion. The Library's
status-layout regression uses it at the newest end and mid-scroll, on iPhone and in the Duo poses.
Its Debug-only `-probeServerStatus` launch argument checks the real server every five seconds without
leaving the Library, so foregrounding or changing tabs cannot hide an inset jump.
Demo cancellation checks use Debug-only `-holdDemoPreparation`: the first preparation stays on its
loading page until cancelled, even if media finishes during an accessibility snapshot. A retry in
the same process runs normally, so these checks still verify media reuse and successful entry.
Details text queries stay inside `details.list`, rather than searching labels across hidden tabs.
The lazy size row has its own `details.original.size` identifier; its label is checked only after
finding that row, without asking XCTest to scan every descendant's label while Sizes is loading.
Demo deletion questions use the `demo.prompt` window; it remains alive until UIKit finishes
dismissing its alert, and the test checks that the window disappears before continuing.
Leave the Demo uses the same retained presenter in `demo.leave.prompt`, so discovery changing
the setup page cannot dismiss an unanswered confirmation. Catalog-owned imported copies remain
available for verification, but enter the grid only when their ledger receipt is projected.
Pairing helpers also wait for the estimate to close before using the Library. On the open Duo,
oldest-item selection reveals clipped cells and taps their centres: the native hit point for a
cell underneath navigation chrome can land on a toolbar control instead.
Edge-to-edge checks first scroll to a full fixture row; a sparse capture month need not fill every column.
Demo and redraw controls are queried by identifier, not the legacy Button role: current runtimes
can report the same menu as a modern PopUpButton. Viewer text and button identifiers use indexed
matches without a legacy role filter or lazy first-match traversal, including Back navigation
and paging after Compare.
Assertions, gestures and element wait budgets are unchanged.

Test servers accept only HTTPS. Readiness probes derive an SPKI pin from that test server's
`tls/certificate.pem` and use `curl -k --pinnedpubkey`; port-occupancy checks are tokenless HTTPS
probes. Pairing links carry `fp=`, and address-and-code runs authenticate the server's code proof.
`ui.sh` gives tests `HOMESPUN_HOST_ACTION_FILE` (with the `TEST_RUNNER_` prefix when launching
Xcode); writing `rotate-key` there rotates only that run's temporary server key.
The address-recovery test uses `wrong-key-port` and `move-port`: it first refuses a separate-key
server, then restarts the original data/key on the lane's port plus 1000. A DEBUG-only candidate
list simulates Bonjour results in the simulator, but the TLS pin probe is real and cannot be
bypassed. One supervisor owns both the online/offline controls and these host actions, tracking
the current server PID, data and port so every restarted server is stopped.
The pairing-retention UI test renames this iPhone, unpairs and pairs again with a fresh code
from the `pairing-code` host action. It checks the confirmed name and one active Devices row.

The `resume` run (port 8802, its own iPhone and server) quits during a paced Debug upload, then
quits again before the server makes its compact copy. Both relaunches must continue without
reselecting anything. The test reads the server's request log to prove reuse of the upload and
its offset; `compact-settled` waits for the isolated catalog to report a ready result while the
app is closed. It is not in quick/PR runs and requires a fresh library, not an already completed backup.

Nightly's Linux server job opts into `HOMESPUN_PERF=1 swift test -c release --filter
tlsUploadThroughput`: 256 MiB through real registration, chunk upload, disk staging and hashing.
It compares a test-only plaintext listener with the production TLS builder; production never
serves plaintext. It reports both rates and checks the Linux budgets (TLS/plain ≥ 0.70 and TLS
≥ 200 MiB/s). macOS only reports the rates when explicitly opted in. `tls-bench.zsh` measures
HTTPS alone, since a production server has no plaintext comparison path; run it explicitly on
a test machine with a built release server, not against an installed service.

Every UI and unit job also uploads `timing-<run>-<workflow id>` for **7 days**, even when it
passes: `<segment>-timing.tsv`, logs and each `*.xcresult/database.sqlite3` (no `Data/`).
`stamp` in `env.sh` writes `⏱ <UTC time> <segment> <phase>` to the job log and tab-separated
`<segment> <phase> <epoch seconds>` to the TSV. Setup, bootstatus, Duo warm-up, each initial pose
attempt and readiness check, each media generation/import, server readiness/pairing, test execution,
reboot retry, telemetry and cleanup have separate stamps. Duo pose logs include the UTC
request time and each tool call's start/end; these overlap test time, not simulator setup.
Pose requests carry a UUID. The host atomically claims each request and returns that UUID's explicit
success or failure; disappearance of a request file is not success. Late completions cannot acknowledge
or remove a newer request. Each host pose has a 120-second deadline; the UI test waits 480 seconds
and waits for the previous claim to clear before submitting another. Abandoned requests are cancelled
and skipped, and late results are discarded. Every `duoctl` subprocess is bounded (30 seconds,
120 for helper compilation/signing, always capped by the request's remaining budget); idempotent
display/angle reads retry once. Hinge changes skip an already-correct angle/screen, otherwise sweep
and verify up to three times, with at least four polls or eight seconds per attempt. No instant jumps.
An unreadable angle is inferred only from an active panel; without either reading, no hinge change
is sent rather than guessing a starting angle that could jump the hinge.
Every retry rechecks the angle and panel, so a late successful handoff is not swept again.
`--quiet` skips the extra state read after hinge/rotation; commands taking over five seconds are logged.
Every pose-controlled Duo lane warms the helper and CoreDevice with `duoctl state` before tests.
An explicit simulator UUID is checked against its local `device.plist` (UUID, Duo type and booted
state), avoiding a slow full `simctl list` on every call; names, missing or stale metadata still use
the live list, with one bounded read retry. Two failed warm-ups get one pre-test reboot and another
state check; warm-up and initial opening share that one reboot budget.
Initial opening gets
two attempts, then one simulator reboot and one final attempt **before tests only**. An active inner
display wider than 500 points replaces the old fixed 15-second wait. In-test failures never reboot.
Duo recovery events (`duo.hinge-retry`, `call-timeout`, `rotate-retry`, `open-retry`, `reboot`,
`cancelled`, `request-timeout`, `backoff`, `reseat`, `recover`, `stuck`, `stuck-fast`,
`sweep-finish`, `sweep-finished`, `midrun-reboot`, `rerun`, `diagnostics`, `readback-retry`,
all with the `duo.` prefix) are in each lane's timing TSV and counted
in the summary's **Duo recoveries** table, including zeros. Retries remain visible even when the lane passes.
The output filter is line-buffered, so test lines and first/last-test stamps arrive live.

The summary's **Timing** table gives seconds per segment: simulator setup, media, server,
xcodebuild preparation (start to first test), tests (first start to last result), teardown
(last result to xcodebuild exit, plus cleanup), and total. Retries contribute separately;
unavailable phases show `–` and incomplete totals show `≥`. The job's instrumented span
excludes checkout, brew and artifact transfer; use the Actions step durations for those.
Use the TSV for individual boot/media/pose measurements and the SQLite metadata for
per-test activity analysis. Lane membership, retries and quarantine are unchanged.

The `watch` run is in `full` and nightly too. Its 15-second per-step budget includes XCUITest's
idle wait: merely finding an element can pass even when SwiftUI is continuously relaying out.
Planner regression tests: `python3 -m unittest discover -s ci -p 'test_*.py'`.
After a test-only package fix, `gh workflow run ci.yml --ref <branch> -f ui=package` validates
only the macOS package job at the new head. This avoids repeating a full passing UI matrix:
GitHub's Re-run Job otherwise checks out the original, immutable commit. Package failures
keep their complete log in the `package-results-<run>` artifact.
After a lane-only fix, use its targeted input to validate it without repeating the full matrix.
GitHub's job rerun includes dependencies; jobs inside the reusable suite can rerun other suite jobs
too. Prefer the targeted workflow input (for example `ui=duo-open`) for a lane-only follow-up.

On a Mac shared by several jobs, set `SIM_SLOTS_DIR` to limit how many simulators boot at once
(see `env.sh`).

After tool installation, CI reserves `$CI_STATE/presim/<device>.pending`, then starts
`presim.sh`. Boot deliberately does not overlap brew: trials took **197–361 s** with a
download-cache hit and **459 s** without it, versus **31 s** in the contemporaneous build
job (no simulator). It overlaps the remaining package-cache/artifact setup instead.
It publishes the created, boot-requested UDID atomically; `new_simulator`
waits for publication, claims it once, renames it and waits on `bootstatus`. Later segments
still create and delete their own simulator. A failed preparation deletes its simulator
before allowing fresh creation; a stalled producer fails the segment instead of booting a
second device. The separate `presim` timing row overlaps setup, so do not sum it with the
segment total; the job's instrumented span includes that overlap only once.

### Measured startup baseline

The timestamp-only baseline is [run 44440086157](https://github.com/akshob/homespun/actions/runs/44440086157)
at `55cc7d4`: **329.6 macOS machine-minutes**, or **204.4 minutes including shared-runner queues**.
Its iPhone lane failed ItemViewer's Free Up state assertion and reachability on retry; the
other lanes passed. Test windows include retries, so compare startup phases separately.

| Phase | Baseline seconds |
|---|---:|
| Duo open: segment start → server launch (cover for comparison) | 1085 (325) |
| Duo open: initial pose / fixed wait / seed import | 150 / 15 / 572 |
| EXTRA: generation / import, iPhone 200 items | 30 / 221 |
| DATED 240: generation / import, iPhone and Duo | 19–74 / 10–13 |
| Unit: simulator / xcodebuild preparation / tests / teardown | 193 / 365 / 32 / 150 |
| Brew, all macOS jobs | 21–38 |

The Duo gap is not solely the first pose: media import dominates it. Keep pose/media
ordering changes separate from package-free test execution. Fresh simulator setup
(create, boot, privacy) plus seed import took **227 / 243 / 193 seconds** in copies,
iPhone and unit respectively (unit has no seed import). That meets the 150-second
threshold for considering later reuse **only** within the same-seed `iphone-flows` job;
background preparation does not itself reuse a simulator between segments.

## Repository settings

- Actions › fork pull requests: approval required for all outside contributors.
- Environment `testflight`: deployments from `main` only, the owner as required reviewer; secrets
  `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (the `.p8` file's contents) and `DEVELOPMENT_TEAM`.
- `main` is protected: no force pushes or deletion; changes come through pull requests whose
  quick checks (`PR / Result`) passed.
- Environment `website`: deployments from `main` only; secrets `CLOUDFLARE_API_TOKEN` (Cloudflare
  Pages edit only) and `CLOUDFLARE_ACCOUNT_ID`.
- Private vulnerability reporting on.

## Reading results without opening a browser

```sh
gh run watch                      # the latest run, live
gh run view <id> --log-failed     # only what failed
gh run download <id> -D ci-results/downloaded    # timing metadata, or a failure's full results
```
