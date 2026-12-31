#!/bin/bash
# Drives the offscreen SwiftUI tests. Never opens the menu bar app or connects to a printer.
set -u
set -o pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
EVIDENCE_ROOT="${PG_VERIFY_EVIDENCE:-/tmp/printglance-verify-evidence}"
RUNS_ROOT="${PG_VERIFY_RUNS:-/tmp/printglance-verify-runs}"
RUN_ID="${PG_VERIFY_RUN_ID:-$(date +%Y%m%d-%H%M%S)-$$}"
EVIDENCE="$EVIDENCE_ROOT/$RUN_ID"
LOCK="$RUNS_ROOT/drive.lock"
CHILD=""
mkdir -p "$EVIDENCE" "$RUNS_ROOT" || exit 1

# Respect CI's Xcode selection. On machines using Command Line Tools, try the full app.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  DEVELOPER_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [[ ! -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]]; then
    DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
  export DEVELOPER_DIR
fi
export PG_REQUIRE_HARNESS=1

doctor() {
  {
    echo "run_id=$RUN_ID"
    echo "evidence=$EVIDENCE"
    echo "root=$ROOT"
    echo "DEVELOPER_DIR=$DEVELOPER_DIR"
    uname -srm
    if [[ ! -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]]; then
      echo "doctor: DEVELOPER_DIR must point to a full Xcode installation."
      return 1
    fi
    if ! swift --version; then
      echo "doctor: Swift could not run."
      return 1
    fi
    if [[ -d "$LOCK" ]]; then
      echo "doctor: another drive holds $LOCK. Wait, or run cleanup with its PG_VERIFY_RUN_ID."
      return 1
    fi
    echo "doctor: ok"
  } 2>&1 | tee "$EVIDENCE/doctor.txt"
}

# A drive owns the lock across all filters, even when a competing drive uses a different run id.
unlock() {
  if [[ -n "$CHILD" ]]; then
    kill "$CHILD" 2>/dev/null || true
    wait "$CHILD" 2>/dev/null || true
  fi
  rm -f "$LOCK/owner"
  rmdir "$LOCK"
}

run_filter() {
  local log="$EVIDENCE/$1.log"
  shift
  local test filter="" status=0
  for test in "$@"; do
    filter="${filter:+$filter|}$test$"
  done
  echo "command=DEVELOPER_DIR=$DEVELOPER_DIR swift test --filter '$filter'" | tee "$log" || return 1
  (cd "$ROOT" && exec swift test --filter "$filter") >>"$log" 2>&1 &
  CHILD=$!
  wait "$CHILD" || status=$?
  CHILD=""
  # SwiftPM exits successfully when no tests match. Require each named XCTest to pass.
  if [[ "$status" == 0 ]]; then
    for test in "$@"; do
      if ! grep -Fq ".${test/\// }]' passed" "$log"; then
        echo "drive: missing passing result for $test" | tee -a "$log"
        status=1
      fi
    done
  fi
  echo "exit=$status" | tee -a "$log"
  return "$status"
}

drive() {
  local feature="${1:-}"
  doctor || return 1
  if ! mkdir "$LOCK" 2>/dev/null; then
    echo "drive: another drive owns $LOCK" >&2
    return 1
  fi
  trap unlock EXIT
  trap 'exit 130' INT TERM HUP
  printf '%s %s\n' "$$" "$RUN_ID" >"$LOCK/owner" || return 1
  case "$feature" in
    watch-a-print)
      export PG_RENDER_DIR="$EVIDENCE/renders"
      local light="$PG_RENDER_DIR/detail-printing-light.png"
      local dark="$PG_RENDER_DIR/detail-printing-dark.png"
      if [[ -e "$light" || -e "$dark" ]]; then
        echo "drive: this run already has renders. Choose a fresh PG_VERIFY_RUN_ID." >&2
        return 1
      fi
      mkdir -p "$PG_RENDER_DIR" || return 1
      run_filter drive CardScreenTests/testPrinting CardScreenTests/testStartingShowsTheStageAndHeaters \
        CardScreenTests/testMenuBarItemReadsAsOneSentence CardScreenTests/testCompactMenuBarItemDrawsNoTextButSaysTheSameSentence \
        PanelScreenTests/testTheCardWindowStartsOnAClickedNotificationsPrinter || return $?
      run_filter render RenderStatesTests/testRenderPrinterDetail || return $?
      if [[ ! -s "$light" || ! -s "$dark" ]]; then
        echo "drive: missing $light or $dark" | tee -a "$EVIDENCE/drive.log"
        return 1
      fi
      echo "proof=$light" | tee -a "$EVIDENCE/drive.log"
      echo "proof=$dark" | tee -a "$EVIDENCE/drive.log"
      ;;
    why-it-stopped)
      run_filter drive CardScreenTests/testPausedSaysWhyAndOffersTheLookup CardScreenTests/testFailed \
        CardScreenTests/testPausedWithoutACodeSaysSo || return $?
      ;;
    several-printers)
      run_filter drive PanelScreenTests/testPrintingCardWithTheListAndSwitchingPrinters \
        CardScreenTests/testPrinterListRowsSayStateAndProgress CardScreenTests/testPrinterListSaysCanceledAndOffline \
        PanelScreenTests/testOnePrinterHasNoList || return $?
      ;;
    history)
      run_filter drive PanelScreenTests/testEmptyHistory PanelScreenTests/testHistoryRowsSayHowEachPrintEnded \
        PanelScreenTests/testClearHistoryIsOfferedOnlyWhenThereIsSomethingToClear || return $?
      ;;
    add-a-printer)
      run_filter drive SetupScreenTests/testFoundPrintersArePickedAndAddedOnesAreNot \
        SetupScreenTests/testTypingTheAccessCodeEnablesConnectAndHintsAtItsLength \
        SetupScreenTests/testConnectingWelcomesAfterThePrinterAnswers SetupScreenTests/testFailureSaysWhyAndOffersTryAgain \
        SetupScreenTests/testCancelCloses || return $?
      ;;
    *)
      echo "drive: unknown feature '$feature'. Use watch-a-print, why-it-stopped, several-printers, history, or add-a-printer." >&2
      return 2
      ;;
  esac
  echo "evidence=$EVIDENCE"
}

cleanup() {
  local pid owner
  if [[ -f "$LOCK/owner" ]] && read -r pid owner <"$LOCK/owner" && [[ "$owner" == "$RUN_ID" ]]; then
    [[ "$pid" =~ ^[1-9][0-9]+$ ]] || return 1
    if kill -0 "$pid" 2>/dev/null; then
      # A stale file might name a PID that has since been reused.
      if ! ps -p "$pid" -o command= | grep -Fq 'verify-printglance.sh drive '; then
        echo "cleanup: refusing to signal an unrecognized process" >&2
        return 1
      fi
      kill -TERM "$pid" || return 1
    else
      unlock
    fi
  fi
  echo "cleanup: left evidence at $EVIDENCE"
}

case "${1:-}" in
  doctor) doctor ;;
  drive) drive "${2:-}" ;;
  cleanup) cleanup ;;
  *)
    echo "usage: verify-printglance.sh doctor|drive <feature>|cleanup" >&2
    exit 2
    ;;
esac
