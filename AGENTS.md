# DeskMote

## Release approval

`Release` creates an internal draft to attach verified ZIP. Apply these checks before publication runs, including prereleases, retries and recovery.

1. Resolve candidate to full commit SHA. Use `master` for new releases, release tag for recovery. Find standalone `CI` runs in this repo for exact SHA. If absent, dispatch `ci.yml` at ref resolving to candidate.
2. Wait for `CI`, then review every run and attempt for that SHA, including earlier attempts. Publish only with available history and success for every run, attempt, and required test step. Skipped, cancelled, missing, or unknown results block publication. Test failure permanently disqualifies SHA, even after successful rerun. Use new commit with its own passing `CI`.
3. Recheck `master` SHA immediately before publication dispatch. For recovery, resolve tag again. `Release` verifies tag immediately before publishing.

Use default branch `master` for direct commits. A new release request includes reviewed source, documentation and release manifest in candidate commit. Keep publication separate from standalone CI.

## Environment

- Build for macOS 27 or later and Apple silicon. Use Xcode 27.2 (27B52), Swift 6, Git, Python 3 and Node.js.
- Use GitHub Actions `xcode-27` runner. Scripts select same Xcode locally and in CI. Set `DEVELOPER_DIR` to its `Contents/Developer` only for a different install path. On hosted runners, make that Xcode command-line default so XCTest child processes select same toolchain.
- Keep only `README.md` and this file as repository Markdown files.
- Run macOS checks yourself with test targets that exercise production code through injected boundaries or offscreen AppKit fixtures. Visible tests are prohibited, including on isolated test stands. Keep all test UI offscreen. For separately authorized checks that require native WindowServer, Accessibility or hardware, run an offscreen test prototype built from the candidate source on a physical Mac test stand isolated from the user's desktop and installed app. Never look for, provision, launch, or use virtual machines for DeskMote.
- Run all local tests outside sandbox, including Xcode tests, standalone test binaries, Python unit tests and Node test suites. Sign, package and run static checks in sandbox.
- Run DeskMote Xcode 27.2 (27B52) builds outside sandbox when they export `Resources/AppIcon.icon`. Sandboxed `actool` export fails with `Icon export exited with status 255`. Verify Xcode version and icon export before escalating build command.

## Architecture to preserve

- DeskMote target owns taskbar, cross-application window operations, menu bar icon and login registration. Use actual `SMAppService.mainApp` status for menu checkmark. Reopen restores same status item.
- Register optional modules in `DeskMoteModuleRegistry.production()`. Empty registry also starts core. Keep Apps, Command Shift and Natural Switch separate Swift targets. Enable input modules only after successful start, stop on disable, restore saved selections at launch.
- Register shown utility windows via `AppRuntime.registerUtilityWindow(_:)`. Read state and execute window actions via AppKit. For visible utility windows, use `NSWindow.isOnActiveSpace` for taskbar visibility despite lagging Space membership reads. Keep last AppKit-confirmed Space for minimized and hidden utility windows until membership read agrees. Exclude DeskMote from external window discovery. Exercise minimization, closure, reopening, display and Space routing with registered and unregistered windows.
- Use Accessibility as app privacy permission. Core needs it for windows, Command Shift for event tap. Keep core taskbar pointer-driven and Apps search text input in AppKit. No core keyboard handlers, input taps or tests that post or forward key events. Preserve Command Shift shortcut and existing event semantics. Natural Switch follows external mouse presence while enabled and keeps last direction on disable.
- Embed Finder File Creator and its XPC service in Full. Authenticate both peers against installed code signatures. Keep exclusive file creation, numbered names and valid ZIP contents in service.
- Command Shift owns direct input-state reads and passive Quartz session tap. While its popup is open, Apps may observe `.leftMouseDown` and must preserve original event delivery. AppKit supplies window-local hover, native control and drag events.
- Keep app identifiers stable. Verify graph alongside package to catch excluded extensions or libraries returning as implicit Xcode dependencies.

## Maintenance

Identify source for distributed binaries from DeskMote history and release tag archives. Reverse engineer exact native binary or reference build to establish behavior. Implement independently with DeskMote's license. Keep research binaries, third-party code, reference captures and personal observations outside repo.

For user bug reports, including just `баг`, lead first response with whether fix is known, plausible but unverified, or unknown. Give expected code-change scope and added runtime cost in CPU, GPU and RAM. Label estimates and unknown costs.

Send every proposed solution to independent reviewer subagent before recommendation or implementation.

**Planning and execution**

- Use `superpowers:writing-plans` for every plan. Pair with `mattpocock-skills:codebase-design` for new features, `mattpocock-skills:improve-codebase-architecture` for refactoring and fixes.
- Follow `superpowers:using-superpowers` as primary workflow. For every plan execution, use `superpowers:executing-plans` and `mattpocock-skills:codebase-design`.

**Plan review**

1. Send full text of every plan, including consolidated plans, to fresh independent reviewer subagent. Repeat full review after every edit. Supply user outcome, constraints, accepted decisions, and source and dependencies needed for review.
2. Reviewer checks every task and acceptance criterion against user intent and current baseline. Require flags for choices that worsen user outcome, including user-requested choices. Share material downsides with user, supported by reviewer evidence, trade-off and feasible alternative when available.
3. Record independent verdict for exact current revision of each plan. Require approving verdict before marking ready or starting implementation. Address findings within approved scope and resubmit full revised plan.

Run focused checks by default. Run full suite or build app only on explicit user request for that operation.

Follow these steps for fixes.

