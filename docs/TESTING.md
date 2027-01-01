# Testing PrintGlance

Run `make test` for the current totals. XCTest covers the app in `Tests/PrintGlanceTests` and Python’s unittest covers the feed in `Tests/Feed`. The suites use loopback and temporary storage. They leave the Mac's preferences, Notification Center and real printers alone. How the app works is in [ARCHITECTURE.md](ARCHITECTURE.md).

## Running

```bash
make test
```

That runs `swift test` and then the feed's tests. On a Mac whose `xcode-select` points at the Command Line Tools (no XCTest, no SwiftUI macros), bare `swift test` fails; the Makefile sets `DEVELOPER_DIR` to Xcode. CI runs both on every pull request (`.github/workflows/test.yml`).

Pull request CI also runs all five [offscreen UI checks](../.cursor/skills/verify-printglance/SKILL.md). Its `printglance-ui` artifact includes each check’s environment report and test log, the render log and light and dark PNGs of the printing card. Each named test must pass. CI and the verification script set `PG_REQUIRE_HARNESS=1` to fail if macOS cannot expose the accessibility tree. With the same flag, a missing loopback TLS broker fails the wire tests instead of skipping them.

One Swift class or test:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter GlanceModelTests
```

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter "SetupScreenTests/testConnectingWelcomesAfterThePrinterAnswers"
```

The feed alone (the repo `.venv` has paho-mqtt; system `python3` skips the two paho tests):

```bash
.venv/bin/python -m unittest discover -s Tests/Feed -v
```

Pictures of every card, menu bar, list, history, and setup state in light and dark, for looking at, not asserting:

```bash
PG_RENDER_DIR=/tmp/pg-renders make test
```

## Layers

