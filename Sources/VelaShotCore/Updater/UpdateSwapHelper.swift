import Foundation

/// Pure-Foundation policy constants and standalone POSIX swap helper script builder
/// shared by `VelaShot` (`UpdateManager`) and headless `VelaShotCoreTests`.
public enum UpdateSwapHelper {
    /// Direct executable path for launching the detached swap helper without an intermediate subshell.
    public static let nohupExecutablePath: String = "/usr/bin/nohup"

    /// Off-main-thread hard `_exit(0)` watchdog timeout armed before touching AppKit termination.
    /// Strictly exceeds modal dismissal + clean teardown and stays well below `apply-update.sh`'s
    /// parent-exit wait budget (`30s`) so a stalled main thread can never outlive the swap helper.
    public static let hardExitWatchdogSeconds: TimeInterval = 4.5

    /// Bounded window for dismissing attached sheets / active modal sessions before termination.
    public static let modalDismissTimeoutSeconds: TimeInterval = 0.6

    /// Single settle turn after modal dismissal (50 ms), skipped when no modal/sheet was present.
    public static let modalSettleDelayNanoseconds: UInt64 = 50_000_000

    /// Fast adaptive poll ticks while waiting for the previous instance to exit (`20 × 0.05s = 1.0s`).
    public static let helperFastWaitTicks: Int = 20
    public static let helperFastWaitTickSeconds: TimeInterval = 0.05

    /// Slow adaptive poll ticks after the initial 1s burst (`145 × 0.2s = 29.0s`).
    public static let helperSlowWaitTicks: Int = 145
    public static let helperSlowWaitTickSeconds: TimeInterval = 0.2

    /// Maximum poll ticks in `apply-update.sh` (`20 + 145 = 165` ticks, totaling `30.0s`).
    public static let helperWaitMaxTicks: Int = helperFastWaitTicks + helperSlowWaitTicks

    /// Total maximum wait window (seconds) in `apply-update.sh` before timing out (`30.0s`).
    public static var helperWaitTimeoutSeconds: TimeInterval {
        (Double(helperFastWaitTicks) * helperFastWaitTickSeconds)
            + (Double(helperSlowWaitTicks) * helperSlowWaitTickSeconds)
    }

    /// Unified syslog tag passed to `/usr/bin/logger -t` for swap lifecycle diagnostics.
    public static let loggerTag: String = "VelaShotUpdater"

    /// Computes a hidden sibling path on the exact same volume/directory as `targetAppURL`
    /// for pre-staging the verified bundle BEFORE quitting the running instance, ensuring
    /// post-exit replacement is a pure O(1) atomic `mv`.
    public static func preStagedSiblingURL(
        for targetAppURL: URL,
        token: String = UUID().uuidString
    ) -> URL {
        let parentDir = targetAppURL.deletingLastPathComponent()
        let appName = targetAppURL.lastPathComponent
        return parentDir.appendingPathComponent(".\(appName).incoming-\(token)", isDirectory: true)
    }