1. Identify affected subsystem, last known working revision and first build with evidence. Distinguish observations, hypotheses and confirmed causes.
2. Preserve DeskMote's open-window model and module boundaries.
3. Check diff for launchers, unrelated file operations, Dock changes and extra settings. Limit Finder service to the two file creation commands and protect existing taskbar behavior.
4. Run focused checks on exact candidate source using [Build and verify](#build-and-verify).
5. Record preserved behavior and verification in commit message.

Restoring removed feature requires explicit scope decision and review of its models, services, views, resources, project references and tests. Keep commits focused. Review and test nontrivial changes before publishing directly to `master`.

Keep macOS 27 deployment floor across all targets. Use pinned stable Xcode and matching Swift 6 settings for local and CI builds. Verify Xcode version and build number. Update runner and Xcode together on supported toolchain changes. Keep stable Python and Node.js. For toolchain investigations, record effective macOS, Xcode, Swift, Python and Node versions in build logs. Pin official GitHub Actions to full release commit SHAs and check CI before accepting updates. If configured for Actions, use Dependabot's daily schedule and same CI gate. Use macOS system frameworks. No third-party runtime packages in app, packaging or release flow.

### Artifact storage and recovery

Workflow retains single `DeskMote` app artifact for seven days. Use GitHub Actions job logs for test and build failures. Preserve failed release's verified ZIP until normal expiry for recovery.

For artifact cleanup, run policy checks before getting Actions write access, use trusted `master` code and ignore fork or pull-request completion events. Apply after CI or Release completes and on policy changes. Keep three newest completed artifacts per managed name and newest successful result, including any remaining legacy `test-results` and `xcodebuild-test-log` artifacts. Preserve active, triggering and unknown runs and unrelated artifacts. Limit deletion to Actions artifacts. Preserve tags, source, runs and logs.

After `Re-run all jobs`, resume must match verified attempt with successful validation and versioned build, then failed publication. Use single `DeskMote` artifact from its successful upload. Download by artifact ID and check recorded digest. Stop for missing, expired or ambiguous artifacts or mismatched tag revision.

### Production evidence

Investigate production issues with system observations, package metadata and injected automated checks. Store verification artifacts outside app. Product binaries must lack DeskMote-owned logging, diagnostics and external command ingress. Keep all evidence de-identified and local unless publication authorized.

## Build and verify

```sh
bash Scripts/test.sh full
bash Scripts/test.sh base
bash Scripts/build.sh full
bash Scripts/build.sh base
bash Scripts/build.sh no-finder
python3 -m unittest discover -s Scripts -p 'test_*.py'
node --test Scripts/check_release_workflow.mjs
python3 Scripts/check_localization.py
```

Full includes Apps, Command Shift, Natural Switch, the signed Finder extension and XPC service. Base contains core. `no-finder` includes Apps, Command Shift and Natural Switch. Keep Debug local XCTest configuration with same product identity and behavior.

Verify Release Full and Base packages before release commit. Release builds check source and link-map ownership, package layout, native registration, architecture, versions, nested signatures and entitlements. CI also audits `no-finder`. Keep replay fixtures and test adapters in XCTest. Store test output and package verification outside product bundles.

### Extended core checks

Run coverage and constrained Swift executor for nontrivial core changes. Keep DerivedData and XCTest data where runner can access them, e.g. temporary directory. For deployment availability, run `Scripts/check_availability_warnings.py` on relevant test and build logs. Retain logs and result bundles on failure. Use build script for arm64 Release checks and `Scripts/package_release.sh` for archive verification when packaging changes.

```bash
set -euo pipefail
source Scripts/lib/xcode.sh
require_deskmote_platform
select_deskmote_xcode
verify_dir="$(mktemp -d /tmp/deskmote-core-checks.XXXXXXXX)"
build_args=(
  -project DeskMote.xcodeproj -scheme DeskMote -configuration Debug
  -derivedDataPath "$verify_dir" -destination 'platform=macOS,arch=arm64'
  -parallel-testing-enabled NO DESKMOTE_VARIANT=full CODE_SIGNING_ALLOWED=NO
)
xcodebuild test "${build_args[@]}" -enableCodeCoverage YES \
  -resultBundlePath "$verify_dir/Tests.xcresult" 2>&1 | tee "$verify_dir/test.log"
xcrun xccov view --report --json "$verify_dir/Tests.xcresult" > "$verify_dir/coverage.json"
python3 Scripts/coverage_summary.py "$verify_dir/coverage.json"

suites=(
  InventoryLifecycleTests AppTrackerPeriodicBatchTests AppRuntimeTests
  WindowCommandLifecycleTests WindowObservationLifecycleTests
  AppIconResolverTests PanelLifecycleTests
  TaskbarSpaceStoreTests TaskbarBehaviorTests WindowHeightFallbackTests ApplicationBehaviorTests
  AppTrackerDisplayAttributionTests
)
only=()
for suite in "${suites[@]}"; do only+=("-only-testing:DeskMoteTests/$suite"); done
TEST_RUNNER_LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 \
  xcodebuild test-without-building "${build_args[@]}" "${only[@]}" -enableCodeCoverage NO \
  -resultBundlePath "$verify_dir/Constrained.xcresult" 2>&1 | tee "$verify_dir/constrained.log"
python3 Scripts/check_availability_warnings.py "$verify_dir/test.log" "$verify_dir/constrained.log"
```

Report line coverage for `DeskMote.app` alone. Exclude test sources and duplicated application sources in test target. Assert actual end effect for every core flow.

## Release

Publish changes directly to `master`. Apply the numeric bundle version fields to the app, Finder extension and XPC service.

1. Commit the candidate and `.github/release.json` on `master`. Standalone CI runs on push, including manifest-only changes.
2. Complete [Release approval](#release-approval). Verify the version has no existing tag or release.
3. Manually dispatch `Release` on verified `master` with inputs `version`, `prerelease` and `draft`. Pass `draft: false` for public release.
4. Expect a single asset `DeskMote-vN.zip`. On failed publication, retry failed jobs or set `resume_run_id` in the manifest and dispatch `Release` manually. Require the retained artifact, tag and original release request to match.

Keep release tag at tested commit from creation through final workflow verification. Defer separate tag operations until publication finishes. GitHub checks ref and writes release in separate requests. On publication failure, check tag and release before retry.

Run from checkout with repo configured as `origin`, at published tag.

```sh
tag=v1
release_checkout="../DeskMote-$tag"
git clone --branch "$tag" --single-branch "$(git remote get-url origin)" "$release_checkout"
cd "$release_checkout"
release_revision="$(git rev-parse --verify "refs/tags/$tag^{commit}")" &&
local_app="$(bash Scripts/build.sh full --local "$tag")" &&
test "$(plutil -extract DeskMoteSourceRevision raw -o - "$local_app/Contents/Info.plist")" = "$release_revision" &&
printf '%s\n' "$local_app"
```

Local and CI builds share Xcode, compiler options and ad hoc signature. Script signs extensions before app and verifies `DeskMoteSourceRevision` in `DeskMote.app/Contents/Info.plist` matches checkout commit. For published ZIP, compare same key in extracted app with `git rev-parse --verify "refs/tags/$tag^{commit}"`.

## Taskbar reference and boundaries

Use public AppKit and SwiftUI components for UI construction and rendering. Confine private SkyLight calls to native window and Space integration.

Use Windows 11 Pro 26H2 (26300.9711), 1920×1080 at 100% as UI reference. Use dark theme, Small taskbar, bottom, left aligned, combining set to When taskbar is full, window buttons shown on the taskbar where the window is open. Use live UI and Microsoft's current taskbar settings. Historical Win32 guide covers Windows 7 taskbar. [Current Windows taskbar settings](https://support.microsoft.com/en-us/windows/experience/personalization/customize-the-taskbar-in-windows) · [Windows 7 design guide](https://learn.microsoft.com/en-us/windows/win32/uxguide/winenv-taskbar)

Use two physical displays for multi-display reference. Static analysis of Windows 11 ARM64 and x64 images and matching reference DLLs confirms Small's 32 DIP height, 16 DIP icons, separate hover, pressed and active states. ISO supplies static-analysis binaries. Use configured reference captures for rendered measurements and interaction evidence.

Keep only open-window area. Observed taskbar height 32, button height 28, top/bottom inset 2, icon size 16, Start outer left inset 10. Use macOS points for measurements, never unscaled Retina pixels. Use macOS system font and native app icons. Bar fills screen width and touches bottom edge.

Render latest accepted window title on next presenter update, including rapid tab switches and intermediate application titles during chat navigation. Never freeze captions based on change frequency or wait for quiet interval. Distinguish unread Accessibility titles from known empty titles. Failed read may keep last known title. Successful read must reach native button without artificial hold.

Follow-up measurement kept five Terminal, two File Explorer and fifteen Notepad windows separate in 1,676-pixel button area. Compressed long buttons painted at 74–75 pixels with 2-pixel gaps. Another Notepad window combined Terminal. Short Clock caption painted at 66 pixels with space available. Separate Windows Terminal window titled exactly `.` used 39-pixel button and 41-pixel pitch to next icon. Label starts at 28 with 8-pixel trailing inset. Keep natural caption width separate from compression limit. Distribute fractional widths across buttons without accumulating empty pixels. Treat values as configured reference measurements, not Microsoft-documented universal constants.

Use AppKit NSMenu and ordinary NSMenuItem rendering for right-click. Build shared app menu from common controls and available module sections. The Base status menu has Open at Login, Hide Status Bar Icon, separator and Quit. Its background menu also has Transparent Taskbar below Hide Status Bar Icon. Internal reorder moves existing button views within taskbar. No detached system drag image. Use same constrained group bounds for insertion when leading edge crosses left neighbor's midpoint or trailing edge crosses right neighbor's midpoint. Pointer needn't enter another button. Compare complete neighboring groups and current layout slots. Keep result stable through animation and repeated pointer events. Never persist reorder on return to original slot. Hover and active transitions respect Reduce Motion. Keep Windows-shaped neutral highlight and lower active underline/inactive dot. No accent-filled macOS toggle or pill.

In Windows reference, inactive hover and unhovered active have similar body fill. Active has stronger edge and longer colored indicator. Active hover increases fill and softens edge. Holding press darkens it. Preserve distinctions with native neutral selection and separator colors over Apple material. No opaque accent fill or hover override of active. Settled lossless capture puts active underline at 11 by 2 pixels, one pixel above button bottom. Translate to points. Inactive indicator stays 4 by 2. Align its horizontal center exactly with 16-point icon. An 11-point underline needs half-point left coordinate at 1x. Rounding shifts its center. Preserve dimensions and vertical placement. Verify rendered centers at 1x and 2x. Immediate transition frame doesn't establish final width.

The transparent taskbar and combined/overflow list use Apple's public [NSGlassEffectView](https://developer.apple.com/documentation/appkit/nsglasseffectview), with views inside `contentView`. Transparent Taskbar defaults on. One preference drives all displays, including reconnects and relaunch. Off uses full-opacity sRGB black with a Dark Aqua surface. The swap retains the same panel and taskbar content. Check both modes with native background menu dispatch, offscreen 1×/2× pixels and an attached Apps button. Buttons compose public NSButton, NSTextField, NSImageView, and NSBox. AppKit draws controls. DeskMote supplies measured Windows geometry and interaction state. Highlight uses `unemphasizedSelectedContentBackgroundColor`, original four-point corner radius, no filled accent. Only lower active indicator uses system accent. No separate Liquid Glass layers on buttons. Use text field alignment rectangle for measured label insets without adding intrinsic margins. Center rectangle vertically on icon and visible button. Ignore enlarged bottom-edge hit target when centering. Use native backing-pixel alignment, no whole-point rounding. At 2x center 15-point line exactly. At 1x keep AppKit nearest-pixel placement. List uses NSTableView, native row selection, NSScrollView and standard symbol close buttons over glass. Keep intervening backgrounds clear. The installation guide uses SwiftUI GroupBox. Never restore private glass selectors, fake blur layer, or former floating capsule/resize grip. Preserve window tracking, native tabs, display attribution, fullscreen visibility and maximized-window avoidance.

Status icon uses public [NSStatusItem.isVisible](https://developer.apple.com/documentation/appkit/nsstatusitem/isvisible) and stable autosave name `DeskMote.StatusBarIcon` so AppKit preserves visibility across launches. Never reset visibility on startup or ordinary activation. Handle [Finder reopen events](https://developer.apple.com/documentation/appkit/nsapplicationdelegate/applicationshouldhandlereopen(_:hasvisiblewindows:)) by showing existing status item and returning false to suppress default window creation. Reopening running installed app restores icon and saved visible state without restarting taskbar. Keep transient-install guidance unchanged.

No thumbnails or screen capture. Separate button has no hover popup. Combined groups and overflow show only window titles and application icons, including during file drag. Closing popup cancels pending row actions. Never reintroduce ScreenCaptureKit or Screen Recording permission for these lists.

During group drag, keep committed order as combining priority while moving live layout slots to proposed position. Recompute priority after commit. Resize or inventory change can remove dragged button and cancel move.

Accessibility is required for window management. App Sandbox conflicts with retained cross-application Accessibility operations. See [Apple's restrictions](https://developer.apple.com/documentation/security/protecting-user-data-with-app-sandbox). No new privacy permissions for unrelated issues. Derive core fullscreen visibility and taskbar routing from window and Space state. Command Shift passive tap observes only its own input-source shortcut. Treat window titles and diagnostic reports as potentially sensitive. Never upload them automatically.

## Apps launcher

Keep visible Start-shaped Apps button inset and extend hover and clicks to physical lower-left corner at 1x and 2x. Keep taskbar for open windows. Pinned apps and folders stay inside Apps. Preserve Search, text entry, results and menu interactions. Exclude Windows system-tray, taskbar pins, window thumbnails and native macOS Apps recommendation section.

In Pinned, drop one app onto another to create folder, onto folder to add app, between tiles to reorder. Preserve stored pins, folder contents and order independently of All changes. Keep bundle-path fallback for previously pinned app when catalog changes. List uses same artwork representation as Pinned, scaled to row. Smaller system representation may differ in border or treatment.

All follows system Apps catalog. Query Spotlight application index within catalog roots. Apply system visibility resource value `_NSURLIsHiddenBySystemKey`. Preserve native display names and stable identity. Package type and background-only flags alone insufficient. If indexing or visibility fails, retain last valid All catalog if one exists and show compatibility notice. Keep Pinned, other catalog views and Search usable. Avoid shipping hardcoded machine-specific application list.

Lower running-app row uses system application identity. Resolve Finder from system bundle metadata and reserve leading slot outside running scroller even if process absent. For running app with bundle URL, use native application-open/reopen so Finder and similar apps can open a window. Tie running indicator and context actions to live state.

Animate running-app membership changes with the actual viewport and control frames over 160 ms. Preserve hit targets, tooltips, native scrolling and Finder outside the scroller. Rebinding a process with the same identity updates actions without restarting motion. Retarget from displayed frames. Reduce Motion, size changes, search, folders and detachment settle the row. Freeze the displayed row during close and rebuild from the current snapshot before reuse. Run the Apps tests with an injected frame source to verify geometry, scroll, action routing and interruption.

After foreground Quit, restore Search for apps once on the same presentation after the native menu closes, the panel loses key status and the exact target exit and foreground handoff pair within 500 ms. Honor a newer menu, presentation, foreground app or responder. Keep background Quit and other native context actions independent.

Reuse one prepared `AppsMenuView` per panel. Release cache on display disconnect. Cold click shows container before loading catalog. Reset search and transient menu state on reuse. Warm open shows current snapshot. Request refresh when opening animation settles or after present with Reduce Motion. Cancel pending refresh on close. On List, Category or Grid switch, reconcile visible content and hover once at final scroll position. Keep AppKit scroll reflection active. Retain last rendered List bitmap while detached. Refresh on actual window scale or appearance change, or source artwork change. Preserve 190 ms open/close animations and Reduce Motion. Slide prepared view vertically, hit-test visible portion at current position, reverse from there on early close. Cover cold/warm open, in-motion click, close and reopen. Isolate catalog fixtures from shared preferences.

Use a stock AppKit NSPopUpButton with a localized accessibility label in the mounted All header. Apply current menu item actions synchronously and reject retired items. Cancel tracking before removing the selector on Search, folder entry, header rebuild, popup close, display moves or fullscreen hide. Restore the selector on the retained header for warm reopen and folder close. Leave focus and keyboard handling to AppKit. Use detached fixtures for native action delivery, stale action replay, cancellation, accessibility and header layout.

## Accessibility startup and runtime

On normal installed launch without Accessibility grant, remain accessory app and request only native system prompt. Poll for grant without opening DeskMote guide or repeating prompt. Elapsed time, initial denial or missing grant doesn't prove broken permission record. Late grant starts taskbar once in same process. Quit while waiting prevents later grant from starting taskbar.

Keep the installation guide for transient or read-only copies and the native Accessibility prompt at startup. After authorization, run AX work on existing triggers. Native `.apiDisabled` fails the affected operation. Keep the last confirmed inventory after an unread result and leave DeskMote running through repeated refusals. Command Shift checks its own access at tap startup, interruption, recovery and deferred shortcut delivery. Saved Accessibility toggles wait for initial authorization and an active session. Exercise refusal, retry, sleep, wake and held AX reads with injected states.

## Embedded helper windows

An embedded accessory process may own visible window while regular app provides identity. Admit only if exactly one running regular host contains canonical helper bundle below Contents, each executable remains within its own bundle's Contents/MacOS, and both processes have valid Apple-anchored signatures with same Team ID. Verify code identifiers and process generations. Unknown, ambiguous, unsigned, mismatched or escaped paths fail ownership. No app-name exceptions or new privacy permissions.

Keep native window PID, bundle origin, generation, AX element and CG identity. Use verified host only for presentation/grouping and ordinary Quit. Validate both identities before Quit. Activate, minimize, restore and close via native owner. Cache binding on admission. Reuse existing focus/event refreshes. Remove binding on helper or host termination and tracker shutdown. Check signing in background admission only.

Recheck live foreground when accepting family focus evidence. If verified helper is frontmost and system AX focus unread, accept fresh local `AXFocusedWindow` only for exact accepted PID, generation, AX element and CG window. Prioritize successful system AX result. Use one active window selection across panels and click planning. Retire stale activation predictions on command supersession or failure. Keep eligible Close handoff while newer activation pending.

AX lists may expose foreign elements. Skip confirmed foreign owners without relabeling. Treat unread ownership as failed inventory read, never as confirmed disappearance. Independently switchable nonmodal AXDialog requires confirmed application-level parent and reasonable frame. Exclude sheets, modal dialogs, unknown dialog metadata and floating utility windows.

## Custom application windows

Merge app's published window list with focused and main window elements. Failed whole-list read stays unknown. Successful empty list preserves separately published roots. Validate native ownership and keep exact AX element for commands.

Substantial AXWindow with AXUnknown subrole may be independent. Require confirmed nonmodal app parent and same-owner, normal-layer WindowServer root. Nonempty title or exact window focus gives initial positive evidence. Admitted independent root can persist without either if native ownership, parent and modal guards hold. Main-window capability isn't required. Retain app, utility, system, transparency and geometry exclusions. Missing parent or modal data doesn't establish eligibility.

A filtered window still in raw AX isn't an absent tab. Preserve independent seats across focus or title evidence changes. Apply newer confirmed focus before eligibility. Confirmed native child loses independent seat without destroy tombstone. Missing native metadata preserves prior inventory. Allow rediscovery of detached roots.

## Menu-bar application windows

Standalone accessory app may own ordinary switchable windows without Dock icon. Never exclude whole process by activation policy. Apply same title, frame, role, subrole, transparency and system-surface rules as other apps to each window. Embedded helpers must meet ownership rules above.

Keep admitted app's AX observer after last window closes, as for regular apps. Open-window projection hides empty app. AX window-created event must detect next window without periodic admission. Release observer on termination or tracker shutdown. Never restore non-regular eviction retries from obsolete Dock-style app cards.

## Window lifecycle and quiet-state guarantees

Runtime snapshot contains actual windows only. Keep admitted app observers for future window-created events. Never synthesize app-only cards. Drop per-process read generations and pending token on termination. Reused PID gets fresh token so late results can't consume its new request.

Land each completed AX read and release PID before reading next app. A slow app must never hold another app's ready result or trailing event. Coalesce pending snapshot publication on main queue without timer. Newer immediate rebuild supersedes queued publication. Reuse one immutable app candidate list per ownership pass. Revalidate helper and host generations and signatures before accepting binding.

On launch retry with empty or unread AX result, skip full CG list. Use fresh managed Space layout for panel visibility independent of window membership. Desktop shows panel immediately on its display. Full Screen and Split View hide it there. Stale fullscreen CG image cannot override confirmed Desktop return. Request one targeted refresh via existing inventory and show returning window button after confirming current membership. Diagnose layout confirmation, panel show and button projection separately. Old path delayed panel about one second waiting for stale fullscreen evidence.

Track shared window order through inventory and Space publications. Suspend button projection, layout and icon work on hidden panels. Prepare the view from committed state before ordering it front. Admit external buttons and actions only with current projection evidence.

Use ordinary AppKit Space collection behavior and transient Mission Control hiding. Removed service-Space `pin` often reported `spaceNotVisible` despite AppKit showing panel. Keep it out of panel and popup lifecycle. Leave native Dock preferences and placement to macOS and user.

Use workspace and AX notifications to update inventory and focus. Refresh affected process or window. Keep system-focus check for tracked helper families. Schedule zero recurring window or Space reads while settled. Preserve focused-window identity when stale command or blocked read finishes.

Keep one inventory backoff and latest coalesced event per process generation. Resume deferred work on next applicable event. Unread round preserves last confirmed inventory.

Read minimized state, title, position, size, role and subrole in one AX attribute batch per window. Preserve individual AX errors. Use scalar reads for unsupported batches or ambiguous fields within original budget. Apply inventory backoff after batch timeout.

Queued AX subscription removal belongs to its observation session. Stopping session cancels pending cleanup, releases queued elements and prevents next native removal. Already admitted call may drain. Retiring element from live session still removes all required notifications. Keep inventory inspection and test probes in XCTest.

Read managed layouts and targeted window memberships off main actor. Blocked membership read must allow panel visibility updates. Verify Space generation and window identity before accepting results. On unverified Space ABI or malformed system result, suspend affected projections. Show one diagnostic notice per error code with event, macOS and source revision. In Dev, find matching unified log entry in taskbar-spaces.

Keep panel visibility, window membership and exact confirmed focus independent. Panel projects by physical display and active Space. Activation request alone cannot light active indicator. Retain last confirmed focus through transient unread sample if identity remains current. Use typed failures for native API changes. Include failed operation and reason, affected feature, event and platform/build context in notices to locate matching Dev trace.

Per-window Space membership read stays authoritative. Exercise moves, minimized and hidden windows, fullscreen and multiple displays with injected membership reads.

During group drag, reuse text measurements and move only dragged frames until insertion slot changes. Combined/overflow list stores window models and requests reusable NSTableView rows near viewport. Cancel removed row's delayed file hover before reuse. Rebind title, selection and exact-window actions.

On focus changes, reuse settled taskbar geometry while bounds, leading inset, group and seat order, captions, icon inputs and exact targets match. Exercise pending layout, surface swaps, icon refresh and Reduce Motion in `TaskbarRendererTests`.

Focused-window observer uses shared AX observation session with per-element messaging timeouts. Create and register off main actor. Attach and detach run-loop source on main actor. Coalesce refresh/re-target operations, cancel obsolete work and reject callbacks from older lifecycles. Transient focused-window read preserves last confirmed registration. Retry unavailable subscriptions on Space changes and application switches.

May cache unresolved app icons between renders. Invalidate unresolved result on app launch/activation. Notify presenter to refresh existing button even with unchanged inventory. Keep successful icons cached and check file stamps off main actor.

## Window height and native Fill

Only 200 ms window scan triggers height correction. Existing scan queue owns timer and CG snapshots. Existing serial AX worker uses latest valid snapshot and never replays superseded rows. Eligible window top is exactly visible work area top or that top plus visible panel height. Window bottom crosses panel top. Use current width for AXSize or preserve X and size for AXPosition. Validate the exact owning display, Desktop and window identity. Require successful AX prerequisites for each correction. No input observation, cooldown or audits of CG-negative windows. Preserve corrected frame on quit.

Start height polling when the first Desktop panel is shown. Coalesce visibility handoffs. Invalidate pending captures and AX work when the last shown panel hides. Stop after any pending show settles with every panel hidden.

Allow one height correction exception to input observation and direct input-state ownership rules. Read left mouse button state once at start of each 200 ms tick via `CGEventSource.buttonState(.combinedSessionState, button: .left)`. If down, return before any other tick work.

Bind timing and resource checks to exact Release revision. Use injected or external measurement tools. Verify focus and window inventory progression independently of window height correction.

## Inventory and action identity

For previously tracked native root, keep one in-flight movement operation and latest pending event. Reuse current CG capture if available. Otherwise query only that window description and current native parent. Use narrow visibility fallback for missing metadata. Preserve exact AX element, CG ID, PID, process generation, current root/layer/alpha guards, display-motion confirmation and independent title/minimize/creation handling. Never relabel full capture with newer timestamp. Share freshness across authoritative geometry writers, including older reads that would retire a record as foreign owner, child, absent root or different tab.

Window Space membership stays authoritative for confirmed transfers, including within one display. Ordinary and transfer queries share per-window freshness. Coalesce same identity and destination to one active and one latest pending query. Keep unrelated windows independent. New destination can supersede blocked old destination. Require tests for `A → B → A`, late ordinary and full reads, tab switch or child conversion after movement, and blocked work during relevant display change.

Matching frame or size doesn't establish two minimized windows are native tabs. Keep independent windows at startup. Retain positively observed tab membership and shadow evidence. Visible tear-out requires unambiguous old seat and replacement without its own independent seat. Minimized members never qualify as visible tear-outs. Keep physical seat tokens stable and CG IDs unique in ordered inventory.

Failed CoreGraphics capture means unknown for destructive decisions. Preserve AX-absent seats, histories, shadow evidence and cached handles until successful CG capture confirms absence. Positive AX updates may still land in that round, including unambiguous visible switch to previously observed tab member without its own independent seat. While CG unknown, geometry alone can't establish replacement. Distinguish successful empty capture from a failed one.

Application observer readiness requires application-level subscriptions in addition to allocated AX session. Retry temporary creation and registration failures on next applicable event using subscription backoff. Keep established window subscriptions. Reject stopped-generation results. Record unsupported notifications and retain supported subscriptions.

Open combined/overflow list invalidates rows and delayed actions on process, CG or action identity change, even if stable seat ID unchanged. Separate button's delayed file hover captures and validates original identity, allowing fresh hover after rejecting stale target. Title-only update may reuse rows. Preserve external titles literally, including exact `DeskMote`.

Tie command identity to accepted AX element when process reuses CG ID. Replacement element invalidates queued commands and keeps visual seat. Compare acquired AX target to captured element before sending command.

After restore, publish executor's confirmed exact focus to inventory when original action and identity remain current. Temporary AX read failure must not leave restored window inactive in click planner. This caused repeated activation on next Slack click, which should minimize. Verify restore then minimize without focus switch. Reject late focus from superseded commands.

Keep duplicate SkyLight activation out of restore. Deferred Chrome restore flash affected web content for one frame after animation. Frame stayed visible to WindowServer and native Dock control didn't flash. `window-restore` traces include minimized windows and hidden apps, action, native commands and related visibility/focus. Evidence does not establish a cause. Use that boundary when revisiting.

Use pointer actions for taskbar buttons and window lists. Right-click opens native context menu. Clicked list stays open until dismissal or deliberate action. Pointer exit uses existing grace period for hover and file-drag lists. Click cancels pending hover from other groups. Later hover can't replace clicked list.

Destructive tab inference and phantom cleanup need current native-root, raw-AX absence, subscription identity and AX/Space evidence. Failed read means unknown. Keep live minimized windows and windows on another Space. Minimized-at-startup window may be independent even if never seen visible. Preserve positively learned tab membership. Phantom cleanup also needs matching current sibling frame to avoid making unrelated window a shadow tab.

Close can supersede pending activation or minimization of same window. Coalesce repeated Close while accepted operation pending. Confirm helper activation against exact system-focused native window when verified host remains frontmost. Revalidate host generation and bundle origin.

At dequeue, check panel action against Space revision and visible window representative from original panel. Before native execution, discard commands that lost projection and clear pending feedback.

Within **Close all windows**, reuse the external projection during synchronous admission while inventory, display filter and Space inputs agree. Rebuild when utility state can affect visibility. Check exact identities and order for a 12-window batch and cancel queued actions when the panel invalidates.

Space notification cancels in-flight panel actions before next native effect and lets started calls drain. On confirmed new Space with partial window read, hide windows without confirmed membership. Keep prior confirmed membership for same parked window. Require fresh membership when replacement AX target inherits CG ID.

Save canonical app keys with same-boot window order. Rebuild app ranks from keys when new tracker assigns different seat serials. Keep existing missing-window grace and new-boot reset. Session-local serials cannot serve as persistent app identities.

## Verification and regression policy

Tests capture agreed behavior and independently observed reference scenarios. Change expectations only when requirements or verified reference behavior change.

For behavior changes, run the complete suite when authorized under Maintenance.

Keep fixture setup and test-only helpers in test sources. Replace external AX, WindowServer and app lookups at boundaries. Exercise production controllers and assert resulting state, requested operations or rendered content. Derive expectations independently of implementation. Isolate defaults for catalog fixtures. AppKit forwards unsupported synthetic Return or Space through responder chain and may beep. Test pointer path and native Search text behavior with injected or offscreen controls.

### Automated checks

Run verification commands above. CI runs full and base suites, checks deployment availability, builds arm64 Release products, verifies ZIP, signatures, identity, rights, deployment target and checksum. Preserve failed test and build logs. Use extended commands for coverage and constrained-executor regressions.

Use pinned Xcode for local builds and tests. Repeat automated native checks on test stands running supported macOS versions. Store DerivedData and XCTest runtime data where Xcode can access them. Background runner may be denied access to test bundle in protected Documents even if compilation succeeds.

Maintain coverage for these behaviors.

- Window identity, inventory admission, minimized/hidden retention, native tabs, activation, focus handoff, initial Accessibility authorization and operation-local AX refusals.
- Ordered window commands, cancellation between external operations, rapid minimize/activate replacement, independent close requests and in-flight command draining across runtime stop/restart. Assert external effects and published state.
- Background AX observer creation and registration, window discovery during registration, stop or window retirement/replacement during blocked call, subscription cleanup, and rejection of late callbacks from replaced session.
- Confirmed managed layout drives panel visibility. Missing layouts suspend affected projections. Test Desktop return during blocked membership read, typed diagnostic failures, stale results and quiet-state call counts.
- Current-Space filtering per display, removal of fullscreen window from former Desktop, shared Spaces, minimized-window membership retention, failed Space reads, coalesced background reads, stop/restart and manual order retention. Combined close covers visible-Space windows only. Display-only changes refresh affected window membership. Two offscreen presenters test both transfer directions. Rapid transfers coalesce. Stale reads can't overwrite current membership. Same-display geometry/title/focus changes trigger no extra Space reads.
- Native transient panels hide in Mission Control. Active Space type governs later panel visibility.
- No-screen startup, display disconnect/reconnect and distinct handling of missing display UUIDs. Replace native panel creation in lifecycle tests so no window appears.
- Bounded process-generation caching and cleanup after process termination.
- System-only initial permission prompt, waiting without guide or repeated prompt, late grants, grants during startup and quit before grant. Cover operation-local refusals and transient-install guides separately.
- Display attribution, topology changes, state-based fullscreen visibility and clearance for focused windows aligned to working-area top and entering panel.
- Separate labeled buttons, content-sized short captions including exact `.` reference, measured 74-point compressed width for long captions, pixel rounding, combining under crowding, expansion when space returns and accessible overflow.
- Whole-app group moves via dragged leading/trailing edge crossing neighbor midpoint. Test unequal widths, varied grab positions, stable repeated events, round trips without persistence, preserved member order, mouse-up outside and changes to windows/apps or width during drag.
- No hover popup for separate buttons. Icon/title lists for combined groups and overflow only.
- Popup dismissal on its own window losing focus, own-view pointer/drag presence, and stale focus notifications from replaced panels.
- Native AppKit context-menu items and dispatch, exact-window activate/close, Close all windows for combined group, and separate application Quit.
- File-drag hover activation, cancelled delays, stale targets, and list disposal.
- Detached AppKit rendering and input routing with injected popup presenter. Never display windows over user's desktop or request screen capture. Native mouse-tracking checks may attach views to panel never ordered on screen. Detached images check control geometry/content. Use offscreen WindowServer probes where supported to evaluate glass refraction and transparency.
- Native controls preserve icon/text alignment, neutral hover/active feedback, lower indicators, animation settling, Reduce Motion, transparent native list backgrounds, native table mouse tracking, pointer scrolling and exact-row close. Explicit caption line separators render as spaces on original single baseline. Measure width from visible text. Raster-compare LF, CRLF, CR and Unicode line/paragraph separators at 1x and 2x in both appearances. Preserve original title and Accessibility label. Independently compare caption pixels to native Auto Layout centerY reference at real 1x/2x backing scales, including truncation, fallback glyphs and color emoji. Separately assert shared visible panel center, including 30-point hit target. No whole-point rounding on Retina from native 1x grid rounding.
- Apply Windows state hierarchy to both AppKit appearances. Similar hover/active body fill, stronger active edge, stronger active-hover fill and darker held press. Active underline is 11 by 2 points with one-point bottom gap. Its horizontal center exactly matches icon center, even at 1x with left edge between pixels. Verify view/backing geometry and rendered icon/indicator centers at 1x and 2x. Half-pixel tolerance hides defect.
- Bottom-edge hit testing and hover at 1x and 2x, exact-window clicks, combined/overflow lists, file-hover activation, preserved horizontal gaps and outside-click cancellation. Raster-verify larger hit targets preserve 28-point visible buttons.
- Ordered common menu commands, installed-module sections, checked visibility toggles both ways, native-restored visibility, icon restoration and independent login/quit.
- Launch-at-login state, localization, pinned toolchain selection, release publication and artifact retention policy verification when changed.

Coverage identifies untested paths. Counts and percentages alone don't prove correctness. Automated tests cannot prove real Accessibility interoperability, native WindowServer animation or hot-plug behavior on every Mac.

### Main behavior integration

`TaskbarBehaviorTests` drives production presenter, runtime, planner, command queue, action executor and AX reader with stateful Accessibility, WindowServer and app boundaries. Covers minimize-to-restore without CG entry, exact group/list and file-hover activation, close/combined close, ordinary Quit, rejected identities, failed confirmations, cancellation during handle capture and persisted/cancelled group moves. Assert observed window state and resulting taskbar content. Keep real executor.

Replay repeated browser tab open/close titles and chat/application-name transitions through production runtime and presenter to native button captions and Accessibility labels. Drain queued updates without quiet interval. Assert each accepted title replaces previous title, with stable button identity and window order. Reader and inventory tests separately cover unread titles, known empty values and window replacement.

`WindowHeightFallbackTests` injects snapshots, AX operations and ticks for two vertical geometries, stale results, held reads, exact AX writes and progress from latest snapshot.

`ApplicationBehaviorTests` uses AppDelegate for first launch, late grants, reopen, continued operation after native refusal and explicit Quit. Replace native presentation and app/process operations. Never open windows, modify TCC, terminate other processes or change user's desktop in these checks. Keep runtime, panel orchestration and permission coordination real.

When changing these paths, prove regression test rejects missing action or write. Cover disconnected toggle/activate/close/reorder, omitted normal termination, unconditional command failure, skipped unminimize, skipped lift write and skipped reopen icon restoration. Compilation failure doesn't count. Restore implementation and run authorized verification.

Select `DeskMote.app` for coverage summaries. Exclude test sources and duplicate source copies from app metric. Assert end effect of each core flow. Aggregate line coverage can't establish this contract.

### Runtime behavior

Run the scenarios below yourself through automated test targets built from candidate source. Keep setup and assertions offscreen. Inject Accessibility, session and device state at system boundaries where possible. Use an offscreen test prototype on the isolated Mac test stand for native behavior and assert outcomes from programmatic system observations. Report any scenario that requires on-screen presentation as unverified. Investigate production with de-identified system observations and candidate tests. User manages DeskMote’s macOS Accessibility permission. Never ask for macOS Accessibility permission for Codex or its tools.

#### Window-manager behavior

| Scenario | Expected result |
| --- | --- |
| First launch | Native Accessibility prompt only. No DeskMote permission window, extra Dock presence or Screen Recording request. |
| Initial permission still missing | Waiting, denial and elapsed time trigger no guide or repeat system prompt. Late grant starts taskbar once without relaunch. Quit prevents delayed startup. |
| Transient installation | Show the installation guide. Initial permission waiting uses the native startup path. |
| Embedded helper application | Steam shows main app icon/group. Activate, minimize, restore and close target selected native window. Quit exits main app normally. No extra permission request. |
| Independent settings window | Terminal Profiles appears alongside main window and supports activate/close. Child modal sheet gets no separate button. |
| Running app without windows | No launcher or pinned button. |
| Several windows of one app | Separate labeled buttons while space remains, adjacent in stable discovery order. |
| Activate, minimize, restore, rename, close, create | Surviving siblings keep order. New window joins its app group. |
| Crowding and freeing space | Long buttons shrink to measured 74-point limit before combining. Short captions retain content-sized widths. Groups separate when space returns. |
| Group dragging and cancellation | Whole group stays inside 32-point bar even with pointer outside. Wide group swaps with narrow neighbor when its edge crosses neighbor midpoint, regardless of grabbed member or side. No independent member reordering. Release outside restores original order. |
| Separate-window click | Activate/restore exact window. Click active window to minimize. |
| Separate-window hover | Neutral Apple selection color in Windows button shape. Hover must not overpower active. Hover and active have similar fill. Active has stronger edge and 11-by-2-point underline. Active hover increases fill. Held press darkens it. Lower inactive dot stays 4 by 2. Both sit one point above button bottom. No solid accent-filled button or nested glass. Smooth transitions, immediate with Reduce Motion. No popup, tooltip, thumbnail or extra title. |
| Combined-group click/hover | Native Apple rows over public Liquid Glass. Keep 216-point width, 40-point rows, icon/title/close placement and window order. No captured window images. |
| Overflow | Icon/title list keeps remaining windows reachable. |
| Click outside a window list | Clicked list closes on its own panel's focus loss. Hover/drag lists use their own pointer-exit grace. Dismiss via AppKit focus and own-view events. |
| Individual context menu | Native macOS menu shows Close window then Quit. Close doesn't quit app. |
| Combined context menu | Native macOS menu: Close all windows, then Quit. Window actions affect the represented display's group. |
| Unsaved documents | Honor normal app confirmation. Quit never force-terminates target. |
| Finder file drag over a separate button | Restore/activate after delay. Early exit cancels. DeskMote neither accepts nor opens file. |
| Finder file drag over a combined button | Open icon/title list. Hovering row restores exact window for file drop. |
| Fixed bar geometry | Full display width, flush bottom, 32 points high. First button starts 10 points from left. |
| Pointer at the bottom display edge | Last screen pixel supports highlight, click, context menu and file hover, including combined/overflow. Visible buttons stay y=2, height=28. Extra two points serve interaction only. Horizontal gaps and empty taskbar remain background targets. |
| Retina, light/dark, accessibility display options | Geometry follows scale. System font and public Liquid Glass stay legible. |
| Background and menu-bar menus | Both keep Open at Login, Hide Status Bar Icon, available module sections and Quit. The background menu and overflow entry offer checked Transparent Taskbar immediately after Hide Status Bar Icon. |
| Hide status icon and restart | Icon hides while taskbar keeps running. Choice survives app restart and login/reboot. |
| Reopen the running app from Applications | Restore same status item and save visible state. No second taskbar instance or new document window. |
| Open the taskbar menu while the icon is hidden | Hide Status Bar Icon stays enabled and checked. Select to restore icon and clear checkmark, again to hide. Opening or refreshing menu alone preserves visibility. Open at Login and Quit stay independent. |
| Fill on both displays | Fill from green-button menu and configured title-bar double-click works on narrow windows and after restoring smaller size. If window top matches working-area top and overlaps panel, clear panel while preserving top, left and width. Same rule for move/resize entering that geometry. Quit preserves resulting size. |
| Two displays, Spaces and moving windows | Each bar shows current-Space windows on its display, including minimized windows assigned there. Exclude other Spaces, including fullscreen. Transfers both ways update destination button without waiting for periodic Space refresh. Unrelated buttons keep manual order. Switching back restores buttons in manual order. Grouping and close use only visible windows. |
| Mission Control from Desktop or fullscreen | Native AppKit transient-window behavior hides taskbar on both monitors. On exit, show on regular Desktops and keep hidden on fullscreen Spaces. No input observation. |
| Disconnect/reconnect, sleep/wake | No stale panels, duplicate buttons or inaccessible windows after attribution settles. |
| Fullscreen and Spaces transitions | Bar follows actual window/Space state and returns after transition. Cancel pending popups/actions. Brief appearance during transition animation is possible after removal of input-based prehiding. |
| Accessibility refused while running | The affected operation fails. Repeated refusals leave the app running and unread inventory retains its last confirmed entries. Identity and lifecycle checks still reject stale results. |
| Native Dock | Preserve its preferences and process. |

For production failures, record OS, scale, display arrangement, version, source revision, steps and observations.

#### Integration checks

| Scenario | Expected result |
| --- | --- |
| Start the base app with Accessibility and use the taskbar | Activate, minimize, restore and close work. Status menu has common commands only. |
| Open the full status menu | `Open at Login`, `Hide Status Bar Icon`, `Input` and `Quit` appear in order with specified separators. The `Input` header ignores clicks. |
| First launch and deny Accessibility when enabling Command Shift | Both input toggles initially unchecked. Denial keeps Command Shift unchecked and shortcut inactive. No Input Monitoring request. |
| Grant Accessibility and use `Use Shift–Command to Switch Input Sources` | Start succeeds, checkmark appears, chord switches configured sources. Disable stops action. |
| Toggle `Auto-Switch Scroll Direction` with an external mouse and trackpad | Enabled module selects direction as devices change. Disable stops updates. |
| Have the harness exercise restart and a logout/login cycle with `Open at Login` enabled. Set `Reopen windows when logging back in` to off during test-session setup. | DeskMote starts and restores enabled modules only. Checkmark tracks system login registration. |
| Select `Hide Status Bar Icon`, then reopen DeskMote | Single status icon returns. Taskbar remains available. |
| Use an offscreen harness to exercise both states of Finder File Creator, query commands for a disposable writable folder and check file creation. Report harness evidence separately from native registration and Finder menu presentation. The switch is under ⓘ in `System Settings → General → Login Items & Extensions → Extensions → By Category → File Providers`. | Two direct creation commands appear when enabled and disappear when disabled. `New Text Document` creates empty `New Text Document.txt`. `New Compressed (zipped) Folder` creates ZIP with empty folder. Neither opens a window or overwrites an existing item. |

### Accessory and embedded application admission

Run inventory lifecycle tests through production activation-policy gate. Standalone accessory bundle with standard Dashboard window remains eligible through seed, scan and launch retry. Embedded helper needs unique, current host identity from production ownership resolver. Replace only running-process, generation and signing boundaries in resolver tests. Cover canonical component containment, symlink escape, executable containment, missing/mismatched signers, ambiguous hosts and process replacement during verification. No application-name matching.

Verify same helper inventory through seed, scan and launch retry. Resolve ownership off main thread. Present host identity and retain helper PID/origin in records. Real presenter/runtime/planner/executor/AX reader must minimize and restore exact helper window, close only it, and send normal Quit once to current matching host. Changed host identity blocks Quit. Host termination retires helper inventory and observers. Host-frontmost polling refreshes helper focus without repeating signature checks. Never assign foreign AX elements to enumerating process. Unread ownership preserves prior inventory.

Exercise top-level nonmodal AXDialog settings windows with real AX reader and inventory filter. Show confirmed settings windows. Exclude modal, unread, nested and floating utility surfaces. Close/reopen tracked accessory window via existing observer, without app-only card or periodic-admission delay.

Mutation checks must detect removal of signer equality, path containment, host generation validation, dialog boundaries and native AX ownership filtering. Keep mutation copies outside release source. On the test stand, collect system window and Accessibility observations to verify native roles and accepted commands.

### Review regression coverage

Use production lifecycle controllers, injected AX sessions and monotonic clock. Keep test views offscreen and live Accessibility permission intact.

- Cover height poller's held read, failed captures, stale proof, stop/restart and progress from latest snapshot. Keep independent observer and focus tests for inventory.
- Assert zero fast per-window queries in long-settled session. Fast probes then include only transitioning windows and expire after response interval. Verify event-driven refresh and fallback discovery of external geometry changes with fake clock and probe call counts.
- On last window close, retain app observer without synthetic card. Process churn releases mutation generations. Late response from old process cannot consume replacement's in-flight read.
- Verify unresolved icon lookup retries on launch and activation, renders reuse cache, resolver lifetime stays independent of notifications, and icon recovery refreshes existing button without inventory update.

Constrained Swift-executor pass covers geometry observation, height adjustment and icons. Keep coverage for window order, native tabs, actions, rendering, display attribution, initial Accessibility authorization and operation-local AX refusals.

### Review regression boundaries

Hold second app's periodic AX read. Verify first app's ready title is published and its next event completes before releasing second reader. Keep unread, stale-token, generation-replacement and stop coverage. Count running-app enumeration across ownership batch with multiple helpers and missing PID. Expect one candidate snapshot. Host-generation changes and signature failures still reject bindings. Cancelled batch must neither enumerate nor check signatures.

Block one subscription removal, queue more, stop observer and restart with fresh session. After admitted call drains, no further removal targets old session. Live retirement unsubscribes normally. Repeatedly retire phantom-held seats while process survives. Verify independent minimized startup windows keep seats.

Space observation tests must prove off-main layout and membership reads, independent panel visibility and rejection of earlier lifecycle and Space generation results.

Move group repeatedly within one insertion slot. Assert no repeated icon/content work for unchanged content. Scroll long native list through small viewport. Verify bounded row reuse and exact activate/close targets. Cancel file-hover activation when row leaves viewport. Test pointer activation, title-only refresh, rendered geometry and disposal on native cells from table without eager row storage.

Keep production-reconcile tests for overlapping independent windows, independent window entering vacated frame, same-size minimized startup windows, positively observed native tab switched and minimized after move, visible tear-out and failed versus successful-empty CG captures. Failed capture must preserve cached handles and old histories while accepting positive AX changes. Include new window at retained window's old frame and known tab switch keeping original seat through CG recovery.

Observer tests cover nil factory recovery, transient application-level registration, already-registered and unsupported responses, retention of established window subscriptions and stop during blocked recovery. Unsupported must neither trigger an immediate-retry loop nor establish complete event coverage.

For list identity, open combined and overflow lists. Change CG/action target or process generation while keeping seat ID. Assert dismissal and cancellation of stale file-hover and row actions. Reopen targets replacement. Title-only update stays open and actionable. Reject separate button's stale pending file hover and allow fresh hover on replacement. For order persistence, use two real tracker lifecycles with different seat allocation histories. Cover empty/partial startup snapshots, identity learning without reorder, direct return after absence grace without intermediate sync and new boot. Verify external window titled DeskMote keeps title through real presentation.

Review fixes also cover independent off-Space windows sharing frame under existing-sibling and new-sibling admission order, unknown and stale AX/Space/session evidence, minimized-at-startup omissions and return without false tab learning, and positive dormant native-tab controls. Drive existing bounded background probe path, including process replacement during read.

Hold activation and minimization before external effect. Send Close for same window. Verify only replacement close executes after admitted call drains. Duplicate Close retains original accepted operation. Confirm helper activation and restoration via production executor return value and native state. Periodic feedback reconciliation must not mask false result.

Clicked combined and overflow lists survive pointer exit without focus loss. Hover and file-drag lists keep exit grace. Group click cancels previous group's delayed hover. Further hover cannot replace clicked list. Preserve native focus-loss dismissal and exact row actions.

Keep panels hidden when the active Space or the physical display binding is unconfirmed.

### Custom root discovery

Exercise production AX reader and inventory admission for successful empty AXWindows list with separately published focused/main elements, merged duplicates, foreign owners and whole-list failures. Cover seed, scan and launch retry for substantive AXUnknown roots. Require same-owner normal-layer native parent zero and confirmed nonmodal application parent. Keep child, modal, unknown-parent, utility, transparent and undersized rejections. New untitled roots need exact focus. Admitted root still updates confirmed minimized state after focus loss.

Keep two overlapping independent custom roots through repeated focus changes without token transfer or tab history. Delay old inventory after focus read. Commit newer focused-window result. Verify eligibility and active state before releasing trailing inventory. Convert root to native child with AX success or unread. Remove independent seat without tombstone, retain it if native parent data missing, and allow detached root to return. Verify exact minimize, restore and close via production executor without sibling changes.

These tests and offscreen native WindowServer parent probe establish generic mechanism. Establish native behavior from system window and Accessibility observations on the test stand. Correlate PID and window ID with source SHA, discovery path and observed commands.
