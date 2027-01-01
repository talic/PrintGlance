# How PrintGlance works

PrintGlance is a macOS 14+ menu bar app (SwiftUI `MenuBarExtra`, no Dock icon) that shows Bambu Lab 3D printers' progress. It talks to each printer directly over the local network with MQTT over TLS, the same LAN protocol Bambu Studio uses. It needs no Bambu account and no cloud. It watches up to four printers, explains pauses and failures, sends notifications, tracks AMS filament, and keeps a short print history. An iPhone app with a widget (`iOS/`, built from source) reuses the parsing and presentation code; see [iPhone app and widget](#iphone-app-and-widget).

This document is for whoever changes the code next, human or agent. Read it before changing behavior; read [TESTING.md](TESTING.md) before writing tests. The user-facing behavior is described in the [README](../README.md); `ShippingTests` fails when the README and the code disagree.

## Contents

1. [Promises that constrain every change](#promises-that-constrain-every-change)
2. [Repository map](#repository-map)
3. [From a printer report to the menu bar](#from-a-printer-report-to-the-menu-bar)
4. [Printer states](#printer-states)
5. [Online, offline, sleep](#online-offline-sleep)
6. [Connection lifecycle](#connection-lifecycle)
7. [Which printer the menu bar shows](#which-printer-the-menu-bar-shows)
8. [Notifications](#notifications)
9. [Filament: low spool and runout estimate](#filament-low-spool-and-runout-estimate)
10. [Errors: codes, reasons, lookup](#errors-codes-reasons-lookup)
11. [History](#history)
12. [Setup window](#setup-window)
13. [When the menu bar is full](#when-the-menu-bar-is-full)
14. [Discovery](#discovery)
15. [What is stored where](#what-is-stored-where)
16. [macOS integration and load-bearing workarounds](#macos-integration-and-load-bearing-workarounds)
17. [Update check](#update-check)
18. [iPhone app and widget](#iphone-app-and-widget)
19. [The Python feed](#the-python-feed)
20. [Build, sign, release](#build-sign-release)
21. [Known limits and debt](#known-limits-and-debt)
22. [Changing things safely](#changing-things-safely)
23. [Bambu report fields the app reads](#bambu-report-fields-the-app-reads)

## Promises that constrain every change

These are product promises (README, "Private and read-only") or hard-won constraints. Tests guard most of them.

| Rule | Why | Guarded by |
|---|---|---|
| **Read-only.** The app publishes exactly one message, `Pushall.payload`: `{"pushing":{"command":"pushall","sequence_id":"0"}}` to `device/<serial>/request`. It sends it at CONNACK, and again, less and less often, only while a connected printer hasn't sent its state (see the handshake under [Connection lifecycle](#connection-lifecycle)). Never pause, stop, resume, print, or change settings. | The README promises it, and a bug here could ruin a print. | `SecurityTests.testOnlyEverAsksForAFullReport`, `GlanceModelTests.testHandshakeSubscribesAndAsksForEverything`, `…testAPrinterThatSentItsStateIsNeverAskedAgain`, `MQTTWireTests`, Python `MqttCallbackTests` |
| **LAN only.** The app's only internet requests are the GitHub release check, daily and when the user chooses **Check for Updates…**, and the release's zip and signature when the user clicks **Update available**. Bambu web pages open in the browser only when the user clicks **Look up** on the card or **Look Up** on a notice. | Privacy promise. | `ShippingTests.testReadOnlyAndLocalPromise`, `UpdateCheckTests`, `AppInstallerTests` |
| **The access code stays on this Mac**, and only ever travels as the MQTT password to the printer's own IP. Never log it, never put it in a notification or a URL. The iPhone app keeps the code typed into it on that iPhone, under the same rules. | Privacy promise; the code grants LAN control of the printer. | `SecurityTests.testAccessCodeIsOnlyEverTheMQTTPassword`, `PhoneGlanceTests.testOneLookAsksForAFullReportAndHangsUp` |
| **No dependencies.** The package has none; system frameworks only. | Simplicity and supply chain. | Review |
| `Printer`, `PrintDoc`, `AMSTray`, `AMSUnit`, `Temp`, `Runout` stay `Codable`; only add optional fields with `= nil` defaults. | The JSON fixtures pin the Python feed's format (`PrintDocTests`). | `PrintDocTests` |
| Don't edit `bambu.py`, `print_loop.*`, or `.env.example` unless the owner asks; never `.env` or launchd. | The feed runs as a LaunchAgent on the owner's Mac and may feed another device. | Review; `Tests/Feed` covers its behavior |
| Don't restructure the [load-bearing workarounds](#macos-integration-and-load-bearing-workarounds). | Each one fixes a macOS 26/27 menu bar bug that only shows with real clicks. | Manual checks in TESTING.md |
| Presentation decisions live in pure `static` functions on `GlanceContent` (report parsing on `BambuPrint`), each with tests. Views stay thin. | Every state can be tested and rendered without a printer. | `PrintDocTests`, `PrepareAmsHmsTests`, UI tests |
| Copy is English, short plain sentences. Menu items use title case ("Add Printer…"); everything else sentence case. States are **Starting, Printing, Paused, Finished, Failed, Canceled, Idle, Offline**; no connection at all is **Can't reach printer**; slots are **A1…D4**, **HT-A**, **External**; codes are **Error 0700-2000-0002-0001**. | Consistent vocabulary across menu bar, card, notifications, README. | UI and shipping tests |

## Repository map

All app code is one SwiftPM executable target, `Sources/PrintGlance`. The iPhone project compiles eleven of its Foundation-only files directly (listed under [iPhone app and widget](#iphone-app-and-widget)), so those must not import AppKit or reach Mac-only types.

| File | Responsibility |
|---|---|
| `PrintGlanceApp.swift` | `@main` app. Builds one `GlanceModel`, calls `start()`, starts `MenuBarIconWatch`, declares the `MenuBarExtra` (window style) with `StripLabel` as the menu bar label and `GlanceView` as the panel. `AppDelegate` shows setup or the card window on reopen and keeps the app alive when either window closes. `PinMenuBarExtra` workaround. |
| `GlanceModel.swift` | The orchestrator (`@MainActor ObservableObject`). Owns one `Link` (MQTT client + `BambuSnapshot`) per complete saved printer, the connection state machine, rediscovery, and the pipeline that turns snapshots into `content` and side effects (notifications, history, runout, finishing-soon). Also `Notifier`, the Notification Center seam, and `PrintNotifyPresenter`, the notification delegate. |
| `MQTT311Client.swift` | `MQTTSession` protocol and `MQTT311Client`, a minimal MQTT 3.1.1 client on `Network.framework` over TLS: CONNECT, SUBSCRIBE (QoS 0), PUBLISH (QoS 0), PINGREQ every 20 s with a 30 s keep-alive, frame reassembly (packets over 4 MB drop the connection), a generation counter so a replaced socket can't fire callbacks. Backoff schedule. |
| `BambuSnapshot.swift` | `BambuJSON` (lenient number/string reading), `BambuPrint` (pure parsing of a merged report into a `Printer` row: state, progress, job label, filament, AMS trays and units, temperatures, error codes, stage), `BambuSnapshot` (one printer's merged report, its online/offline clock, and when each HMS message first showed while the printer wasn't paused or failed), `fleetDoc`, `Pushall` (the one message sent to a printer, and when to send it again). |
| `PrintDoc.swift` | The value types: `PrintDoc` (all printers), `Printer` (one row; `state` keeps the printer's word, the feed's format, and `printState` gives it as `PrintState`, which code switches on), `AMSTray`, `AMSUnit`, `Temp`, `FeedResult` (`.doc`, `.feedDown`, `.needsSetup`, `.connecting`). `PrintDoc.displayRow()` ranks printers for the menu bar. |
| `GlanceContent.swift` | Pure presentation: the menu bar strip (`StripPresentation`), headline, subtitle, hero, remaining line, layer line, filament line, heat line, offline lines, error reasons, the card's code lines, and lookup URLs, AMS grouping (empty slots, humid warning), filament dot outlines, history captions, time formatting (`dayTime`, `formatRemain`). `GlanceCopy` holds the can't-connect sentences and the hidden-icon notice. Also the compact strip (`menuBarStrip`) and the menu bar tooltip (`menuBarToolTip`). |
| `GlanceView.swift` | SwiftUI views: `GlanceView` (the panel: header, card, printer list, overflow menu), `CardHeader`, `PrinterList`, `PrinterDetail` (one printer's card body), `HistoryView`, `CapsuleBar` (progress with runout marker), `StripLabel` (menu bar label). |
| `PrintGlancePanel.swift` | `hugMenuBarPanel()` (sizes the panel window to the card), `PanelOpened` (runs a closure each time the panel opens), `MenuBarHug.frame` (pure frame math). |
| `PrintNotify.swift` | Print-state notifications: preferences (`PrintNotifyPrefs`), edge detection per printer (`PrintNotify`), offline suppression when this Mac caused it, `PendingSelection` (a clicked notification opens that printer). |
| `ComingOff.swift` | `QuietHours` (the chosen nine-hour window) and `ComingOff`, the once-per-job "Print finishing soon" notice scheduled ahead of time. |
| `Overrun.swift` | `Overrun`: how long each printer runs past its own time left, learned from the prints the app watches finish and added to the row's time left and finish time. |
| `FilamentAlert.swift` | `FilamentAlert` (spool under 20%), `RunoutTracker` (where a spool runs out, from its AMS percent against progress), and `Pace` (how fast the print moves by the clock). |
| `PrinterFile.swift` | `printers.json` for other apps on this Mac (see [What is stored where](#what-is-stored-where)). |
| `BambuCodeList.swift` | Reads Bambu Studio's code lists on this Mac into `GlanceContent.bambuWords` (see [Errors](#errors-codes-reasons-lookup)). Mac only. |
| `JobLog.swift` | Print history: opens a row when a job starts, closes it on finish/fail/idle, caps at 50, saves `jobs.json`, exports CSV. Gives a finished print's end for "40m ago" and its start for "Took 4h 43m". |
| `PrinterSettings.swift` | `PrinterSettings` (one saved printer), `SavedPrinters` (the list, focus, cap of 4, edits, persistence, legacy migration), `AccessCodeStore` (reads the 1.1.7 Keychain item once, then deletes it). |
| `PrinterDiscovery.swift` | SSDP discovery of Bambu printers on the Wi-Fi (UDP multicast), reply parsing, model code names, `ipChanges` for rediscovery. |
| `SetupView.swift` | `SetupFlow` (the Add/Edit printer state machine) and `SetupView` (its window content). |
| `SetupWindow.swift` | The `NSWindow` that hosts setup, its show/close/cancel wiring, and the Remove confirmation alert. |
| `CardWindow.swift` | The print card (`GlanceView`) in an ordinary window, for opening the app again while a printer is set up. Mac only. |
| `MenuBarIcon.swift` | `MenuBarIcon` (the pure hidden-icon rule) and `MenuBarIconWatch`, which sets the menu bar item's tooltip and says once when macOS hid the icon. Mac only. |
| `LoginItem.swift` | Open at Login via `SMAppService.mainApp`. |
| `AppUpdate.swift` | Version comparison, GitHub release parsing, and the release signature check (`AppUpdate`); the daily checker, which also downloads a release (`AppUpdateChecker`). |
| `AppInstaller.swift` | `AppInstaller`: checks a downloaded release and swaps it in for the running app, then reopens it. |
| `PhoneGlance.swift` | iPhone only, but built and tested here: `PhoneStatus` (the last row and when), `PhoneStore` (App Group defaults), `PrinterFetch` (one connect, `pushall`, again half way through the wait if no state came, one report, hang up), `PrinterSearch` (finds printers without multicast), `PhoneModel` (the iPhone app screen's state and actions), and the widget's words (`GlanceContent.phone`, `phoneEntryDates`, `phoneNextFetch`, `phoneNeedsFetch`, `GlanceCopy.phoneFetchFailed`). The Mac app never calls it. |
| `PhoneCard.swift` | The iPhone widget's card (small and medium) and the iPhone app's status card. |

Outside `Sources`:

| Path | What |
|---|---|
| `Tests/PrintGlanceTests` | The Swift suite (XCTest). See [TESTING.md](TESTING.md). |
| `Tests/Feed/test_feed.py` | The Python feed's suite (unittest). |
| `bambu.py`, `print_loop.py`, `print_loop.sh`, `requirements.txt`, `.env.example` | The [Python feed](#the-python-feed). Not used by the app. |
| `Info.plist` | Copied into the bundle by `make app`. Bundle ID `local.PrintGlance`, `LSUIElement`, `LSMultipleInstancesProhibited`, the Local Network usage string, the version. |
| `Makefile` | `test`, `release`, `app`, `zip`, `notarize`, `install`, `icon`, `clean`, `update-key`, `sign-release`. |
| `scripts/render-appicon.swift` | Draws the app icon into `dist/AppIcon.icns`. |
| `iOS/` | The iPhone app (`App/`) and widget extension (`Widget/`), their Xcode project, Info.plists, entitlements, and `PrintGlance.xcconfig`. See [iPhone app and widget](#iphone-app-and-widget). |
| `scripts/fake-printer.py` | A pretend printer on `127.0.0.1:8883` for trying the iPhone app in the simulator. |
| `.github/workflows/test.yml`, `release.yml` | CI tests (and builds the iPhone app) on every PR and push to `main`; a draft release on a `v*` tag. |
| `scripts/release-signature.swift` | Makes the release signing key in the owner's login Keychain and signs a release zip with it (`make update-key`, `make sign-release`). |
| `docs/*.png` | README screenshots. |

## From a printer report to the menu bar

```mermaid
flowchart LR
    P[Printer<br/>MQTT broker :8883] -- "device/SERIAL/report" --> C[MQTT311Client]
    C -- onMessage --> M[GlanceModel.didMessage]
    M --> S[BambuSnapshot.ingest<br/>merge report]
    S --> F[publishSnapshot<br/>fleetDoc → BambuPrint.row]
    F --> R[RunoutTracker]
    F --> J[JobLog]
    F --> K[ComingOff]
    F --> A[apply content]
    A --> N[PrintNotify]
    F --> L[FilamentAlert]
    R & K & N & L --> NC[Notifier → Notification Center]
    A --> V[StripLabel · GlanceView]
```

1. **Receive.** `MQTT311Client` reassembles frames from the TLS socket, and hands each PUBLISH's payload to `onMessage` on the main queue.
2. **Merge.** `GlanceModel.didMessage` parses JSON (anything that isn't an object is dropped) and calls `BambuSnapshot.ingest`, which merges the `print` object into the snapshot like Bambu Studio's `json_diff`: nested objects merge key by key, arrays and values replace. Printers send a full report after `pushall`, then deltas. When `task_id`, `subtask_id`, or `subtask_name` changes, the previous file and layer total are dropped. That job change, or a restart from Finished, Failed or Idle, also clears the layer, progress, remaining time, stage and print error before merging the new values. A1 and P1 printers never resend a value that stayed the same, so the name is kept until a new one arrives, a restart keeps the layer total, and a restart at 0% keeps its progress: the new print sent it ahead of its state.
3. **Rows.** `publishSnapshot` runs after every message, connect, disconnect, and every 5 s (`tick`, which first asks a connected printer that hasn't sent its state again; so a silent printer goes offline on time). It builds a `PrintDoc` with one `Printer` per complete saved printer, in saved order, via `BambuPrint.row`. A printer that never reported is an `OFFLINE` row. Each pass reads the clock once and hands that `now` to every step after it. A message rebuilds only its printer's row and reuses the others' (`parsedRows`); the 5 s tick and every connection change rebuild them all, so a reused row is at most 5 s behind on going Offline or on its finish time's minute. `GlanceContent.dayTime` keeps its `DateFormatter`s, and the job-label regexes are built once. An `OFFLINE` row gets the two link facts the row needs, after the cache, on every pass: `awaitingState` when its link has had a CONNACK this session and asked again, and the snapshot still has no `gcode_state`, else `codeRejected` when the link failed with a rejected code (see [Online, offline, sleep](#online-offline-sleep)).
4. **Side effects, in order**. RunoutTracker reads the raw estimate for filament use. Overrun then adds unloading time to the remaining time and ETA before `JobLog.observe` (saves `jobs.json` on change), `ComingOff.consider` (schedules or cancels "finishing soon"), `apply` (publishes `content`; `PrintNotify.observe` turns state edges into alerts), the minute clock for "40m ago" and "Last update", `FilamentAlert.consider` and the runout notice.
5. **Draw.** `GlanceModel.strip` feeds the menu bar `StripLabel`. `GlanceView` shows `PrintDoc.displayRow()` (or the printer clicked in the list during this panel visit), `PrinterDetail` for the card, and `PrinterList` when there are two or more printers. Every string comes from a `GlanceContent` function.

Before any printer has reported, `content` is `.needsSetup` (no complete printer), `.connecting` (some link not failed), or `.feedDown` (every link failed). The card shows **Add your printer**, **Connecting**, or **Can't reach printer** with the reason from `GlanceCopy.offlineDetail(nil, reason:)`. The menu bar shows `printer` with **Set Up**, `printer` with **…**, or, for `.feedDown`, `powersleep`: at launch that is usually a printer switched off overnight. Only a rejected code (`GlanceModel.strip` passes the focused printer's reason as `feedDownReason`) keeps `wifi.slash`, the access code copy, and **Update Access Code…**. Both write every printer as Offline in `printers.json` until fresh reports arrive (see [What is stored where](#what-is-stored-where)). Neither runs History, notifications, or the trackers.

## Printer states

`BambuPrint.row` derives `Printer.state` from `gcode_state`:

| Report | `state` | Menu bar | Card hero / subtitle |
|---|---|---|---|
| link not trusted (see below), or empty `gcode_state`, and last heard printing or paused (lost) or with a rejected code | `OFFLINE` | `wifi.slash` | Last known job, "Offline", "Last update …", what it was doing, why it can't connect |
| no `gcode_state` even after asking again (10–15 s), on a link with a CONNACK this session (it may be sending deltas) | `OFFLINE` | `wifi.slash` | "Offline", "Connected, but the printer hasn't sent its status. Try restarting the printer." |
| link not trusted or empty `gcode_state`, anything else (probably switched off) | `OFFLINE` | `powersleep` | "Offline", "Last update …", "It may be switched off. If it's on, check Wi-Fi and the IP address." |
| `RUNNING` with `stg_cur` ≠ 0 and `layer_num` 0 | `PREPARE` | `printer.fill` + first word of the stage ("Heating") | Finish time, time left, stage ("Loading filament"), then heaters "Nozzle 186 / 220° · Bed 48 / 60°" and filament; no bar or layer yet |
| `PREPARE` | `PREPARE` | as above | as above |
| `RUNNING` | `RUNNING` | `printer.fill` + " 52%  16:25" | Finish time, time left, bar, layer, filament, runout line |
| `PAUSE` | `PAUSE` | `pause.fill` + percent | No hero (`cardHero`): each code under its reason first, then bar, layer, filament, runout line, time left as a small line (not finish time: it slides), AMS |
| `FINISH` | `FINISH` | `checkmark` + "40m ago" for 2 h | "40m ago" for 2 h, then the finish time ("14:02 yesterday"), when PrintGlance saw it end; "Took 4h 43m" when it saw the start too; AMS |
| `FAILED` | `FAILED` | `xmark` | Each code under its reason, "Stopped at 52% · Layer 18 / 29" above 0%, AMS |
| `FAILED` with `print_error` `0300-400C` (canceled) | `FAILED` | `stop.circle` | "Canceled" in grey, "Stopped at 52% · Layer 18 / 29" above 0%, AMS; no codes |
| `IDLE` | `IDLE` | `printer` | Printer name, AMS slots (a four-slot unit's gaps as "A3 · Empty") |
| anything else (e.g. `SLICING`) | passed through | `printer` | The raw word |

With two or more printers, a card whose headline is the job names the printer in the subtitle, "X2D · Printing" (`GlanceContent.subtitle(_:namingPrinter:)`), as the iPhone does; one printer needs no name.

**Canceled.** Bambu reports a print canceled on the printer or in an app as `FAILED` with `print_error` `0300-400C`. The row keeps `FAILED`, so `printers.json` still says what the printer said; `GlanceContent.isCanceled` spots it, and `stateWord` (not `humanState`) gives the word wherever a row's state is shown: **Canceled**, in grey, not red. It ranks with Finished, sends no Failed notice, and History calls it **Canceled**.

Printers heat, level, and calibrate under `RUNNING` with layer 0 and `stg_cur` naming the stage; PREPARE itself only covers fetching the file. Both show as **Starting**. A stage after layer 0 (a filament change) stays Printing. `BambuPrint.stageLabel` maps `stg_cur` numbers to Heating, Leveling, Loading filament, Unloading filament, Calibrating, Cleaning nozzle, Homing, or Starting.

Percent is clamped to 0–100. `mc_remaining_time` (minutes) is capped at 30 days. Negative or boolean values are unknown. Zero alone cannot set a finish time or generate a reminder. `eta` is the finish clock time formatted by `GlanceContent.dayTime`: "16:25", "16:25 tomorrow", "16:25 Mon" within 6 days, else "Sep 12"; the hour cycle follows the Mac's locale, words stay English. The menu bar pads the percent with figure spaces (U+2007) so its width doesn't change as the number grows.

**Finish time.** The printer's time left ends with the last layer, not with `FINISH`. On two dual-nozzle printers (2026-11-10) it read 0 for the last two minutes of printing, and the printer then spent three more unloading (`stg_cur` 66) before it reported `FINISH`: 4.6 and 5.1 minutes after the last time left above zero. Mid-print the time left kept pace with the clock, and a finish time worked out from seconds per percent was further off, so the gap is added, not scaled. `Overrun` keeps, per printer, the last time left above zero and when it was first seen. When the row turns `FINISH`, the seconds from that promise's end to now are remembered, unless the print paused, restarted, went offline or lost its estimate after the promise, the job changed, or the gap is negative or over 15 minutes (the app missed the end). The middle of the last five is that printer's lateness; it is 0 until the first watched finish. It is added to `remainingS` for Starting, Printing, Paused, and Offline rows, and `eta` is worked out again. Once the time left reads 0 while printing, the row counts down in whole minutes to the last promise's end plus the lateness, so the finish time stands still; past that it shows no time, as before. The promise is kept in memory only, so a relaunch in a print's last minutes skips that print. The iPhone app builds its rows without this and shows the printer's own number.

Temperatures are only filled while Starting, so rows stay equal between reports while printing (equal rows mean no SwiftUI update). Newer printers pack a heater as `target << 16 | current` under `device.*`; older ones send top-level `nozzle_temper` etc. Dual-nozzle printers (H2D, X2D) report each nozzle in `device.extruder.info` and the active one in bits 4–7 of `device.extruder.state`; the card shows **Left** or **Right** next to the filament.

## Online, offline, sleep

`BambuSnapshot` decides whether a printer is online from one date, `trustedUntil`:

- Each report sets it to now + **120 s** (`BambuPrint.staleAfter`). A printer that stops talking goes Offline after two minutes.
- A dropped connection pulls it in to at most now + **30 s** (`offlineGrace`), so a quick reconnect doesn't flash Offline.
- `willSleep` freezes an online printer online (`.distantFuture`); `didWake` gives it 30 s to report again. A printer that was already offline stays offline. After sleep or an Offline row, `Link.awaitingStateAfterGap` keeps timing separate from the cached display. On the first fresh `gcode_state`, the model drops the old timing and unloading estimate before processing the report. A fresh Starting or Printing state resumes history timing. A finish seen first can still alert, with no inferred end time.

An offline row keeps the last report's fields and adds `lastSeen` and `lastState`, so the card can say "Was printing · 52% · Layer 18 / 29" and "Expected to finish 16:25". `lastSeen` is nil while online so rows stay equal between messages.

`GlanceContent.offlineKind` splits Offline four ways, because a printer switched off at night isn't a problem:

- **Lost:** `lastState` is `RUNNING`, `PREPARE`, or `PAUSE`. `wifi.slash`, the "Was printing" lines, `GlanceCopy.feedDownDetail`'s troubleshooting words. Ranks right after Printing.
- **Code rejected:** `codeRejected`, which `GlanceModel.publishSnapshot` sets on an `OFFLINE` row whose `linkStatus` is `.failed` with `MQTT CONNACK …`. `wifi.slash`, the access code words, **Update Access Code…**. Ranks with Idle.
- **Awaiting state:** `awaitingState`, which `publishSnapshot` sets on an `OFFLINE` row whose link has had a CONNACK this session (`Link.handshake`) and has asked again (`Link.asks` above 1, so 10–15 s after CONNACK) while its snapshot still has no `gcode_state` (`BambuSnapshot.hasState`): the printer took the connection, and may be sending deltas, but hasn't said what it's doing (`Pushall.awaitingState`). Every connect and wake passes through CONNACK without a state for a moment, so until the first ask again the row reads as it always did (the moon, or a rejected code), and a healthy printer's row and the menu bar don't move. Once set, it wins over a rejected code, since a CONNACK means the code is right. `wifi.slash`, and `GlanceCopy.awaitingStateDetail`, "Connected, but the printer hasn't sent its status. Try restarting the printer.", whatever the link last failed with. Ranks with Idle. A drop ends it. With one printer and no message at all, the card still says **Connecting**, as before any report.
- **Switched off:** everything else: idle, finished, failed, or canceled when last heard from, or never reached this launch. `powersleep`, and `GlanceCopy.offlineDetail` leads with "It may be switched off." Ranks below Idle.

The card's words come from `PrinterDetail.disconnectReason` (`GlanceModel.disconnectReason`), so a rejected code shows there before the next `publishSnapshot` sets the row's flag.

## Connection lifecycle

```mermaid
stateDiagram-v2
    [*] --> Dialing: saveSettings / launch / wake
    Dialing --> Connected: CONNACK 0
    Dialing --> Failed: 8 s without CONNACK
    Dialing --> Failed: socket error / CONNACK ≠ 0
    Connected --> Failed: drop (closed, ping timeout, error)
    Failed --> Backoff: CONNACK 5 (code rejected)
    Failed --> Rediscover: anything else
    Rediscover --> Dialing: printer found at a new IP (candidate)
    Rediscover --> Backoff: not found, or searched < 60 s ago
    Backoff --> Dialing: 1, 2, 4, 8, 16, then 30 s
    Connected --> [*]: settings saved with a new IP or code (that link rebuilt)
```

`GlanceModel` keeps one `Link` per complete saved printer, keyed by serial. The details that matter:

- **Dial.** `beginConnect` dials `<ip>:8883` with client ID `pg-app-<last 6 of serial>-<random per-launch hex>`, user `bblp`, password = access code. The Python feed uses `pg-feed-…` and the iPhone `pg-phone-…`; two sessions with one ID make the printer drop each in turn.
- **Certificate.** A printer's certificate names its serial. `MQTT311Client` reads the common name in its TLS verify block, and refuses a serial-shaped name that isn't the dialed one, before CONNECT carries the access code: the reason is `serial mismatch <serial it named>`, and the card and setup window say which serial answered. That catches a typo in a typed serial and another printer that now has this IP (so it goes to rediscovery). A name that isn't a serial is let through. Peer authentication stays on: turning it off skips the verify block.
- **Serials** are saved, compared, and dialed upper case and trimmed (`PrinterSettings.normalizedSerial`), on save and on load. MQTT topics are case-sensitive, so a serial typed in lower case would subscribe to a topic the printer never sends on.
- **Handshake.** On CONNACK 0, `didConnect` saves the candidate IP if this dial was one, subscribes to `device/<serial>/report`, and publishes `pushall` at once, without waiting for SUBACK. The link turns `.connected` on the first message, not at CONNACK: the access code alone earns a CONNACK, so a wrong serial would otherwise read as connected while no report ever comes.
- **Asking again.** A1 and P1 printers send their state only in the full report `pushall` asks for, then only what changed, so an idle printer that missed that ask would never send it and would read Offline for good. While a link that had a CONNACK this session has no `gcode_state` in its snapshot, the 5 s `tick` sends the same `pushall` again on `Pushall.asksAgain`'s schedule: 10 s after the first ask, then 30, 60, and 120 s after each next one, then every 5 minutes (Bambu advises against frequent `pushall` on P1 and A1). Each one logs `no state from <serial>, asking again`. Once it has asked again, the row says so (**Awaiting state** under [Online, offline, sleep](#online-offline-sleep)). It stops when a state arrives, and a new session starts over. The card can keep its last state across a reconnect. A new session still has to send a state. A delta that arrives after a gap of two minutes or changes the job without giving its state also restarts the missing-state retries.
- **MQTT frames.** The first packet must be a single valid CONNACK. A malformed or repeated CONNACK ends the connection. Strings longer than 65,535 UTF-8 bytes fail before sending. The receive buffer discards whole packets in one pass, retaining only a partial packet for the next read. Packets larger than 4 MiB are rejected from the header. A PINGREQ goes out every 20 seconds. If no packet has arrived by the next interval, the client reports a ping timeout.
- **Timeout.** 8 s without CONNACK marks the link failed with reason `connect timed out`, closes the socket, and asks for rediscovery.
- **Drop.** `didDisconnect` marks the link failed with the client's reason: `MQTT CONNACK <n>`, `ECONNREFUSED`, `closed`, `ping timeout`, `malformed packet`, or a Network.framework error string. The snapshot gets its 30 s grace.
- **Code rejected** (`MQTT CONNACK …`, see `GlanceCopy.codeRejected`): the printer answered at that IP, so no search; back off and retry. The card offers **Update Access Code…**.
- **Rediscovery.** Otherwise the printer may have a new DHCP address. One SSDP scan (4 s) runs at most once a minute and serves every waiting link. If a saved serial answers from a different IP, that IP becomes the link's *candidate* and is dialed at once; it's saved to preferences only after CONNACK, and reverted if that dial fails. A printer open in the setup window is skipped (`setRediscoverPausedSerial`), because the window owns its IP while open. Links that reconnected while the scan ran are left alone.
- **Backoff.** `MQTT311Client.reconnectDelaySeconds`: 1, 2, 4, 8, 16, then 30 s. The attempt counter resets only after a session that lasted 30 s, so accept-then-drop keeps backing off.
- **Status.** `linkStatus[serial]` is `.connecting`, `.connected` (the printer has sent a message), or `.failed(reason)`. A failed link stays `.failed` through retries until a connect succeeds (see workarounds). The setup window watches it.
- **Sleep and wake.** `willSleep` freezes snapshots; `didWake` reconnects every link immediately (failed, non-rejected links rediscover first) and checks for updates.
- **Settings change.** `saveSettings` keeps a printer's link, and its last report, when its IP and access code didn't change; a rename only renames it. Rebuilding every link made the printing printer's first row read Offline whenever another printer reported first, which sent **Lost connection**. A printer with a new IP or code gets a new link (callbacks cleared, socket closed) and starts its notification edges over. A kept link that is failing dials again at once, so **Connect** in the setup window is a fresh try. A removed printer's scheduled notices (finishing soon, a finish held for the morning) are canceled, and what PrintGlance learned about it goes: lateness, runout readings, low-filament notices, and a print still open in History (it would never close). Its ended prints stay. A running rediscovery scan is not canceled; links that went away are skipped when it finishes. Focus changes don't touch links.
- **Generations.** `MQTT311Client` advances its generation under a lock as soon as a caller connects or disconnects. A failing socket advances it only if it still owns the current generation. A queued subscribe or publish stays with the session that requested it. Every callback checks it again on the main queue, the drop too, so a drop already on its way when the next connect starts (after wake, say) can't fail that attempt. An old disconnect cannot close a newer socket.

## Which printer the menu bar shows

`PrintDoc.displayRow()` picks the printer that needs you:

1. Paused
2. Printing or Starting: the focused one, else the one finishing soonest
3. Offline and lost mid-print
4. Failed
5. Finished or Canceled
6. Anything else (Idle, a rejected code, connected with no state): the focused one, else the first saved
7. Offline and probably switched off

Focus (`SavedPrinters.focusId`) is set when the user clicks a printer in the list; it only breaks ties. A failed printer doesn't take the menu bar from a printing one, because the failure notification already told the user and live progress is more useful. A printer lost mid-print outranks a failed one so it can't hide behind it, and a switched-off printer never takes the menu bar from a healthy one. `PrintDoc.ranked()` also orders the iPhone widget's cards. The app lists printers in saved order.

The panel opens on the menu bar's printer each time. Clicking a list row changes the card for that visit only (`GlanceView.selectedId`), and sets focus. A clicked notification sets PendingSelection and immediately opens or retargets CardWindow. Removed printers are ignored.

## Notifications

All notifications go through `GlanceModel.post` → `Notifier.add`, carry the printer's serial in `userInfo["serial"]`, and use it as the `threadIdentifier`, so Notification Center stacks each printer's alerts on their own.

Print alerts read printer and state first, then the job, then why: the title is "X2D paused" (finished, failed, finishing soon), the subtitle is the job and its percent ("Benchy · 52%", no percent at 0 or on finish), and the body is the reason.

| Notice | Trigger | Identifier | Default | Quiet Hours |
|---|---|---|---|---|
| Finished | `RUNNING`/`PREPARE`/`PAUSE` → `FINISH` | `pg.finish.<serial>` | on | Delayed to the window's end (`UNCalendarNotificationTrigger`) |
| Failed | `RUNNING`/`PREPARE`/`PAUSE` → `FAILED`, unless canceled (`0300-400C`) | `pg.fail.<serial>` | on | Delivered |
| Paused | `RUNNING`/`PREPARE` → `PAUSE` | `pg.pause.<serial>` | on | Delivered |
| Lost connection | `RUNNING`/`PREPARE`/`PAUSE` → `OFFLINE` | `pg.offline.<serial>` | on | Delivered |
| Finishing soon | Scheduled lead time before the end of a `RUNNING` job | `pg.comingoff.<serial>.<jobId>` | on, 10 min | Skipped if it would fire in the window |
| Low filament ("X2D low on filament") | Active spool < 20% while Starting or Printing, once per slot and job; saved under `pg.filament`, so a relaunch doesn't repeat it | `filament.<serial>\|<slot>\|<task>` | on | Delivered |
| Filament may run out ("X2D may run out of filament") | First runout estimate per job and slot | `runout.<serial>.<jobId>.<slot>` | on (with Low Filament) | Delivered |

- **Edges, per printer.** `PrintNotify` remembers each printer's last state, so focus changes and adding a printer aren't print edges. `.connecting`, `.needsSetup`, and `.feedDown` change nothing. The last reported job and state survive Offline. A matching job can finish, fail or pause on reconnect. A paused job can finish or fail directly. A relaunch starts with no last state, so a printer already Finished or Paused isn't an edge; a printer with a new connection (`forget`) starts over too. One alert per change, so a repeated report sends nothing. A printing or paused printer that drops twice gets two **Lost connection** notices. (Builds before this kept duplicate-alert stamps under `pg.notify.stamps`; they only ever stopped the second of those, and launch deletes them.)
- **Reasons.** A pause or fail body is the plain reason for the code `GlanceContent.leadErrorCode` picks: the first code with a reason, else the first code. Printers can send an HMS code we don't explain next to a `print_error` we do, and the alert explains the second. With no reason the body is "Error <code>". With no code (`GlanceContent.stopNoticeBody`), a pause says "The printer reported no problem. It was probably paused on the printer or in an app." and a failure "The printer didn't say why." The owner's printers send no code for a pause made on the printer or in an app: their History (2026-12) has no pause recorded as `0300-8001`, while the pauses the printers made themselves carried a `print_error`. The card lists every code with **Look up**. Finished gives a measured duration when known, otherwise "Ready to take off the plate."
- **Clearing.** On each state change `PrintNotify` names alerts that are no longer true, and `Notifier.removeDelivered` takes them out of Notification Center: Starting or Printing clears that printer's finished, paused, and failed alerts, and any report other than Offline clears its lost connection. The first report after launch counts as a change, so last session's stale alerts go too. History keeps the record (see [History](#history)).
- **Lost connection** isn't sent while this Mac has no network, or for 2 minutes after its network changes (`NWPathMonitor` in `start()`), because then the Mac lost the printer, not the other way round.
- **Turning a notice off** withdraws what is already on its way: **Print Finishing Soon** cancels every scheduled notice (`ComingOff.cancelScheduled`; turned on again, a running print is scheduled anew), and **Print Finished** drops a finish Quiet Hours is holding. A new Starting or Printing report drops that printer's held finish too (`PrintNotifyOutcome.unsent`), as it clears the delivered one.
- **Finishing soon** requires Printing, positive time left and progress beyond startup (over 1%, or beyond layer one when percent is unavailable, never layer zero). If already inside the lead time at startup, wait for 50% progress, using the layer count when needed. A job first seen in progress inside the window can alert immediately. A longer estimate returns to normal scheduling.
- **Scheduling.** ComingOff saves the absolute fire time per printer and job. The timer uses the adjusted remaining seconds minus the chosen lead. Move it for changes over two minutes. If the countdown reaches the lead early, replace the pending timer with one immediate notice. Cancel pending timers on missing time, stops or a return to preparation. An alert already due stays suppressed through pauses, disconnects and relaunches unless the corrected estimate exceeds the lead by more than ten minutes. An observed end allows the same ID to be used again. A different ID while still Finished cannot consume the next job’s notice.
- **Quiet Hours** is nine hours from the chosen start: 9 PM, 10 PM, 11 PM, or midnight (`QuietHours.starts`; `PrintNotifyPrefs.quietWindow` is nil when off). The start is saved under `pg.notify.quietHoursStart` (default 22, so Quiet Hours turned on before the choice keeps 10 PM–7 AM). Finished waits for the window's end; a finishing soon forecast inside the window is reconsidered if the estimate or settings change. A reminder actually due during the window is skipped.
- **Settings.** The Notifications tab shows a picker each for **Print Finishing Soon** and **Quiet Hours**. Choosing **Off** clears `comingOff` or `quietHours` and keeps the last lead time or start for next time (`finishingSoonLead`, `quietWindow`). Titles follow the Mac's 12- or 24-hour clock (`GlanceContent.quietHoursChoice`).
- **Permission** is requested on the first Starting or Printing report each launch (not on Finish, so the prompt can't eat that alert), and after the first printer is set up. If notifications are off in System Settings, the Notifications tab starts with **Notifications Are Off…**.
- **Look Up.** A paused or failed alert with an error code carries the code it explains (`PrintNotifyAlert.code`, from `leadErrorCode`) in `userInfo["code"]` next to the serial, and joins the `pg.errorCode` category. `start()` registers that category, with its **Look Up** button, through `Notifier.setCategories`. The button opens `GlanceContent.errorLookup` in the browser like the card's **Look up** (copying a `print_error` code) and sets `PendingSelection`. Opening the panel itself isn't possible: `performClick` doesn't open a window-style extra on macOS 27.
- **Presentation.** `PrintNotifyPresenter` shows banners while the app is frontmost (a menu bar app always is). In `didReceive` it reads the action, serial, and code as Strings on Apple's queue and hops to the main actor with only those: a click becomes `PendingSelection`, **Look Up** calls `GlanceModel.lookUpError`.
- **Pause default migration.** Pause alerts became default-on; `pg.notify.pauseOn.v1` turns them on once for older installs.

## Filament: low spool and runout estimate

`BambuPrint.activeFilament` finds the spool in use from `ams.tray_now` (or `tray_tar`): 255 is none, 254 is the external spool (`vt_tray`), otherwise a global index where AMS A is 0–3, AMS B 4–7, and so on. The filament name prefers `tray_sub_brands`, then a table of Bambu SKUs from `tray_info_idx` ("GFA01" → "PLA Matte"), then `tray_type`. Remaining percent below 0 means no RFID reading. In `BambuPrint.trays` (the card's slots, `printers.json`, the runout) an external spool has no percent, because the printer can't measure it; dual-nozzle printers send 0 for an empty holder, which read as a spool at 0%. A holder with no filament and no color is left out.

**Low filament.** `FilamentAlert` fires once per printer, slot, and job when the active spool is under 20% while Starting or Printing. It reads the row: `Printer.filamentSlot` names the active spool's slot (A2, External), matched from `tray_now` against `trays`.

**Runout.** The AMS percent is a gauge, not a count. On two dual-nozzle printers (2026-11-10) a spool near 50% read 58, then 47 within ten minutes, then 50, all while feeding. A line fitted to a few such readings takes one swing for the spool emptying, so `RunoutTracker` asks for more before it speaks. It keeps one reading per whole percent of print progress (`mc_percent`) for each spool and fits a least-squares line to them. Progress, not time, so pauses don't skew it. Where the line reaches 0 is the runout, when all of this holds:

- There are 8 readings.
- The line falls by at least twice the swing of the readings around it (the gap between the readings furthest above and below the line, counted as at least 2 points).
- The fall is no faster than 134 g an hour: 30 mm³/s of PLA, more than any print averages. The grams come from the spool's `tray_weight`, or 1 kg.
- The runout is no further ahead than twice the progress the readings cover, so the spool has lost a third of what it started the print with.

Grams an hour needs the print's real speed. `Pace` takes it from the clock: seconds per percent since the first percent change the app saw, pauses left out, once that covers 3%. Before that, and when reports arrive in a burst, it is the printer's `mc_remaining_time` spread over the percent left. The same pace turns the runout into a clock time. The rules trade early for right: a missed runout still pauses the print and sends Print Paused.

Readings under 5% are left out: the AMS estimate swings by a couple of points near empty and can read 0% with filament left (measured on an X2D). A rise of 10 points or a different filament or color in the slot is a new spool. The earliest runout before 100% becomes `row.runout`: the card draws an orange notch on the bar and a line such as "PLA Matte in A2 may run out around 15:45." ("is about to run out" under 5 minutes; no time while paused), and names another slot with the same filament and color that AMS backup may switch to. State is saved under `pg.runout` so a relaunch mid-print keeps the readings; an obsolete or damaged fit starts over for that spool while valid readings and sent notices survive.

## Errors: codes, reasons, lookup

Only paused and failed printers show codes (`print_error` can linger after the problem is gone).

- **HMS** (`hms[]`): the first non-zero `attr`/`code` pair, formatted `AAAA-BBBB-CCCC-DDDD` (`BambuPrint.hmsCodes`), but not one that was already showing before a stop (below).
- **Standing messages.** A printer can show an HMS message all through a print that has nothing to do with a stop: in 2026-12 both of the owner's printers listed `0500-0200-0003-000A` (no description in Bambu's lists) all the time, and pauses made by hand blamed it. `BambuSnapshot` notes when each code is first seen while the printer isn't paused or failed: Starting, Printing, Finished, Idle, or anything else. Each `hms` it gets replaces the last list (arrays replace whole in the merge, as in Bambu Studio), so a code that leaves the list is dropped. At the first Paused or Failed report after that it notes the stop, and notes no new codes until the printer moves on. While stopped, `hmsCode` is the first code not already seen a minute (`BambuPrint.standingAfter`) before the stop (`BambuPrint.stopHMSCode`), else nil. A code first seen in that minute still counts, since a printer can list the message a report or two before `gcode_state` turns PAUSE. The card, notices, History, and `printers.json` all read `hmsCode`, so they follow. `print_error` is unchanged. A message that stood on an idle or finished printer keeps its time into the next print, so a pause seconds into a print doesn't blame it. A code that came with a pause or failure wasn't noted during it, so if it is still listed when the printer resumes or starts the next print, it counts as new from then; a message that stood before the stop keeps its time. The snapshot lives in the `Link`, which a reconnect keeps, so what was noted survives a dropped connection; a code that left and came back while the link was down keeps its first time (a `ponytail:`). A printer first seen already paused or failed (at launch, or on a new link after its IP or code changed) shows the first code, as before. The iPhone reads one report and has no history, so it always shows the first code.
- **print_error**: a non-zero integer formatted `%08X` with a dash after four digits, `0300-806E`, like Bambu Studio.
- **Reasons**: `GlanceContent.errorReason(code:)` knows about 30 common codes in both forms, in short words of ours. AMS codes carry the unit in the first group's low byte and, for feed and filament parts, the slot in the second group, so one table row covers every unit and slot ("Filament ran out in AMS B, slot 3."). Any other code gets Bambu's own description from `GlanceContent.bambuWords`: at `start()` the Mac app reads, off the main thread, the English code lists Bambu Studio keeps (`BambuCodeList`: `~/Library/Application Support/BambuStudio/hms/cloud`, then `…/local`, then the app's `Contents/Resources/hms`; about 8,400 codes, newest list first, first paragraph only, in about a tenth of a second). Nothing is fetched. The iPhone, the tests, and a Mac without Bambu Studio leave it empty. Bambu lists about 130 codes with no description; `GlanceContent.undescribed` says so for those ("The printer sent a message Bambu doesn't describe. Its screen may say more.", naming the AMS, camera, or toolhead by the code's first two digits), on the card and in notices and History, but it doesn't count as a reason, so a described code still leads. Codes nobody knows show only "Error <code>".
- **On the card**: `GlanceContent.codeLines` puts each code under its own reason, codes with a reason first (so the card leads with the notification's reason), and leaves out a reason the line above already gave.
- **Look up**: HMS codes open `e.bambulab.com` with the code and the serial's first three characters (the model, not the printer). `print_error` codes open Bambu's wiki table with a text fragment and copy the code to the clipboard.

## History

HistoryView groups jobs by local day and filters by printer and outcome. The panel and resizable HistoryWindow share the same model. Filters affect the display only. History details distinguish the first sighting from a known start. PhoneScreen uses a separate navigation destination for readings and presents Edit from there.

`JobLog` opens a row when a printer starts a job (Starting or Printing) and closes it when it finishes (ok), fails (fail), or goes idle (ok, no end time). A new job ID while a row is open closes the old row. `endedAt` is set only if PrintGlance saw the job running and did not miss the end while offline, and `sawStart` only if it saw the job begin (Starting, or Printing at 1% or less). The duration (`JobLogRow.duration`, History's "4h 43m", the card's "Took 4h 43m", the CSV's `duration_min`) needs both, so a print first seen part-way through never reads short. Rows saved before `sawStart` existed keep their duration. Up to 50 rows are kept (the oldest closed rows go first; an open row never does) in `~/Library/Application Support/PrintGlance/jobs.json`. A row's filament lists each filament the print fed, in order (`JobLog.adding`), so a multi-color print isn't just its last spool. History shows them newest first and exports CSV (`started,ended,duration_min,printer,job,filament,outcome`, RFC 4180 quoting; outcome is `ok`, `fail`, or `canceled`). The newest successful row's `endedAt` gives the menu bar's "40m ago".

A row also keeps what went wrong, as codes so the words improve with the reasons table: `pauses` gets one entry per Printing or Starting → Paused change, looking through Offline, so a pause seen right after a reconnect counts (`GlanceContent.leadErrorCode`, or "" when the printer gave none), and a failed row gets `failCode` (`0300-400C` for a cancel, even beside an HMS code with a reason). `JobLog.lastState` is process-local, so a relaunch mid-pause doesn't count it again. `GlanceContent.historyNotes` turns them into lines under the caption: the failure's reason, then "Paused: <reason>", "Paused twice. Last: <reason>", or "Paused 3 times." The CSV leaves them out.

A row's title is `historyTitle` (the job, else the printer's name); `historyCaption` names the printer only when the log has several and the title isn't already its name. The outcome word (`historyOutcome`) is **Printing**, **Finished**, **Failed**, or **Canceled**: a failed row whose `failCode` is the cancel code, with no schema change and no reason note. Only the word is tinted, and only **Failed**, red (`historyCaptionParts`, `historyFailed`).

**Clear History…** under the list (shown when there is an ended print) asks first, then drops every ended row from memory and `jobs.json` (`JobLog.clearEnded`, `GlanceModel.clearHistory`). A print in progress stays: dropping its open row would make the next report reopen it with the wrong start time. Clearing also clears a finished printer's "40m ago", which comes from the same rows.

## Setup window

`SetupWindow` hosts `SetupView` in its own `NSWindow` (the menu bar panel closes when the user walks to the printer to read the code). It opens on first launch, on reopen while nothing is set up, from **Add Printer…** and **Edit …** in the panel's menu, and from **Update Access Code…**.

`SetupFlow` phases: `form` → `connecting` → `connected` (closes after 1 s) or `welcome` (first printer) or `failed(message)`.

1. **Add** scans the Wi-Fi on open (`SetupFlow.opened`, `PrinterDiscovery`). The window has two groups: the printer (the list, then **Printer not listed?**, which shows IP and serial under it), then the access code with its hint and the name. No results opens **Printer not listed?**. A printer already saved shows **Added** and can't be picked. Picking fills IP, serial, and a suggested name (a typed name is kept).
   **Edit** doesn't scan or list printers: a pick there swapped the printer for another and kept the old code, which failed. It opens on the access code, then name and IP, and shows the serial as text, since another serial is another printer.
2. **Connect** saves the printer through `GlanceModel.saveSettings` (so the real link dials it) and watches `linkStatus` for that serial. Success (the printer's first report) ends the wait; a failure shows why and offers **Try Again**; a later success still counts (rediscovery may find the printer at a new IP). After 20 s with no answer it says so.
3. Every attempt starts from the printer list as it was before the first Connect, so retries replace the attempt instead of adding rows. **Cancel**, Esc, ⌘W, and the close button restore that list.
4. Editing a printer pauses its rediscovery until the window closes.
5. The welcome step says to Command-drag the icon to the right to keep it in view (`GlanceCopy.keepIconInView`), offers **Open at login** (on by default; macOS may require approval in Login Items), then asks for notification permission.

## When the menu bar is full

macOS hides menu bar icons that don't fit, which on a Mac with a notch can be the PrintGlance icon. Four things help, all outside the label's view tree (see [workarounds](#macos-integration-and-load-bearing-workarounds)).

- **Display modes.** PreferencesWindow hosts General, Printers and Notifications. GlanceContent.menuPresentation keeps the spoken label across Detailed, Progress and Compact, with a warning for other printers. The 272 point card can expand AMS groups in place.
- **Tooltip.** `MenuBarIconWatch` finds the item's `NSStatusBarButton` among `NSApp.windows` at `.statusBar` level and sets its `toolTip` from `GlanceContent.menuBarToolTip` ("PrintGlance: X2D, printing, 52%, finish 16:25, layer 18 / 29") on the turn after each model change, in both modes. Checked live through the button's `AXHelp`, which followed the percent; showing on hover wasn't checked.
- **Opening the app again.** `applicationShouldHandleReopen` asks `CardWindow.reopenShows`: the setup window while no printer is complete, otherwise `CardWindow.show`. That hosts `GlanceView(model:inWindow: true)` in one titled window, reused, sized to the card, and reopened where it was closed. A window becomes key on every click, so there the card resets on appear instead of through `PanelOpened`; closing drops the hosting controller, so the next open starts on the menu bar's printer (or a clicked notification's) with History shut. ⌘W and Esc close it, and closing doesn't quit. `LSUIElement` stays: no Dock icon. Like the setup window, it comes to the front only when macOS lets the app activate. Spotlight and Finder should; `open` run from a shell that isn't frontmost leaves it behind other windows.
- **Saying so once.** `MenuBarIconWatch` watches `NSWindow.didChangeOcclusionStateNotification` and the status bar window's `.visible` occlusion bit. When it clears, the pure rule `MenuBarIcon.isHiddenForLackOfRoom` decides, after `MenuBarIcon.hold` (60 s), whether the menu bar is full. If so, the log gets `menu bar icon hidden: no room for it`, and the first time ever an `NSAlert` (`GlanceCopy.hiddenIconNotice`) says the menu bar is full, how Command-dragging and System Settings > Menu Bar help, and that opening the app shows the card. Its buttons are **OK**, **Use Compact Icon** (while that's off), and **Open Menu Bar Settings** (macOS 26 and later; `GlanceContent.menuBarSettingsURL` opens the Menu Bar pane on 27.2). `pg.menuBar.hiddenNoticeShown` is set, and `menu bar icon notice shown` logged, as the alert opens. `MenuBarIcon.openAlert` opens it from the run loop: opened inside a main queue block, it would hold up the printers' reports, and so their notices, until someone closed it. Not Notification Center: the notice must work when notifications are off.

**The hidden-icon rule.** Measured on macOS 27.2 with a filled menu bar: the item's window loses `.visible` (occlusion 8194 → 8192) but keeps a frame in the menu bar (under the notch, x≈800 on a 1512-pt screen). In a full-screen app's Space it loses `.visible` too, with its frame, its screen, and `NSScreen.visibleFrame` unchanged, so none of those tell the two apart. What does: Finder's desktop window (`kCGWindowLayer` of `.desktopIconWindow`, owner Finder) is in `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` on a normal Space and missing in a full-screen one. It is still listed while the screen is locked, where the session dictionary's `CGSSessionScreenIsLocked` catches it. So the rule trusts a hidden icon only when all hold:

| Signal | Why |
|---|---|
| Hidden for 60 s | Launch under a full menu bar shows the icon without a title for a moment, then hides it within a second; leaving full screen took 4.5 s to show it again. |
| 60 s since launch, a Space change, a display change, wake, unlock, or the screen saver ending (`quietSince`) | Transients around those. |
| One display (`NSScreen.screens.count == 1`) | Not measured with two. |
| The menu bar keeps its room (`frame.maxY - visibleFrame.maxY >= 1`) | A menu bar set to hide itself (not measured). |
| Finder's desktop window on screen | Not a full-screen Space. With Finder's desktop off, nothing is ever judged. |
| Session on console, unlocked, no screen saver, displays awake | Locked (measured: no judgment over 3 minutes hidden on a locked Mac), asleep, fast user switching. |

A look that can't trust what it sees (a full-screen app, a locked screen) looks again a minute later (`MenuBarIcon.nextCheck`); the icon showing again starts over. Being conservative, it misses a full menu bar on a Mac with two displays or with Finder's desktop off.

**Where the icon sits.** macOS keeps the item's place under its autosave name, which SwiftUI sets to `Item-0`, the same across launches and builds. On macOS 27.2 the items are drawn by `MenuBarAgent`; the app's `NSStatusBarWindow`s have synthetic window numbers, and the agent keeps its layout in a store the app can't read. The item came back in the same slot across a dozen relaunches, including a `dist/` build. AppKit passes `NSStatusItem Preferred Position Item-0` from this domain to the agent, but the agent put the item in the same slot whatever it said, and no `NSStatusItem` key is written here. A Command-drag wasn't tried (no real clicks). `PinMenuBarExtra` moves the item only when it sits in the left half of the screen; on 27.2 the agent moved it back within about 5 s, and it writes no key, so it doesn't change a saved place.

## Discovery

`PrinterDiscovery.scan` sends an SSDP `M-SEARCH` for `urn:bambulab-com:device:3dprinter:1` to `239.255.255.250` on UDP ports 1990 and 2021 from sockets bound to those ports (with `SO_REUSEPORT`, so it works while Bambu Studio holds them) and to an ephemeral port, and collects replies for 4 s. `parse` accepts a reply only if it looks like Bambu's (NT/ST mention bambulab, or it has `DevName`/`DevModel`), and only if the IPv4 address in `Location` matches the sender returned by `recvfrom`. Discovery accepts private, link-local and shared address ranges (10/8, 172.16/12, 192.168/16, 169.254/16, 100.64/10). A forwarded reply cannot point the app at a different host. Manual entry and existing addresses remain available on other LANs. The serial comes from `USN`; model codes map to marketing names ("N6" → "X2D"). Access codes are never in the packets. macOS asks for Local Network permission the first time (the string is in `Info.plist`). The iPhone app can't use SSDP; it reads serials from certificates instead (see [iPhone app and widget](#iphone-app-and-widget)).

## What is stored where

Preferences live in the `local.PrintGlance` domain (`UserDefaults.standard` in the app; tests inject a scratch domain).

| Key or file | Contents |
|---|---|
| `printers` | Array of `{ip, serial, name, accessCode}`. The access code is stored here in plain preferences on purpose: 1.1.7 used the Keychain, and ad-hoc signed updates made macOS prompt for it on every launch. |
| `printerFocusId` | The focused serial. |
| `printerIP`, `printerSerial`, `printerAccessCode`, `printerName` | Pre-multi-printer settings, migrated into `printers` on first load. `make install` writes them from `.env`. |
| Keychain `local.PrintGlance.accessCode` | 1.1.7's access codes. Copied onto the row once, then deleted. |
| `pg.notify.finish`, `.fail`, `.pause`, `.offline`, `.comingOff`, `.quietHours`, `.lowFilament`, `.comingOffLead`, `.quietHoursStart` | Notification preferences. |
| `pg.notify.pauseOn.v1` | One-time migration flag. |
| `pg.comingoff.phase`, `pg.comingoff.fireAt` | Finishing-soon state per printer and job (`fireAt` holds when the scheduled notice fires, or fired, in seconds since 1970). Saving drops `pg.comingoff.remain`, which held the delay from scheduling; a notice saved with it reschedules once. |
| `pg.runout` | `RunoutTracker` as JSON. |
| `pg.filament` | `FilamentAlert` as JSON: the low-filament notices sent for each printer's current print. |
| `pg.overrun` | `Overrun` as JSON: seconds late for each printer's last five watched finishes. |
| `pg.update.lastCheck`, `.remoteTag`, `.remoteZip`, `.remoteSig` | Update check cache. |
| `pg.menuBar.compact` | Legacy compact preference, mirrored when the mode changes. |
| `pg.menuBar.mode` | Detailed, Progress or Compact. Falls back to the legacy preference. |
| `pg.menuBar.hiddenNoticeShown` | Set when the hidden-icon notice opens; it never shows again. |
| The menu bar icon's place | Kept by macOS under the item's autosave name `Item-0`. On macOS 27.2 `MenuBarAgent` keeps it outside this domain, and `NSStatusItem Preferred Position Item-0` here is neither written nor followed (see [When the menu bar is full](#when-the-menu-bar-is-full)). |
| `~/Library/Application Support/PrintGlance/jobs.json` | History. `JobLog.load` decodes each row independently and retains the original bytes if a row or the whole file fails to decode. The next save first checks that the file still matches and copies it to `jobs.json.bad` (then `.bad2`, `.bad3`, etc.). Only then does it atomically replace `jobs.json`. A failed backup or write is logged once and retried on every pass. An I/O error at load leaves history in memory only until relaunch, so a temporary read failure cannot erase a valid file. Missing files start empty and each save recreates a missing folder. The log records recovery without job or printer details. |
| `~/Library/Application Support/PrintGlance/printers.json` | Written for other apps on this Mac (Model Browser plans its print queue from it and follows each spool by its serial for filament stock), never read back: `PrinterFile`, one entry per printer with the state in the card's words (a canceled print stays Failed, as the printer reports it), the raw `gcode_state`, `subtask_name` as sent, the plate from `gcode_file`, finish time (remaining time from now, with lateness), start and end from History (no start for a print first seen part-way through, `JobLogRow.seenStartAt`, so end minus start is never short), pause or fail codes and reason, and the trays (from 1.7 with each Bambu spool's product code and serial number from its tag, so an app can count spools; an external spool has no percent, and an empty external holder isn't listed). Fields are only added, as optionals, and never change type: Model Browser decodes the whole file at once. No IP or access code. See [Report times](#report-times) for freshness, Offline rows and when this file changes. Removing all printers empties the list. Each save makes the folder again if it went missing. A failed write is logged once (`printers.json: <error>`) and tried again on the next pass that writes the file, even if no row changed. |
| iPhone: App Group `group.<PG_ID>` defaults, `printers` and `pg.phone.statuses` | The iPhone's printers (same shape and cap of four as the Mac's, codes included) and each one's last `PhoneStatus`, as a JSON array. |
| `~/Library/Application Support/BambuStudio/hms/` and Bambu Studio's `Contents/Resources/hms/` | Bambu Studio's code lists, read once at launch for Bambu's descriptions of error codes, never written. |
| `~/Library/Logs/PrintGlance.log` | Connection log: a line at each launch with the version, build, and the app's path (`launched 1.8.0 (27) /Applications/PrintGlance.app`, from `GlanceModel.launchLine`), then connects, drops, IP changes, each `pushall` sent again to a printer that hasn't sent its state (`no state from <serial>, asking again`), skipped alerts, and failed writes of `jobs.json` and `printers.json`. Wiped at launch when over 1 MB, before the launch line. Serials and IPs appear here; access codes never do. |

Saved reminders, low-filament notices, runout measurements and learned lateness are decoded per entry. One damaged value leaves the other printers’ records intact. Saved percentages and unloading times use the same bounds as live readings.

Changing `CFBundleIdentifier` orphans all of the above.

### Report times

Each printer in version 1 of `printers.json` can have a `reportedAt` value in ISO 8601 UTC. This is the time this Mac received that printer’s last trusted status. An absent value means the time is unknown. The file date, the time the app checked the connection, and job start, finish and end times cannot establish it.

A live `print.gcode_state` on the printer’s own report topic establishes the state. During an uninterrupted session, a delta can confirm the merged state even while the printer stays idle. With or without the `push_status` command, this requires a valid progress, stage, layer, remaining time or temperature reading, including packed heater readings. A new task or advancing progress on a previously idle or ended printer requires a new state. A retained MQTT message, an acknowledgement, an empty report, another printer and a timer tick cannot advance the time. Changes to a row or History publish the latest observations immediately. With unchanged rows, five minutes of new reports trigger a write.

File readers get `OFFLINE` while connecting at launch, on a dropped connection, during sleep or after two minutes without status. The card keeps its usual grace period. The file keeps a known `reportedAt` across a gap and uses `lastSeen` only on offline rows. After a gap, only a new state can restore a live row. A filament update alone cannot restore a cached Idle or Finished state.

## macOS integration and load-bearing workarounds

Each of these fixes a real bug on macOS 26 (Tahoe) or 27 that only shows in the running app. Don't restructure them; changing the strip's image name or title text is fine.

| Where | What it works around |
|---|---|
| `PinMenuBarExtra` (`PrintGlanceApp.swift`) | Tahoe parks an unnamed extra at x≈80, under the front app's menus. Moves the status item window right. |
| No `.id(strip)` on the label | On macOS 26 recreating the extra makes it vanish from the bar for good. |
| `hugMenuBarPanel` / `HugWindowView` (`PrintGlancePanel.swift`) | The window-style extra leaves a clear band above and below the card, and its minimum size lags a turn behind, so a shrinking card left the panel tall. Snaps the window to the card's size on every resize, keeping the top-right corner and the system frost. |
| `PanelOpened` | There's no "panel opened" callback; watches the window becoming key. Resets the card to the menu bar's printer, closes History, refreshes notification status, and drops a finished update check's line. `CardWindow` skips it (a window is key on every click) and resets on appear. |
| "Keep `failed` through retries" in `GlanceModel.beginConnect` | Publishing `.connecting` on every retry remounted the extra as the plain printer icon on Tahoe, so the icon flashed. |
| `Notifier` and the nonisolated permission call | Calling `requestAuthorization` with a MainActor completion traps (SIGTRAP) and the extra vanishes; `UNNotificationSettings` isn't Sendable in the macOS 15 SDK. Notification Center also traps in any process without an app bundle, which is why tests inject a `Notifier`. |
| `SetupNSWindow` | Esc and ⌘W close (and cancel) whatever has focus. |
| `AppDelegate.applicationShouldTerminateAfterLastWindowClosed` → false | Closing the setup window or the card window must not quit a menu bar app. |
| `MenuBarIconWatch` reaches the button from AppKit | Changing the label's view tree has made the extra vanish, so the tooltip and the hidden-icon check find the `NSStatusBarButton` in `NSApp.windows` instead of touching `StripLabel`. |
| `LSMultipleInstancesProhibited` | Two copies would hold two sessions per printer. |

Live testing notes: on macOS 27 `NSStatusBarButton.performClick` doesn't open a window-style extra, and computer-use tools can't target a menu-bar-only app. A shell-driven debug hook opens the panel without making it key, which hides timing bugs that real clicks show. For UI timing bugs, run a logging build from `dist/` and click for real (see TESTING.md).

## Update check

`AppUpdateChecker` asks `https://api.github.com/repos/talic/PrintGlance/releases/latest` at most once a day (an hourly loop checks whether a day has passed, and wake checks too) with an ephemeral session, an 8 s timeout, and a `User-Agent` of `PrintGlance/<version> (+https://github.com/talic/PrintGlance)`. A newer `tag_name` shows **Update available** in the card and **Download PrintGlance <version>** in the menu. The download link is the release's `PrintGlance.zip` asset only if it is an `https://github.com/` URL; otherwise the release page. A failed check publishes what it knew and doesn't count as the day's check. Choosing **Check for Updates…** in the panel's menu runs `checkNow()` whatever the day's check said; `GlanceModel.updateCheck` then puts **Checking for updates…**, **PrintGlance is up to date**, or **Can't check for updates** under the card (`GlanceContent.updateCheckLine`) until the panel next opens. A newer version shows as **Update available** instead.

**Installing.** Clicking **Update available** runs `GlanceModel.installUpdate()`. It installs only when the last check saved a release with both `PrintGlance.zip` and `PrintGlance.zip.sig` (`AppUpdateChecker.release`) and `AppInstaller.canInstall` holds: the app runs from an `.app` that isn't translocated, this account can write the bundle and its folder, and the volume supports atomic swaps. Otherwise it opens the download in the browser, as before 1.6. `GlanceModel.updateInstall` drives the line under the card (`GlanceContent.updateInstallLine`): **Downloading update…**, **Installing update…**, **Can't install the update** (until the panel next opens, then **Update available** again), or **Quit and reopen to finish updating** if the reopen helper couldn't start.

1. `AppUpdateChecker.download` fetches the signature (4 KB at most), then the zip (64 MB at most), from `https://github.com` URLs only; GitHub redirects them to its download host.
2. `AppInstaller.install`, off the main actor: `AppUpdate.isSigned` checks the base64 Ed25519 signature over the exact zip bytes against `AppUpdate.signingKey` before anything is unpacked. The tag must be newer than the running version. `ditto -x -k` unpacks into an `.itemReplacementDirectory` on the app's own volume, which must hold exactly one `.app` whose Info.plist has this bundle ID and the tag's version, and its executable. `AppInstaller.validCode` checks the app's code signature for every architecture, including nested code. This detects damage even on an ad-hoc signed build. `renamex_np` with `RENAME_SWAP` exchanges the bundles atomically, keeping the installed name. A failed code check in place swaps the original back. Cleanup removes the staging folder unless the rollback failed, in which case the log gives the backup path.
3. `GlanceModel.quitAndReopen` starts `/bin/sh`, which waits for this process to exit and then `open`s the app (`LSMultipleInstancesProhibited` would refuse a second copy sooner), and quits.

The app downloads with `URLSession`, which doesn't set the quarantine flag, so macOS doesn't run its first-open Gatekeeper check on the new copy. The signature stands in for it. The private key never leaves the owner's Mac: `release.yml` makes a **draft**, and `make sign-release TAG=vX.Y.Z` downloads its zip, checks it holds that version, and signs and notarizes the app with the Developer ID (see [Build, sign, release](#build-sign-release)). Then it signs the new zip, the one people download, with the key in the login Keychain (refusing if that key isn't `AppUpdate.signingKey`), uploads it with `PrintGlance.zip.sig`, and publishes. If the key is lost, put a new one in `AppUpdate.signingKey` and publish that release without a signature: installed copies would refuse a zip signed with the new key, but with no `.sig` they open the browser download instead. Back the key up (`security find-generic-password -s "PrintGlance release signing key" -w`, into a password manager). Every failure is logged as `update <tag>: <why>`.

## iPhone app and widget

`iOS/PrintGlance.xcodeproj` builds an iPhone app (iOS 17+) and a WidgetKit extension. They read the printer like the Mac does, over the LAN, with no Mac, cloud, or account. They watch up to four printers. People build it themselves (README, "iPhone widget").

- **Shared code.** Both targets compile these files from `Sources/PrintGlance` as they are: `BambuSnapshot`, `ComingOff`, `FilamentAlert`, `GlanceContent`, `JobLog`, `MQTT311Client`, `PhoneCard`, `PhoneGlance`, `PrintDoc`, `PrinterSettings`, `PrintNotify`. A Mac-only type in one of them breaks the iPhone build, which CI runs.
- **One look.** The iPhone can't hold a connection open, so `PrinterFetch.fetch` connects (client ID `pg-phone-<last 6>-<random>`), subscribes, publishes the same `pushall` (`Pushall`), waits for the first report with a `gcode_state`, and hangs up. If the printer took the connection but no state has come half way through the wait, it publishes the same `pushall` once more, since an idle A1 or P1 that missed the first ask sends no state until asked. Eight seconds without one is `connect timed out`; a drop passes the client's reason through. `PrinterFetch.fetchAll` asks every printer at once, so a look takes one timeout at most. The app asks all on pull to refresh and each time it comes to the front, the one being added on **Connect**, and the one just edited on **Save**. Each time iOS reloads the widget, it asks every printer without a status from the last minute (`phoneNeedsFetch`): the app reloads the widget right after its own look, and asking again seconds later would take another of the few connections a printer allows. A reload the widget scheduled always comes later than that, so it asks.
- **Search.** iOS allows the Mac's SSDP multicast only with an entitlement Apple must approve, so `PrinterSearch` opens TLS to port 8883 on every other address in the iPhone's subnet (at most the /24 around it), all at once with a 3 s limit. A Bambu printer's certificate names its serial, so a common name of 8–20 uppercase letters and digits counts as a printer; anything else there (a home MQTT broker) has a host name. It never logs in, so the access code is still typed. The Add Printer sheet searches each time it opens, and again each time the app comes to the front with the sheet open and nothing found: answering iOS's Local Network question, which the first search runs into, does that. `GlanceContent.phoneHits` lists the results: a printer already saved shows its name and "Added" and can't be picked, like the Mac's setup list; a new one shows its serial, which the printer's screen shows too. Nothing in a search names the model. Tapping a result fills its IP and serial, and clears the code and name unless they belong to that printer, since another printer's code would be rejected. When exactly one result isn't saved yet and no IP or serial is typed, it fills them by itself (`autoPicking`).
- **Shared status.** Both save each printer's `PhoneStatus` (the row, and when the printer sent it) in the App Group's defaults through `PhoneStore.record`; a printer that didn't answer keeps its last one, and removing a printer drops its status. When the widget can't reach a printer (away from home, or Local Network turned off), it shows the last status. `PhoneStore.shared` is nil when signing left out the App Group, because iOS would then give each process its own defaults; the app says so.
- **Timeline.** `phoneEntryDates` makes one entry a minute while a finish time counts down, for up to two hours, so "1h 24m left" moves without asking the printer. It also schedules entries at the estimated finish and when a reading becomes stale, even between minute ticks. `phoneNextFetch` asks again in 15 minutes during a print (or just after its finish time, if sooner) and hourly otherwise. iOS decides when it really reloads.
- **Words.** `GlanceContent.phone` turns a status into `PhoneLines`. Times count from when the printer answered: the hero is the finish time, the detail the minutes left rounded up ("Finish unconfirmed" once it passes), and "Updated 14:02" closes the card. The percent is what the printer said, never a guess. A failed refresh or a report aged 20 minutes during a job (65 otherwise) marks the last status as historical. Paused prioritises the reason and slot over duration. `tint` (`phoneTint`) colors the bar and a state symbol before the state line: orange while paused, red once failed. The state's words stay gray, since orange text on white fails WCAG AA contrast. The finish time's size follows Dynamic Type (`@ScaledMetric`). `short` is the Lock Screen line ("52% · 16:25").
- **Which printer.** `GlanceContent.phoneCards` ranks the widget's cards with `PrintDoc.ranked()`, the order behind the menu bar's `displayRow()`. A printer never reached counts as offline. When a job is the title, the state line starts with the printer's name ("Voyager · Printing"), so cards tell apart.
- **App.** `PhoneScreen` shows the printer list, a detail screen and the Add Printer and Edit sheets. `PhoneModelTests` covers the state and actions in `PhoneModel`. The list shows a card per printer in saved order, widget help and **+**. Tapping a card opens the last reading, any reported errors and the filament slots. Both screens let you pull to refresh, and the cards redraw each minute.
- **Add Printer.** With no saved printers, the app shows **Add Printer** and opens the sheet on launch. With four saved, **+** explains the limit. Pick a search result or type the IP and serial, enter the access code, then give the printer an optional name. The code field is masked by default and has the same hint as the Mac's (`PrinterSettings.codeHint`). A saved serial disables **Connect** (`phoneAlreadyAdded`). **Connect** saves the printer and closes the sheet only when the printer answers. Otherwise the sheet stays open and an alert explains why. **Cancel** adds nothing.
- **Edit and remove.** **Edit** on the detail screen opens a sheet with the serial (read-only), IP, code and name. **Save** saves at once, so an offline printer can still be renamed. Once the sheet closes, the app asks the printer and alerts only if it doesn't answer (`phoneSaved`). **Remove Printer** in Edit and **Remove** after a left swipe on a card both ask for confirmation.
- **Sizes.** Small (the top-ranked printer) and medium (`PhoneCard`; the top two side by side, or one printer with layer and filament), and on the Lock Screen, for the top-ranked printer, a circular percent gauge (or the menu bar's symbol), a rectangular card, and an inline line.
- **Signing.** `PrintGlance.xcconfig` sets `PG_ID`, the app's bundle ID; the widget is `PG_ID.widget` and the App Group `group.PG_ID`. It includes the git-ignored `iOS/Local.xcconfig` for the builder's team and their own `PG_ID`. Both Info.plists carry `PGAppGroup`, so the code reads the group from its bundle.
- **Async provider.** The widget uses `AppIntentTimelineProvider` with an empty intent. Its async `timeline(for:in:)` builds the same on CI's Xcode 16.4 and on current SDKs, whose `TimelineProvider` completion handlers gained `@Sendable`.

## The Python feed

`bambu.py` and `print_loop.py` predate the Swift app's direct MQTT client. The app no longer reads them, but the owner runs `print_loop.sh` as the LaunchAgent `local.PrintGlance.feed`, and another device may read it. It connects to one printer from `.env` (`BAMBU_IP`, `BAMBU_SERIAL`, `BAMBU_ACCESS_CODE`, `BAMBU_NAME`) with client ID `pg-feed-…`, merges reports like the app, reads RUNNING with a stage on layer 0 as PREPARE (Starting) like `BambuPrint.isStartSequence`, and serves `GET /print.json` (and `/print`, `/health`, `/`) on `PRINT_HOST:PRINT_PORT`. The default is `127.0.0.1:8080`, this Mac only; `PRINT_HOST=0.0.0.0` serves the LAN, and the feed logs a warning at start when it does that without `STATS_TOKEN`. With a token, `/print.json` requires a matching `X-Stats-Token` header (compared in constant time). Idle connections close after 10 s, and the `Server` header leaves out the Python version. A report with `Infinity`, huge numbers, or deeply nested JSON can't break it, and paho's thread logs callback errors instead of dying. The JSON is the `PrintDoc` shape in snake_case; `Tests/PrintGlanceTests/Fixtures/*.json` pin it. Leave these files alone unless the owner asks.

## Build, sign, release

- `make test` runs the Swift suite and the feed's suite. On the owner's Mac `xcode-select` points at the Command Line Tools, which lack XCTest and the SwiftUI macros, so the Makefile exports `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. Bare `swift test` fails there.
- `make app` builds release, assembles `dist/PrintGlance.app` with `Info.plist` and the icon, and signs ad-hoc (`SIGN_ID=-`). `make zip` builds a universal app for Apple silicon and Intel, verifies both architectures and the code signature, then packages it. `make notarize` runs the full Developer ID signing, notarization, stapling and Gatekeeper checks on a local universal build without publishing.
- `make install` quits the running app, copies it to `~/Applications`, **rewrites saved printers from `.env`**, and opens it. Don't run it without asking.
- **CI** (`test.yml`): `swift test`, an unsigned simulator build of the iPhone app and widget, and the feed tests on `macos-15` with Xcode 16.4 (Swift 6.1, macOS 15.5 SDK). That toolchain is older than a current Mac's, and Swift 6 concurrency checks differ: code that crosses actors with Apple framework types can build locally and fail in CI. Keep non-Sendable framework values inside nonisolated helpers and return plain values. Pull requests also build the universal zip and run the five offscreen UI checks. The `printglance-ui` artifact keeps the doctor and test logs and the printing card in both appearances for 14 days.
- **Release** (`release.yml`) runs tests when a pushed tag matches `v` plus `CFBundleShortVersionString`. It builds a universal, ad-hoc signed zip and creates a **draft** on GitHub. Before uploading, it records the tag, commit, run ID and SHA-256 of the exact zip in the workflow log. A rerun stops if the tag already has a release or draft. CI holds no signing keys.
- **Publishing.** From the tagged checkout on the owner’s Mac, `make sign-release TAG=vX.Y.Z` runs `scripts/verify-draft.sh` before unpacking. The remote tag must point at `HEAD`. Exactly one successful Release run triggered by a push to that tag at that commit must have a matching log record for the downloaded bytes. Missing or expired logs stop signing. The draft must contain one universal app with a valid code signature and the checkout’s `Info.plist`. It signs the app with the Developer ID, notarizes it and staples the ticket. A fresh copy of the final zip must pass code verification, `stapler validate` and Gatekeeper as `source=Notarized Developer ID`. The updater key signs that final zip (see [Update check](#update-check)). The command replaces the draft zip and attaches `PrintGlance.zip.sig`, then downloads and compares both files byte for byte before publishing. There is no ad-hoc fallback. The README keeps its "Open Anyway" steps until a notarized release is the latest.
- **Interrupted uploads.** Signing saves the verified original at `dist/release-input/vX.Y.Z/PrintGlance.zip` across retries. If the upload stopped after replacing the draft zip, first confirm the release is still a draft. From the tagged checkout, verify that copy with `/bin/bash scripts/verify-draft.sh vX.Y.Z dist/release-input/vX.Y.Z/PrintGlance.zip`, restore it with `gh release upload vX.Y.Z dist/release-input/vX.Y.Z/PrintGlance.zip --clobber`, then rerun `make sign-release TAG=vX.Y.Z`. Keep the copy until publication succeeds. `make clean` removes it.
- **Keys.** The Developer ID certificate, the notary profile, and the update key all stay on the owner's Mac, in its login Keychain. Set them up once: the certificate from Apple, `xcrun notarytool store-credentials PrintGlance`, and `make update-key`. `DEVELOPER_ID` picks the certificate (default `Developer ID Application`; codesign matches it by name) and `NOTARY_PROFILE` the profile (default `PrintGlance`).
- Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Info.plist` for a release.

## Known limits and debt

Deliberate shortcuts carry a `ponytail:` comment in the code naming the ceiling and the upgrade path. Run `/ponytail-debt` (or grep `ponytail:`) for the live list. Notable ones:

- **TLS trusts any certificate that doesn't name another printer** (`MQTT311Client.connectOnQueue`). The printer's certificate is signed by Bambu's own CA, so a device on the LAN could impersonate a printer, with its serial as the name, and read the access code. Upgrade: pin Bambu's CA. `MQTTWireTests.testAcceptsAnySelfSignedCertificate` pins today's behavior so a change is deliberate.
- **Four printers** (`SavedPrinters.maxCount`). A farm view is the upgrade.
- **Error reasons** cover about 30 common codes; add rows as codes show up.
- **The filament SKU table** is static; add a row when a Bambu ID shows as generic PLA.
- **Runout treats 0% as empty**, though an X2D printed on at 0%. Weighing spools at 0% would let an offset per AMS model move the guess.
- **Canceled is read from the first FAILED report.** The Failed notice and History decide on the edge into FAILED, so a printer that sent `print_error` `0300-400C` one report after `FAILED` would get a Failed notice and a Failed History row while the card turns to Canceled. Real reports haven't shown this order; if they do, hold the Failed decision for a report.
- **The hidden-icon notice** is judged only on one display showing Finder's desktop (`MenuBarIcon.isHiddenForLackOfRoom`), because nothing else measured told a full menu bar from a hidden one. Upgrade: a signal from macOS that an item was hidden for room, or measurements with two displays.
- **The log** is wiped at 1 MB rather than rotated.
- **iPhone: the widget picks the printer.** It shows the one that needs you; there's no choosing a printer per widget. Upgrade: a printer parameter on the widget's intent.
- **iPhone: shared statuses are read, changed, and written.** The app and widget saving at the same moment can lose one status until the next look.
- **iPhone: the full report** is taken to be the first report with a `gcode_state`, which `pushall` sends at once. A delta carrying the state first would leave fields out until the next look.
- **iPhone: search covers a /24.** A bigger subnet searches only the 253 addresses around the iPhone; the IP can still be typed.
- **iPhone: LAN only.** Away from the printer's Wi-Fi the widget shows the last status. Reaching it from anywhere would need the cloud, which the app promises not to use.

Accepted by the owner, not fixed: CSV export doesn't neutralize cells starting with `=`, `+`, `-`, `@` (spreadsheet formula injection from a crafted job name). See TESTING.md for the remaining manual checks.

## Changing things safely

1. Read the code you touch and its tests. Trace the real flow end to end (report → `BambuPrint.row` → `GlanceContent` → view) before deciding where a change goes.
2. Put decisions in pure functions (`GlanceContent`, `BambuPrint`, the small value types) and test them with fixed `now`, `Calendar`, and `Locale`.
3. For anything that touches connections, notifications, or persistence, add a `GlanceModelTests` workflow using `ModelHarness`.
4. For anything visible, add or update a UI test (`Tests/PrintGlanceTests/UI`) that reads the screen through accessibility, and render the states with `PG_RENDER_DIR=<dir> make test` to look at them in light and dark.
5. If the README describes the behavior, update it and `ShippingTests` together.
6. Run `make test`. Watch the PR's CI for Swift 6.1 concurrency errors.
7. Commit messages: `type: short imperative summary`, lower case (`feat:`, `fix:`, `refactor:`, `test:`, `docs:`, `build:`, `chore:`).

## Bambu report fields the app reads

All under the report's `print` object.

| Field | Meaning | Used for |
|---|---|---|
| `gcode_state` | `IDLE`, `PREPARE`, `RUNNING`, `PAUSE`, `FINISH`, `FAILED`, … | State; none yet on a connected link means asking again (`Pushall`) |
| `stg_cur` | Current stage number; 0 is printing | Starting vs Printing, stage word |
| `mc_percent`, `mc_remaining_time` | Progress %, minutes left | Bar, hero, ETA, runout x-axis |
| `layer_num`, `total_layer_num` | Layer progress | Layer line, Starting detection |
| `task_id`, `subtask_id` | Job identity | Job changes, history, dedupe |
| `subtask_name`, `gcode_file` | Job name, file path | Job label (the file's name, but a cloud print's `Metadata/plate_3.gcode` gives way to `subtask_name`; cache paths and hex names ignored, every `.gcode`/`.3mf`/`.gco` extension dropped, a layer-height suffix like " 0.2mm layer, 2 walls" cut but sizes like "20mm" kept, 40 chars) |
| `ams.tray_now` / `tray_tar` | Active slot (255 none, 254 external) | Active filament |
| `ams.ams[].id`, `.humidity`, `.humidity_raw`, `.info`, `.tray[]` | AMS units (HT from id 128) and slots | Trays, humidity, runout |
| `tray[].tray_type`, `tray_sub_brands`, `tray_info_idx`, `remain`, `tray_color`, `cols`, `tray_weight` | Slot contents | Filament name, %, color dot, grams for the runout |
| `vt_tray`, `vir_slot[]` | External spool(s); dual-nozzle printers send two | External slots (their `remain` is dropped) |
| `device.extruder.state`, `.info[].temp` | Nozzle count and active nozzle, packed temps | Left/Right, nozzle temp |
| `device.bed.info.temp`, `device.ctc.info.temp` | Packed bed and chamber temps | Heat line |
| `nozzle_temper`, `nozzle_target_temper`, `bed_temper`, `bed_target_temper`, `chamber_temper`, `ctt` | Older printers' temps | Heat line |
| `hms[]` (`attr`, `code`) | Health management codes | Error codes and reasons |
| `print_error` | Print error integer | Error codes and reasons |