| Layer | Files | What it proves | Speed |
|---|---|---|---|
| **Parsing and presentation** (pure functions) | `CardPresentationTests`, `PrintDocTests`, `PrepareAmsHmsTests`, `BambuSnapshotTests`, `FilamentAlertTests`, `RunoutTrackerTests`, `OverrunTests`, `ComingOffTests`, `PrintNotifyTests`, `JobLogTests`, `AppUpdateTests`, `PrinterDiscoveryTests`, `SetupFlowTests`, `MenuBarHugTests`, `MQTT311ClientTests`, `AccessCodeStoreTests`, `SavedPrintersTests`, `PhoneGlanceTests`, `BambuCodeListTests`, `MenuBarIconTests` | Each report field becomes the right row; each row becomes the right words; each rule (ranking, notifications, runout, history, quiet hours, backoff, the hidden menu bar icon) decides right, with fixed `now`, `Calendar`, and `Locale`. | ms |
| **Workflows** (`GlanceModel` with fakes) | `GlanceModelTests`, `SetupWorkflowTests`, `MenuBarIconModelTests`, `PhoneModelTests` (the iPhone app's screen, with a fake look and search) | The app as a whole: adding a printer dials it with the code, a report becomes the card and menu bar, a rejected code retries without searching, a printer that moved is found and its new IP saved only once it answers, removing and editing printers, every notification and its identifier, history files, the setup window's connect/fail/retry/cancel/edit. | ms; a few wait for the real 1 s backoff |
| **Wire** (real `MQTT311Client`, real TLS on loopback) | `MQTTWireTests` | The exact bytes of CONNECT, SUBSCRIBE, PUBLISH; CONNACK codes, invalid or repeated acknowledgments, messages before acknowledgment, field limits, keep-alive replies and timeouts, refused ports, frame reassembly across reads and in one read; 150 KB reports; QoS 1; hostile frames (garbage lengths, packets over 4 MB, topics longer than their packet, truncated packets, non-UTF-8 topics, unknown packet types); a disconnect or replaced socket staying silent. | ~6 s |
| **UI** (SwiftUI read through accessibility) | `UI/CardScreenTests`, `UI/PanelScreenTests`, `UI/SetupScreenTests`, `UI/LayoutTests`, `PhoneGlanceTests.testCardReadsInOrder` | What a person sees and can do in each state: exact text in reading order, which buttons exist and are enabled, VoiceOver names for every control, no `Optional(…)` leaking into text, pressing buttons and typing into fields, the full setup flow driven through the window, size limits for small displays and long names. | ~4 s |
| **Security and privacy** | `SecurityTests`, `UpdateCheckTests`, `AppInstallerTests`, parts of `MQTTWireTests` | The access code only ever travels as the MQTT password (never in the log, client ID, notifications, or publishes); the app only ever publishes `pushall`; outbound URLs carry no serial; updates download only from `https://github.com`; an update installs only if the shipped key signed those exact bytes and it holds this app at a newer version, with the real unzip and swap in a scratch folder; seeded fuzzing of reports, error codes, and discovery packets never crashes or prints an optional. | ~0.5 s |
| **Shipping** | `ShippingTests` | `Info.plist` keys the app relies on; README promises (four printers on Mac and iPhone, widget refresh requests, supported model families, serial mismatch guidance, **Open at login**, 50 jobs, 20%, 5%, the Quiet Hours and Finishing Soon choices, finishing soon coming again only 10 minutes above the choice, Look Up on notices, 2-minute network settle, stage words, the paused example, the no-code pause notice and the minute a message must stand, the lost-connection wording, the Offline words for a printer that sends no state, "only fetches GitHub", Command-drag, **Compact Menu Bar Icon**, the hidden-icon notice said once, reopening showing the card) checked against the constants and functions that keep them. | ms |
| **Renders** | `RenderStatesTests` | PNGs of every state, skipped unless `PG_RENDER_DIR` is set. | — |
| **Python feed** | `Tests/Feed/test_feed.py` | Merging, rows, AMS across units, job names, hostile numbers and nesting, the snapshot cache under threads, the read-only MQTT callbacks, the HTTP endpoints and token, the localhost default and LAN warning, idle timeouts, `/print.json` never carrying the serial, IP, or code, `bambu.self_test()`. | ~0.8 s |

## Test doubles and helpers

All in `Tests/PrintGlanceTests/Support`.

| Helper | Use it for |
|---|---|
| `ModelHarness(self, saved:, connectTimeout:)` | A `GlanceModel` wired to fakes with its own preferences domain, history file, and log. `add(_:)` saves printers like the setup window and returns their connections; `relaunch()` builds a new model over the same storage; `row(serial)`, `doc`, `logText`, `jobsURL`. `model.tick(now:)` runs the 5-second tick at a time the test picks, so asking a silent printer again is tested without waiting. `start()` is never called (it touches Notification Center's delegate, GitHub, and NSWorkspace). Its update checks (`checkForUpdate()`) reach `StubGitHub`, as version `ModelHarness.version`; its installer trusts only `signingKey` and replaces `appURL` in its own folder. |
| `FakeMQTT` | One printer connection. The test plays the printer: `accept()` (CONNACK 0), `report([...])` (one `{"print": …}` message), `send(Data)` (raw bytes), `drop("MQTT CONNACK 5")`. Records `dials`, `subscriptions`, `publishes`, `disconnects`. |
| `FakePrinters` | Every connection the model opened; `latest(serial)` finds the newest for a printer. Saving settings opens new ones. |
| `NotificationLog` | Records what the model asked of Notification Center as plain values (`posted` with id, title, subtitle, body, serial, thread, trigger delay or calendar date; `cancelled` pending; `removed` delivered; `permissionRequests`); set `denied` to simulate notifications off. |
| `FakeNetwork` | What discovery finds (`hits`) and how often it searched (`scans`). |
| `Report` | Bambu `print` payloads: `running(...)`, `state("FINISH")`, `ams(remain:)`. Combine with `.merging(...)`. |
| `FakeBroker` | A TLS MQTT broker on `127.0.0.1` with a self-signed certificate generated by `/usr/bin/openssl` and imported in memory only (needs macOS 15; nothing is written to a keychain or the repo). Records client packets, sends bytes as separate TLS records, hangs up. |
| `StubGitHub` | GitHub's release API for `AppUpdateChecker` and the harness model: `reply(status, body)`, `serve(url, status:, data)` for a release's downloads, `requests`, `reset()` (offline). `session()` sends every request to it. Reset it in `tearDown`. |
| `FakeRelease` | A pretend release: `app(at:version:)` writes the least of a PrintGlance bundle, `zip(...)` packs like `make zip`, `sign(_:with:)` writes the `.sig` text, `json(tag)` is GitHub's answer. `ModelHarness.installApp()` puts the app where its installer looks, `publish(tag)` serves a signed release, and `reopened` records the quit-and-reopen the model asked for. |
| `ClientEvents` | Collects an `MQTT311Client`'s callbacks and spins the main run loop until a condition holds. |
| `Screen(view)` | Renders a SwiftUI view in an offscreen window and reads its accessibility tree: `texts` (static text in reading order), `controls`, `find(label)`, `control(label)`, `has(text)`, `press(label)`, `type(text, into: label)`, `size`. SwiftUI only builds the tree once an assistive app asks; `Screen` sets the private `AXEnhancedUserInterface` flag the way VoiceOver does, and skips if a future macOS drops it unless `PG_REQUIRE_HARNESS=1` is set. Typing goes through the field editor because setting the accessibility value never reaches SwiftUI's binding. |
| `assertReadsWell(screen)` | Every control has a VoiceOver name, no unnamed images, no `Optional(` in any text. Call it on every screen you build. |
| `Rows` | Printer rows in every state (`printing`, `starting`, `paused`, `failed`, `finished`, `idle`, `offline(was:)`), AMS layouts up to four units plus HT and two externals, and `card(row)` laid out like the panel. |
| `Fuzz`, `SplitMix64` | Seeded random reports and strings, so a failure reproduces from its seed. |
| `scratchDefaults()`, `scratchDirectory()` | A preferences suite with an absolute path inside a temporary directory, or a temporary directory. Teardown removes both. Named suites can leave empty files in the user’s Preferences folder. |
| `eventually { … }` | Polls a main-actor condition for up to 3 s, for work the model does in tasks (rediscovery, backoff, permission). |
| `Counter` | A count a polling closure can read; Swift 6 won't let a `@MainActor` closure capture a `var`. |

## Rules

- **Never touch `UserDefaults.standard`, `~/Library`, or the Keychain's real items.** Use `scratchDefaults()`, `scratchDirectory()`, and `ModelHarness`. `SavedPrinters.load` reads the Keychain for rows with an empty access code; give test printers a code or an empty serial. Migration tests pass an isolated `keychainService` to `SavedPrinters.load`.
- **Never call `UNUserNotificationCenter.current()`.** It traps in a test process (no app bundle). Inject a `Notifier`.
- **No network except loopback.** Don't call `PrinterDiscovery.scan()`, `SetupFlow.scan()` without a fake `discover`, `SetupWindow.show`, or `GlanceModel.start()`.
- **Don't press buttons with side effects outside the app** in UI tests: **Look up** opens the browser, **Add Printer** and **Update Access Code…** open the setup window and scan the Wi-Fi, **Remove…** shows a modal alert, the **More** menu opens a modal menu, **Open System Settings** opens System Settings.
- **Keep `openAtLogin` false** before calling `SetupFlow.finish()`: true registers the test runner as a login item.
- **No dependence on the clock, time zone, or locale.** Pass `now`, `Calendar`, and `Locale` to pure functions. Views format with the Mac's locale, so UI tests match clock text by prefix ("Last update ") or use rows whose `eta` is already a string.
- **Prefer exact expectations.** Assert the whole reading order (`XCTAssertEqual(s.texts, [...])`) where the state is fixed; it catches extra and missing lines.
- **Waits:** use `eventually` with a condition, never a bare sleep to "let things settle". The few fixed sleeps check that something does *not* happen and sit well inside the window that matters (e.g. 1.5 s against a 1 s redial).
- **Fuzzing is seeded.** Change the seed only on purpose; a failure must reproduce.
- **Swift 6.1 in CI.** CI builds with Xcode 16.4, older than a current Mac. Avoid capturing `var`s in `@MainActor` or `@Sendable` closures (use `Counter` or a reference type), and expect the PR's CI to be the real check for concurrency diagnostics.

## Coverage map

| Feature | Tests |
|---|---|
| Report parsing: state, Starting detection, stage words, progress, ETA, job label, temperatures, dual nozzle | `PrintDocTests`, `PrepareAmsHmsTests` |
| Merge semantics (deltas, nested objects, job change) | `PrepareAmsHmsTests.testNestedObjectsMergeKeyByKey`, `PrintDocTests.testMergeClearsLayerOnNewJob`, `GlanceModelTests.testPartialReports…`, `…testANewJobDropsTheOldLayerCount` |
| AMS slots, units, HT, external spools (no percent, an empty holder left out), humidity, filament names, colors | `PrepareAmsHmsTests` (`…testExternalSpoolsHaveNoPercentAndEmptyHoldersAreLeftOut`), `FilamentAlertTests`, `CardScreenTests.testIdle…` |
| Online/offline/stale/grace/sleep | `BambuSnapshotTests`, `GlanceModelTests.testSleepKeepsTheCardButOnlyAFreshActiveStateRestartsTiming`, `…testAPrintThatFinishedWhileOfflineStillNotifiesWithoutAnEndTime`, `GlanceModelTests.testDroppedPrinterKeepsItsProgressThroughTheGrace`, `CardScreenTests.testOffline…` |
| Menu bar title, icon, accessibility label | `PrintDocTests`, `CardScreenTests.testMenuBarItemReadsAsOneSentence`, `LayoutTests.testMenuBarTitleKeepsItsWidthAsThePercentGrows` |
| Menu bar when it's full: the compact icon and its preference, the tooltip's words, the hidden-icon rule, the notice's words and buttons and its once-ever flag, reports arriving while it is open, the card window on reopen, the welcome step's Command-drag line | `MenuBarIconTests`, `MenuBarIconModelTests`, `CardScreenTests.testCompactMenuBarItemDrawsNoTextButSaysTheSameSentence`, `PanelScreenTests.testTheCardWindowStartsOnAClickedNotificationsPrinter`, `SetupScreenTests.testConnectingWelcomesAfterThePrinterAnswers`, `ShippingTests.testCommandDrag…`, `…testCompactMenuBarIcon…`, `…testAHiddenIcon…` |
| Menu bar ranking and focus | `PrintDocTests.testDisplayRowRanksWhoNeedsYou`, `GlanceModelTests.testMenuBarShowsThePausedPrinter…`, `…testClickingAPrinterFocuses…`, `PanelScreenTests.testPrintingCardWithTheListAndSwitchingPrinters` |
| Connecting, handshake, read-only | `GlanceModelTests` (first section), `MQTTWireTests`, `SecurityTests.testOnlyEverAsksForAFullReport` |
| A printer that takes the connection but sends no state: asked again with the same `pushall`, 10 s, then 30, 60, 120 s, then every 5 minutes, never once it has sent its state, and the schedule starts over each session; deltas keep a state; once asked again it reads Offline with its own sentence and `wifi.slash`, not "switched off", and until then a healthy printer's row and the menu bar don't move | `BambuSnapshotTests.testAskingAgainBacksOffAndStopsOnceTheStateArrives`, `…testTheCardSaysNoStateOnlyAfterAskingAgain`, `…testDeltasWithoutAStateKeepTheLastOne`, `GlanceModelTests` ("A printer that sends no state"), `PrintDocTests.testOfflineDetailForAPrinterThatSendsNoState`, `CardScreenTests.testAPrinterThatSendsNoStateSaysSoNotSwitchedOff`, `SecurityTests.testOnlyEverAsksForAFullReport`, `ShippingTests.testOfflineMenuBarAndWords` |
| Rejected code, timeout, refused, backoff | `GlanceModelTests` ("Losing the printer"), `MQTT311ClientTests`, `MQTTWireTests`, `PanelScreenTests.testRejectedCode…`, `CardScreenTests.testRejectedCodeOffersToUpdateIt` |
| MQTT keep-alive and timeout on a loopback broker with a half-second ping interval | `MQTTWireTests.testPingsAnsweredKeepTheLinkAndUnansweredOnesDropIt` |
| Discovery replies must name the address that sent them | `PrinterDiscoveryTests.testLocationMustMatchTheSenderOnTheLAN` |
| Rediscovery at a new IP, candidate commit/revert, edit pause | `GlanceModelTests.testPrinterThatMoved…`, `…testANewAddressThatFails…`, `…testEditingAPrinterPausesRediscovery`, `…testReconnectDuringTheSearchIsNotRedialed`, `SetupWorkflowTests.testEditingPausesRediscovery…`, `PrinterDiscoveryTests` |
| Saved printers: cap, edit, focus, migration, Keychain | `SavedPrintersTests`, `AccessCodeStoreTests`, `PrintDocTests.testMigrateSingularSettings`, `…testReplacingOntoExistingSerial…` |
| Setup window | `SetupFlowTests`, `SetupWorkflowTests`, `SetupScreenTests` |
| Notifications: finish, fail, pause, lost connection, dedupe, permission, quiet hours, network settle, click | `PrintNotifyTests`, `GlanceModelTests` ("Notifications"), `ComingOffTests.testQuietHours…` |
| Finishing soon, including time left that runs fast or slow after a speed change | `ComingOffTests`, `GlanceModelTests.testFinishingSoon…`, `…testLeadTime…` |
| Finish time: learned lateness | `OverrunTests`, `GlanceModelTests.testLearnedLateness…` |
| Partially damaged saved data | `ComingOffTests.testASavedFireTimeThatDoesntReadCostsOnlyThatJob`, `OverrunTests.testOnlyValidSavedMeasurementsCount`, `FilamentAlertTests.testASavedNoticeNextToOneThatDoesntReadStaysSent`, `RunoutTrackerTests.testOneBadPrintLeavesTheOthers`, `…testImplausibleSpoolAndPaceValuesCannotBreakTheNextReport` |
| Low filament and runout | `FilamentAlertTests`, `RunoutTrackerTests`, `GlanceModelTests.testLowFilament…`, `…testFallingSpool…`, `CardScreenTests.testRunoutLineUnderTheBar` |
| Error codes, reasons, lookup URLs | `PrepareAmsHmsTests`, `BambuCodeListTests` (Bambu Studio's lists, made up in a scratch folder), `CardScreenTests.testPaused…`, `…testFailed`, `SecurityTests.testErrorLookupSendsOnlyTheModelPrefix`, `SecurityTests.testRandomErrorCodesNeverCrash` |
| A message the printer was already showing a minute before a pause or failure, even on an idle printer before the print, doesn't explain it; one new with the stop, or in the minute before, does; a printer first seen stopped shows its first code; a pause with no code says it was probably paused by hand | `BambuSnapshotTests` ("HMS messages that were already showing", with fixed times, through notices and History), `PrepareAmsHmsTests.testTheStopsCodeSkipsMessagesThatStoodThroughThePrint`, `…testAStopWithNoCodeSaysWhatThatMostLikelyMeans`, `GlanceModelTests.testAPauseWithNoCodeSaysItWasProbablyPausedByHand`, `…testAMessageListedJustBeforeThePauseExplainsIt`, `…testAPrinterFirstSeenPausedShowsItsFirstMessage`, `ShippingTests.testAStopIsntBlamedOnAStandingMessageAsTheREADMESays` |
| History, CSV, Clear History, recovery from damaged rows and unreadable files | `JobLogTests`, `GlanceModelTests.testHistoryRecoveryRetriesTheBackupAndLogsNoPrintDetails`, `…testAReadFailureNeverReplacesValidHistoryEvenIfAccessReturns`, `…testFinishedPrintIsLogged…`, `…testClearingHistoryForgetsPastPrintsOnDisk`, `…testExportWritesCSV`, `PanelScreenTests` (History), `ShippingTests.testClearHistoryKeepsAPrintInProgress`, `LayoutTests.testHistoryScrollsInsteadOfGrowing` |
| `printers.json` for other apps: entries, a start only for a print seen from its start, no percent on an external spool and no entry for an empty holder, per-printer report times, unchanged idle reports, Offline through reconnect and relaunch until the printer confirms its state, failed writes logged once and retried, a missing folder made again | `PrinterFileTests` (`…testStartedAtOnlyWhenPrintGlanceSawThePrintBegin`, `…testExternalSpoolsHaveNoPercentAndAnEmptyHolderIsLeftOut`), `PrinterFileModelTests` (`…testOnlyAPrintSeenFromItsStartHasAStartTime`, `…testIdleReportsRenewTheDateButTicksAndOtherPrintersCannot`, `…testAConnectionGapNeedsANewStateEvenDuringTheCardsGrace`) |
| The log's launch line | `ShippingTests.testLaunchLineNamesVersionBuildAndCopy` |
| Update check | `AppUpdateTests`, `UpdateCheckTests`, `SecurityTests.testUpdate…` |
| Installing an update | `AppInstallerTests`, `UpdateCheckTests.testDownload…`, `PanelScreenTests.testUpdateAvailable…`, `…testAReleaseSignedWithAnotherKey…`, `SecurityTests.testInstallTrustsOnlyTheShippedSigningKey` |
| Panel sizing math | `MenuBarHugTests`, `LayoutTests` |
| Accessibility | Every `UI/` test via `assertReadsWell`; `CardScreenTests.testPrinterListRowsSayStateAndProgress` |
| README and Info.plist | `ShippingTests` |
| Hostile input | `SecurityTests` (fuzzing), `MQTTWireTests` (frames, oversized packets), `GlanceModelTests.testGarbageMessagesChangeNothing`, `PrepareAmsHmsTests.testHostileNumbersDoNotTrap`, Python `ActiveFilamentTests.test_garbage_shapes_do_not_raise`, `PrinterRowTests.test_infinite_and_huge_numbers…`, `MqttCallbackTests.test_message_ignores_bad_payloads` |
| Job names (extensions, slicer suffixes) | `PrintDocTests.testJobLabel…`, Python `JobLabelTests` |
| Feed parser matches the app (job label, second AMS tray, 30-day remaining cap, Starting state) | `ParserParityTests`, Python `ParserParityTests` in `test_parser_parity.py`, fixture `Tests/PrintGlanceTests/Fixtures/parser-parity.json`. Both suites require at least 12 uniquely named cases, a typed expectation per case and coverage of all four checks. |
| Feed exposure: bind address, token, idle timeout, `Server` header, no secrets in responses | Python `BindTests`, `HttpTests` |
| iPhone app and widget: one look (pushall only, once more half way through the wait when no state comes, own client ID, timeout, rejected code), the search (subnet, serial-shaped names, certificate read over real TLS with nothing sent, picking a printer drops another's code, saved printers marked Added, one new printer filling the form), the access code hint matching the Mac's, the Connect, Save, Remove, and four-printer alerts, Paused orange and Failed red, asking every printer at once, App Group statuses for several printers, ranking cards like the menu bar, widget words, timeline, the widget not asking a printer the app just asked, card; the app screen: Add Printer on first launch, Connect adding a printer only once it answers and nothing after Cancel, Save then asking once the sheet has gone, Remove dropping the status, pull to refresh and coming to the front | `PhoneGlanceTests`, `PhoneModelTests`; CI builds `iOS/` for the simulator |

## What isn't automated

Run these by hand before a release, or when touching the area. Ask the owner before launching a build: it connects to their real printers, and the installed copy is running (`LSMultipleInstancesProhibited`). Never run `make install` without asking; it rewrites saved printers from `.env`. To try a build, quit the installed app (`osascript -e 'tell application id "local.PrintGlance" to quit'`), `make app`, and `open dist/PrintGlance.app`.

| Check | Why it can't be automated here |
|---|---|
| The menu bar item appears, sits right of the front app's menus, and opens the panel on click | `MenuBarExtra` needs a real status bar; `performClick` doesn't open a window-style extra on macOS 27, and computer-use tools can't target a menu-bar-only app. |
| The panel hugs the card: no clear band, shrinks when the card shrinks (e.g. close History), keeps its top-right corner | Only real clicks show the timing (a debug hook that opens the panel without making it key hid this bug once). |
| **More** menu: every item, Settings > Notifications toggles persist, the Print Finishing Soon and Quiet Hours pickers reflect saved choices, Check for Updates, About, Quit | Opening the menu is modal. |
| Overflow **Edit…/Remove…** context menu on list rows, the Remove confirmation | Context menus and `NSAlert` are modal. |
| First launch: Add Printer window opens; Local Network prompt; notification prompt after Done; Open at Login (and Login Items approval) | System prompts and `SMAppService` need a signed app bundle. |
| A real print: progress, Starting stages with heaters, pause with a real HMS code and **Look up**, the paused notice's **Look Up** button, finish notification, Quiet Hours delay | Needs a printer; the fakes are modeled on captured reports. Notification Center traps without an app bundle, so the button's handler only runs in the app. |
| Sleep and wake mid-print, Wi-Fi off/on (no Lost Connection notice from the Mac's own drop), printer moved to a new IP | Needs real power and network events. |
| `PrinterDiscovery.scan` on a real Wi-Fi, including while Bambu Studio holds UDP 2021 | Real multicast sockets. |
| **Update available** and **Download PrintGlance x.y.z** | `GlanceModel.availableUpdate` is set only from `start()`. `UpdateCheckTests` covers the checker itself. |
| Installing a real release over the app in Applications, and the quit and reopen | Needs a signed release and the running app. Checked by hand on 2026-11-17 on macOS 27.2: a 1.5.90 test build in `/Applications/PrintGlance Test.app`, pointed at a local server, installed a 1.5.91 zip signed with the real key. It kept its name, quit, and reopened within a second. The new copy had no quarantine flag, macOS logged no App Management request, and it reconnected to both printers. Then the same as a real download: a zip marked as a Safari download, unzipped in Downloads, approved with **Open Anyway**, and dragged into Applications with Finder (quarantine `01c3`). It updated the same way, with no prompt, and the new copy had no quarantine flag. Opened straight from Downloads, macOS ran it translocated, and **Update available** fell back to the browser download. |
| Gatekeeper on the downloaded zip, notarization | Needs the owner's Developer ID and Apple's notary service. `make sign-release` checks it on every release before the upload: a fresh copy from the final zip must pass `stapler validate` and `spctl` as a notarized Developer ID app. `make notarize` runs the same check on a local build. |
| **Compact** in **Settings > General**, and the tooltip on hover | The menu is modal, and hover needs a real pointer. Checked on 2026-12-08 on macOS 27.2 with a build that logged: compact, the item's status bar window is 34 pt wide (an `NSStatusItem.squareLength` item with the same symbol: 38 pt; with the percent and finish time: 117–181 pt), and the button's `AXHelp` reads "PrintGlance: …" in both modes and follows the percent. The menu item itself and hovering weren't tried. |
| Opening PrintGlance from Spotlight or Finder with a printer set up shows the card window in front; ⌘W and Esc close it; **…** and History work in it | Needs real activation and clicks. Checked on 2026-12-08 with `open dist/PrintGlance.app` while the Mac was locked, so the app couldn't come to the front: the window opened at the card's size (content 248 × 244), with both printers listed, switched printers on a press, closed without quitting, and opened again in the same place. |
| The hidden-icon notice: once ever, a minute after the icon is hidden for lack of room, never for a full-screen app or a locked screen | Needs a full menu bar and a minute. Checked on 2026-12-08 with a helper app that filled the menu bar: on the locked Mac, 3 minutes hidden logged nothing. With the lock check bypassed in a temporary build, both log lines came 63 s after launch, the alert had the expected words and **OK**, **Open Menu Bar Settings**, **Use Compact Icon**, and **Use Compact Icon** turned the compact icon on and the icon came back (34 pt fit where 181 pt didn't). A relaunch, hidden again, logged the judgment and showed no second alert. A full-screen app was measured before the rule was written (icon hidden, Finder's desktop gone), not with it; a menu bar set to hide, two displays, and a real Command-drag weren't tried. |
| The icon keeps its place after a relaunch and an update | Needs the real menu bar. On macOS 27.2 it came back in the same slot across a dozen relaunches, including a `dist/` build; `NSStatusItem Preferred Position Item-0` didn't move it. A Command-drag, then relaunch, wasn't tried. |
| **Clear History…** asks first, and **Cancel** keeps the list | The confirmation is a modal `NSAlert`. `PanelScreenTests` presses the button with a stand-in action; `GlanceModelTests` covers the clearing. |

**iPhone app and widget.** `make test` covers the shared logic. CI builds both iOS targets for the simulator without signing them.

Run `python3 scripts/fake-printer.py` on the Mac for a simulated printer. Build the `PrintGlance` target for a simulator. In Add Printer, enter `127.0.0.1` as the IP address and use a made-up serial and code. The simulator can reach the Mac's localhost. The automatic search can still run on the local network, so enter the address manually. Pass `PAUSE`, `PREPARE`, `FAILED`, `FINISH` or `IDLE` to try other states. With `--ignore-first-pushall`, the first request on each connection gets a delta without a state.

Earlier simulator checks covered Connect, the card, small and medium widgets fetching on their own, Paused and Finished, light and dark. A build signed with a free Personal Team keeps the App Group on both targets and installs and opens on an iPhone. The search, run in the simulator on the owner's Wi-Fi, found exactly the two printers the Mac app watches. The app and a medium widget both showed live readings for the two printers. The app uses saved order and the widget uses the menu bar's ranking.

The following checks are still open. A countdown can change from cached data. To confirm an independent widget refresh, look for a newer reading while the app stays in the background.

| Check | Why it can't be automated here |
|---|---|
| On a real iPhone, allow Local Network access when Add Printer first searches, then check that the widget can fetch a new reading on its own | The simulator skips the Local Network prompt. A shared App Group lets the widget display readings saved by the app even if the widget can't reach the printer. |
| Lock Screen sizes (circular, rectangular, inline) | The simulator's Lock Screen editor didn't open from a tap; they build but haven't been seen. |
| How often iOS reloads the widget during a print and while idle | Tests cover the requested times. Observing WidgetKit's actual schedule takes a day on a device. |

To watch the running app from the shell without UI automation, a temporary `DistributedNotificationCenter` observer in `PrintGlanceApp.init` can run commands and write to `~/Library/Logs/PrintGlance.log`; remove it before committing. It doesn't run while an `NSAlert` is up; a `Timer` added to `RunLoop.main` in `.common` modes that reads commands from a file does. While the screen was locked, accessibility listed none of the app's windows, and the app couldn't come to the front. Mask serials and IPs when sharing the log.

## Findings from building this suite

Fixed in the same change, each with a test that fails without the fix:

- **A printer that reconnected during a rediscovery scan was redialed** a second later, dropping a healthy connection and flashing Connecting (`GlanceModelTests.testReconnectDuringTheSearchIsNotRedialed`).
- **VoiceOver read the setup window's text fields as just "text field"** (`SetupScreenTests`, via `assertReadsWell`).
- **A long printer name wrapped the finished/failed caption** onto several lines and grew the panel (`LayoutTests.testLongNamesTruncateInsteadOfGrowingTheCard`).

Fixed in the follow-up, each with a test that fails on the old code:

- **MQTT packets were buffered up to the 256 MB their length field allows.** Anything over 4 MB now drops the connection before buffering (`MQTTWireTests.testOversizedPacketDropsTheConnectionBeforeBuffering`).
- **Job names:** `Benchy.gcode.3mf` showed as `Benchy.gcode`, and sizes like "Spacer 20mm" were cut as if they were layer heights. Every known extension is dropped now, and only a layer height under 1 mm counts as a slicer suffix (app and feed).
- **Python feed:**
  - `Infinity` or huge numbers in a report raised `OverflowError` on every `/print.json` request. They now read as missing, and remaining time is capped at 30 days like the app.
  - Deeply nested JSON raised `RecursionError` in the MQTT callback and ended paho's network thread for good. It's ignored now, and `suppress_exceptions` keeps any callback error from ending the thread.
  - It served `0.0.0.0` with no token by default. It now binds `127.0.0.1` unless `PRINT_HOST` says otherwise, and warns at start when it serves the LAN without `STATS_TOKEN`.
  - The token is compared in constant time, idle connections close after 10 s, and the `Server` header leaves out the Python version.
  - `tray_now` across several AMS units read the wrong spool. It now maps like the app.
- **Feed tests took 36 s on CI** because each test server did a reverse DNS lookup; the tests skip it now.

Accepted by the owner, not fixed:

- **CSV formula injection** (low): `JobLog.csv()` quotes commas, quotes, and newlines but leaves cells starting with `=`, `+`, `-`, or `@` as they are. A job name crafted by someone who can send prints to the printer could run a formula when the export is opened in a spreadsheet.

## Adding a test

**A new report field or presentation rule.** Add a pure function to `BambuPrint` or `GlanceContent` and test it next to its neighbors (`PrepareAmsHmsTests`, `PrintDocTests`) with fixed `now`, `Calendar`, `Locale`. Then show it in a `CardScreenTests` case and, if it's new, add the state to `RenderStatesTests.detailStates()`.

**A connection or notification workflow.**

```swift
@MainActor
final class MyTests: XCTestCase {
    func testSomething() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(.x2d()).first)
        link.accept()
        link.report(Report.running())
        link.report(Report.state("FINISH"))
        XCTAssertEqual(h.notifications.titles(), ["X2D finishing soon", "X2D finished"])
        link.drop("closed")
        let searched = await eventually { h.network.scans == 1 }
        XCTAssertTrue(searched)
    }
}
```

**A screen.**

```swift
@MainActor
func testPausedCard() throws {
    let s = try Screen(Rows.card(Rows.paused()))
    assertReadsWell(s)
    XCTAssertEqual(Array(s.texts.prefix(2)), ["Benchy", "Paused"])
    XCTAssertEqual(try s.control("Look up error 0700-2000-0002-0001").role, "AXLink")
}
```

**Bytes on the wire.** Use `FakeBroker` and `ClientEvents` in `MQTTWireTests`; `broker.send(...)` for what the printer says, `broker.packets(ofType:)` for what the app said.

**A README promise.** Add a `ShippingTests` case that checks both the README sentence and the constant or function behind it.

**The feed.** Add to `Tests/Feed/test_feed.py`; stdlib `unittest`, Python 3.9, `@unittest.skipUnless(bambu.mqtt is not None, …)` for anything that needs paho.

RenderStatesTests includes a Settings preview and the 272 point card in both appearances. MenuBarIconTests covers presentation modes and attention on other printers. The offscreen suite does not click the system menu or change login settings.