    /// Redacts the current user's home directory prefix (including APFS `/System/Volumes/Data`
    /// firmlink form) from diagnostic messages before recording them in memory logs.
    public static func redactHomePaths(
        in message: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let trimmed = homeDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return message }
        let normalizedHome = "/" + trimmed
        let dataVolumeHome = "/System/Volumes/Data" + normalizedHome
        return message
            .replacingOccurrences(of: dataVolumeHome, with: "~")
            .replacingOccurrences(of: normalizedHome, with: "~")
    }

    /// Direct `Process.arguments` passed to `/usr/bin/nohup` to exec `/bin/sh apply-update.sh ...`
    /// directly without an intermediate `/bin/sh -c "nohup ... &"` wrapper that masks spawn failures.
    public static func detachedLauncherArguments(
        helperScriptPath: String,
        parentPID: Int32,
        targetAppPath: String,
        preStagedAppPath: String,
        stagingRootPath: String,
        downloadedFilePath: String
    ) -> [String] {
        [
            "/bin/sh",
            helperScriptPath,
            String(parentPID),
            targetAppPath,
            preStagedAppPath,
            stagingRootPath,
            downloadedFilePath
        ]
    }

    /// Standalone POSIX `/bin/sh` script written to `apply-update.sh`.
    ///
    /// Positional arguments:
    /// - `$1`: `PARENT_PID` — running VelaShot PID to wait on
    /// - `$2`: `TARGET_APP` — destination `.app` bundle path to replace atomically
    /// - `$3`: `INCOMING_APP` — pre-staged verified hidden sibling `.app` on `TARGET_APP`'s volume
    /// - `$4`: `STAGING_ROOT` — temporary staging directory owned by the updater
    /// - `$5`: `DOWNLOADED_FILE` — original verified update archive; preserved along with `$BACKUP_APP`
    ///         on any failure and deleted ONLY AFTER relaunch succeeds
    public static let atomicSwapHelperScript: String = buildScript(
        fastWaitTicks: helperFastWaitTicks,
        fastWaitIntervalLiteral: "0.05",
        slowWaitIntervalLiteral: "0.2",
        maxWaitTicks: helperWaitMaxTicks,
        relaunchRetryDelayLiteral: "0.4",
        loggerCommand: "/usr/bin/logger",
        mvCommand: "/bin/mv",
        openCommand: "/usr/bin/open",
        lsregisterCommand: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    )

    /// Test-only script builder with injectable tool paths and fast wait intervals so unit tests
    /// can execute the exact wait/timeout/rollback/relaunch/fallback/archive-preservation shell paths
    /// safely inside isolated temporary directories.
    internal static func makeScriptForTesting(
        fastWaitTicks: Int = 2,
        fastWaitIntervalLiteral: String = "0.02",
        slowWaitIntervalLiteral: String = "0.02",
        maxWaitTicks: Int = 5,
        relaunchRetryDelayLiteral: String = "0.02",
        loggerCommand: String = "/usr/bin/logger",
        mvCommand: String = "/bin/mv",
        openCommand: String = "/usr/bin/open",
        lsregisterCommand: String = "/usr/bin/true"
    ) -> String {
        buildScript(
            fastWaitTicks: fastWaitTicks,
            fastWaitIntervalLiteral: fastWaitIntervalLiteral,
            slowWaitIntervalLiteral: slowWaitIntervalLiteral,
            maxWaitTicks: maxWaitTicks,
            relaunchRetryDelayLiteral: relaunchRetryDelayLiteral,
            loggerCommand: loggerCommand,
            mvCommand: mvCommand,
            openCommand: openCommand,
            lsregisterCommand: lsregisterCommand
        )
    }

    private static func formatCommandPath(_ path: String) -> String {
        if path.contains(where: { $0.isWhitespace }) {
            return "\"\(path)\""
        }
        return path
    }

    private static func buildScript(
        fastWaitTicks: Int,
        fastWaitIntervalLiteral: String,
        slowWaitIntervalLiteral: String,
        maxWaitTicks: Int,
        relaunchRetryDelayLiteral: String,
        loggerCommand: String,
        mvCommand: String,
        openCommand: String,
        lsregisterCommand: String
    ) -> String {
        let loggerBin = formatCommandPath(loggerCommand)
        let mvBin = formatCommandPath(mvCommand)
        let openBin = formatCommandPath(openCommand)
        let lsregisterBin = formatCommandPath(lsregisterCommand)

        return """
        #!/bin/sh
        set -eu
        trap '' HUP

        PARENT_PID="$1"
        TARGET_APP="$2"
        INCOMING_APP="$3"
        STAGING_ROOT="$4"
        DOWNLOADED_FILE="${5:-}"

        case "$PARENT_PID" in
            ''|*[!0-9]*) exit 1;;
        esac
        if [ "${#PARENT_PID}" -gt 10 ] || [ "$PARENT_PID" -le 0 ]; then
            exit 1
        fi

        PARENT_DIR="$(/usr/bin/dirname "$TARGET_APP")"
        APP_NAME="$(/usr/bin/basename "$TARGET_APP")"
        BACKUP_APP="${PARENT_DIR}/.${APP_NAME}.backup.$$.$(/bin/date +%s)"

        SWAPPED=0
        RELAUNCHED=0

        log_event() {
            \(loggerBin) -t \(loggerTag) "$1" >/dev/null 2>&1 || true
        }

        cleanup_on_exit() {
            /bin/rm -rf "$STAGING_ROOT" || true
            if [ "$SWAPPED" -eq 0 ]; then
                /bin/rm -rf "$INCOMING_APP" || true
            fi
            if [ "$RELAUNCHED" -eq 1 ]; then
                /bin/rm -rf "$BACKUP_APP" || true
                if [ -n "$DOWNLOADED_FILE" ]; then
                    /bin/rm -f "$DOWNLOADED_FILE" || true
                fi
            fi
        }
        trap cleanup_on_exit EXIT

        # Wait up to 30 seconds for the running VelaShot instance to release locks and exit cleanly
        # using adaptive polling (20 x 0.05s fast burst, then 145 x 0.2s steady polls).
        log_event "Waiting for previous instance to exit (pid=${PARENT_PID})"
        WAIT_TICKS=0
        while kill -0 "$PARENT_PID" 2>/dev/null; do
            if [ "$WAIT_TICKS" -lt \(fastWaitTicks) ]; then
                /bin/sleep \(fastWaitIntervalLiteral)
            else
                /bin/sleep \(slowWaitIntervalLiteral)
            fi
            WAIT_TICKS=$((WAIT_TICKS + 1))
            if [ "$WAIT_TICKS" -ge \(maxWaitTicks) ]; then
                log_event "Timed out waiting for previous instance to exit (pid=${PARENT_PID}); aborting swap and preserving update archive"
                exit 1
            fi
        done
        log_event "Previous instance exited after ${WAIT_TICKS} ticks; starting atomic bundle swap"

        if [ ! -d "$INCOMING_APP" ]; then
            log_event "Pre-staged incoming bundle missing; aborting swap and preserving update archive"
            exit 1
        fi

        if [ -e "$TARGET_APP" ]; then
            BACKUP_BASE="$BACKUP_APP"
            BACKUP_SEQ=0
            while [ -e "$BACKUP_APP" ] || [ -L "$BACKUP_APP" ]; do
                BACKUP_SEQ=$((BACKUP_SEQ + 1))
                if [ "$BACKUP_SEQ" -gt 10 ]; then
                    log_event "Backup destination collision; aborting swap and preserving update archive"
                    exit 1
                fi
                BACKUP_APP="${BACKUP_BASE}.${BACKUP_SEQ}"
            done
            if [ ! -e "$BACKUP_APP" ] && [ ! -L "$BACKUP_APP" ]; then
                if ! \(mvBin) "$TARGET_APP" "$BACKUP_APP"; then
                    log_event "Failed to move current bundle to backup; aborting swap and preserving update archive"
                    exit 1
                fi
            else
                log_event "Backup destination already exists; aborting swap and preserving update archive"
                exit 1
            fi
        fi

        if ! \(mvBin) "$INCOMING_APP" "$TARGET_APP"; then
            log_event "Atomic bundle swap failed; rolling back to previous bundle"
            # Roll back immediately if swap fails.
            if [ -e "$BACKUP_APP" ]; then
                if \(mvBin) "$BACKUP_APP" "$TARGET_APP"; then
                    log_event "Rollback to previous bundle succeeded; update archive preserved"
                else
                    log_event "Rollback to previous bundle failed; backup bundle and update archive preserved"
                fi
            fi
            exit 1
        fi
        SWAPPED=1

        /usr/bin/touch "$TARGET_APP" || true

        # Retry `open -n "$TARGET_APP"`, then fall back to `/usr/bin/open "$TARGET_APP"`.
        if \(openBin) -n "$TARGET_APP"; then
            RELAUNCHED=1
        else
            /bin/sleep \(relaunchRetryDelayLiteral)
            if \(openBin) -n "$TARGET_APP"; then
                RELAUNCHED=1
            else
                log_event "Relaunch with open -n failed after retry; falling back to open"
                if \(openBin) "$TARGET_APP"; then
                    RELAUNCHED=1
                fi
            fi
        fi

        if [ "$RELAUNCHED" -ne 1 ]; then
            log_event "Bundle swap succeeded but relaunch failed; preserving backup bundle and update archive"
            exit 1
        fi

        # Refresh LaunchServices asynchronously after relaunch succeeds.
        (\(lsregisterBin) -f "$TARGET_APP" </dev/null >/dev/null 2>&1 || true) </dev/null >/dev/null 2>&1 &
        log_event "Atomic bundle swap and relaunch succeeded"
        """
    }
}
