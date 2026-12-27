#!/bin/bash

# BLE proximity auto-lock / auto-unlock controller (macOS Bash 3.2 compatible).
# Uses a persistent streaming BLE scanner with a 3-state edge-triggered machine
# (PRESENT / AWAY_LOCKED / AWAY_MANUAL) and HIDIdleTime fallback when offline.

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ===== User Configuration =====
UUID="${BLEUNLOCK_UUID:-xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}"
SCANNER_BIN="${BLEUNLOCK_SCANNER_BIN:-${SCRIPT_DIR}/ble_scanner_tool}"

# Unlock behavior:
#   "auto"      - fetch login password on demand from macOS Keychain (no plaintext in script)
#   "wake_only" - wake display only without storing or typing any password
UNLOCK_MODE="${BLEUNLOCK_UNLOCK_MODE:-auto}"
KEYCHAIN_SERVICE="${BLEUNLOCK_KEYCHAIN_SERVICE:-bleunlock}"
KEYCHAIN_ACCOUNT="${BLEUNLOCK_KEYCHAIN_ACCOUNT:-${USER}}"

# Scanner mode:
#   0 - Active mode (2s readRSSI while connected) with automatic fallback to passive scan
#   1 - Passive scan only (use if active connect interferes with other Bluetooth devices)
PASSIVE_ONLY="${BLEUNLOCK_PASSIVE_ONLY:-0}"
ACTIVE_INTERVAL="${BLEUNLOCK_ACTIVE_INTERVAL:-2}"
FALLBACK_TIMEOUT="${BLEUNLOCK_FALLBACK_TIMEOUT:-10}"
TICK_INTERVAL="${BLEUNLOCK_TICK_INTERVAL:-2}"

# RSSI & timeout thresholds:
UNLOCK_RSSI="${BLEUNLOCK_UNLOCK_RSSI:--60}"
UNLOCK_CONFIRM_COUNT="${BLEUNLOCK_UNLOCK_CONFIRM_COUNT:-1}"
REARM_CONFIRM_COUNT="${BLEUNLOCK_REARM_CONFIRM_COUNT:-2}"
LOCK_RSSI="${BLEUNLOCK_LOCK_RSSI:--80}"
RSSI_WINDOW_SIZE="${BLEUNLOCK_RSSI_WINDOW_SIZE:-5}"
PROXIMITY_TIMEOUT="${BLEUNLOCK_PROXIMITY_TIMEOUT:-10}"
SIGNAL_TIMEOUT="${BLEUNLOCK_SIGNAL_TIMEOUT:-60}"

# Offline manual-unlock idle fallback:
#   0 disables idle auto-lock in AWAY_MANUAL; >0 locks after N seconds of no keyboard/mouse input.
MANUAL_IDLE_TIMEOUT="${BLEUNLOCK_MANUAL_IDLE_TIMEOUT:-180}"
RESPECT_DISPLAY_ASSERTION="${BLEUNLOCK_RESPECT_DISPLAY_ASSERTION:-1}"
TYPING_GRACE_SEC="${BLEUNLOCK_TYPING_GRACE_SEC:-5}"

# Runtime paths (user-private directories instead of world-writable /tmp)
STATE_DIR="${BLEUNLOCK_STATE_DIR:-${HOME}/Library/Caches/bleunlock}"
PID_FILE="${STATE_DIR}/bleunlock.pid"
LOG_FILE="${BLEUNLOCK_LOG_FILE:-}"
DEBUG_LOG="${BLEUNLOCK_DEBUG:-0}"

# ===== Runtime State =====
state="UNKNOWN"
allow_auto_unlock=0
last_seen_ts=0
away_since_ts=0
unlock_confirm_count=0
last_confirm_ts=0
system_sleeping=0
bt_off=0
last_screen_state="unlocked"
lock_confirmed=1
last_ble_lock_ts=0
last_ble_unlock_ts=0
smoothed_rssi=-100
rssi_window=()

SCANNER_PID=""
RUNTIME_DIR=""
FATAL_SCANNER_ERROR=0
STOP_REQUESTED=0
CLEANED_UP=0

# ===== Logging =====
log() {
	local level="$1"
	shift
	if [[ "$level" == "DEBUG" && "$DEBUG_LOG" != "1" ]]; then
		return
	fi
	local ts
	ts="$(date '+%Y-%m-%d %H:%M:%S')"
	printf '[%s] [%s] %s\n' "$ts" "$level" "$*"
}

# ===== Keychain Helpers =====
has_keychain_password() {
	security find-generic-password -a "$KEYCHAIN_ACCOUNT" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1
}

fetch_password() {
	security find-generic-password -a "$KEYCHAIN_ACCOUNT" -s "$KEYCHAIN_SERVICE" -w 2>/dev/null
}

set_keychain_password() {
	printf 'Storing macOS login password in Keychain (%s/%s).\n' "$KEYCHAIN_SERVICE" "$KEYCHAIN_ACCOUNT" >&2
	printf 'Follow the macOS prompt below (password never passes through shell argv or history):\n' >&2

	# Pass -w as the last option so security(1) prompts directly on /dev/tty without argv exposure.
	# Trust /usr/bin/security so locked-screen lookups succeed without interactive dialogs.
	if ! security add-generic-password -U -a "$KEYCHAIN_ACCOUNT" -s "$KEYCHAIN_SERVICE" -T /usr/bin/security -w; then
		printf 'ERROR: Failed to store password in macOS Keychain.\n' >&2
		return 1
	fi

	if ! fetch_password >/dev/null; then
		printf 'ERROR: Password stored, but verification read failed.\n' >&2
		return 1
	fi

	printf 'Password stored securely in macOS Keychain (%s/%s).\n' "$KEYCHAIN_SERVICE" "$KEYCHAIN_ACCOUNT"
	return 0
}

delete_keychain_password() {
	if security delete-generic-password -a "$KEYCHAIN_ACCOUNT" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1; then
		printf 'Deleted Keychain entry (%s/%s).\n' "$KEYCHAIN_SERVICE" "$KEYCHAIN_ACCOUNT"
	else
		printf 'No Keychain entry found for (%s/%s).\n' "$KEYCHAIN_SERVICE" "$KEYCHAIN_ACCOUNT"
	fi
}

# ===== System Queries & Actions =====
is_locked() {
	if ioreg -n Root -d1 2>/dev/null | grep -q '"IOConsoleLocked" = Yes'; then
		echo "locked"
	else
		echo "unlocked"
	fi
}

get_idle_sec() {
	local idle
	idle="$(ioreg -c IOHIDSystem 2>/dev/null | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}')"
	if [[ "$idle" =~ ^[0-9]+$ ]]; then
		echo "$idle"
	else
		echo 0
	fi
}

has_display_sleep_assertion() {
	pmset -g assertions 2>/dev/null | awk '$1 == "PreventUserIdleDisplaySleep" && $2 == "1" {found=1} END {exit !found}'
}

lock_screen() {
	if [[ "$(is_locked)" == "unlocked" ]]; then
		log "INFO" "Action: locking screen"
		open -a ScreenSaverEngine
	fi
}

unlock_screen() {
	if [[ "$(is_locked)" != "locked" ]]; then
		return 0
	fi

	log "INFO" "Action: waking display (mode=$UNLOCK_MODE)"
	pmset wakenow >/dev/null 2>&1
	caffeinate -u -t 2 >/dev/null 2>&1

	if [[ "$UNLOCK_MODE" == "wake_only" ]]; then
		return 0
	fi

	if [[ "$(is_locked)" != "locked" ]]; then
		return 0
	fi

	if ! command -v cliclick >/dev/null 2>&1; then
		log "ERROR" "cliclick not found in PATH; cannot type unlock password"
		return 1
	fi

	local pw
	pw="$(fetch_password)" || {
		log "WARN" "Keychain password unavailable; run '$0 --set-password' or set BLEUNLOCK_UNLOCK_MODE=wake_only"
		return 1
	}
	if [[ -z "$pw" ]]; then
		log "WARN" "Keychain password is empty; skipping auto-unlock"
		return 1
	fi

	log "INFO" "Action: unlocking screen via Keychain credentials"
	# Prefer stdin mode (-f -) so credentials never appear in process arguments.
	# Fall back to argv only when password ends with whitespace (cliclick -f strips trailing spaces).
	if [[ "$pw" != *[[:space:]] && "$pw" != *$'\n'* ]]; then
		printf 'kp:arrow-up\nkp:arrow-up\nwait:150\nt:%s\nwait:100\nkp:enter\nkp:enter\n' "$pw" \
			| cliclick -f - >/dev/null 2>&1
	else
		cliclick kp:arrow-up kp:arrow-up wait:150 "t:$pw" wait:100 kp:enter kp:enter >/dev/null 2>&1
	fi
}

# ===== RSSI Smoothing (Pure Bash 3.2 Median Filter) =====
reset_rssi_window() {
	if (( $# > 0 )); then
		rssi_window=("$1")
		smoothed_rssi="$1"
	else
		rssi_window=()
		smoothed_rssi=-100
	fi
}

push_rssi_sample() {
	local val="$1"
	rssi_window+=("$val")
	while (( ${#rssi_window[@]} > RSSI_WINDOW_SIZE )); do
		rssi_window=("${rssi_window[@]:1}")
	done

	local n=${#rssi_window[@]}
	if (( n == 0 )); then
		smoothed_rssi=-100
		return
	fi

	local sorted=("${rssi_window[@]}")
	local i j key
	for (( i = 1; i < n; i++ )); do
		key=${sorted[i]}
		j=$(( i - 1 ))
		while (( j >= 0 )); do
			if (( sorted[j] <= key )); then
				break
			fi
			sorted[j + 1]=${sorted[j]}
			j=$(( j - 1 ))
		done
		sorted[j + 1]=$key
	done
	smoothed_rssi=${sorted[n / 2]}
}

# ===== State Machine Helpers =====
is_int() {
	[[ "$1" =~ ^-?[0-9]+$ ]]
}

typing_grace_active() {
	if (( TYPING_GRACE_SEC <= 0 )); then
		return 1
	fi
	if [[ "$last_screen_state" != "unlocked" ]]; then
		return 1
	fi
	local idle_sec
	idle_sec="$(get_idle_sec)"
	if (( idle_sec < TYPING_GRACE_SEC )); then
		return 0
	fi
	return 1
}

reset_confirm_state() {
	unlock_confirm_count=0
	last_confirm_ts=0
}

trigger_ble_lock() {
	local ts="$1"
	local reason="$2"

	state="AWAY_LOCKED"
	away_since_ts=0
	reset_confirm_state
	reset_rssi_window

	if [[ "$(is_locked)" == "unlocked" ]]; then
		allow_auto_unlock=1
		last_ble_lock_ts="$ts"
		lock_confirmed=0
		log "INFO" "State PRESENT -> AWAY_LOCKED (reason=$reason); locking screen"
		lock_screen
		last_screen_state="locked"
	else
		# Screen was already locked manually while nearby; now that device left, re-enable unlock on return.
		allow_auto_unlock=1
		lock_confirmed=1
		last_screen_state="locked"
		log "INFO" "State PRESENT -> AWAY_LOCKED (reason=$reason, already locked); auto-unlock armed"
	fi
}

sync_screen_state() {
	local ts="$1"
	local source="$2"
	local cur_screen="$source"

	if [[ "$source" == "poll" ]]; then
		cur_screen="$(is_locked)"
	fi

	if [[ "$cur_screen" == "locked" ]]; then
		lock_confirmed=1
	fi

	if [[ "$cur_screen" == "$last_screen_state" ]]; then
		return
	fi

	if [[ "$last_screen_state" == "locked" && "$cur_screen" == "unlocked" ]]; then
		# ScreenSaverEngine locks asynchronously; avoid misreading an early poll as manual unlock.
		# An explicit UNLOCKED notification from macOS is authoritative and bypasses this guard.
		if [[ "$source" == "poll" && "$state" == "AWAY_LOCKED" ]] && (( lock_confirmed == 0 && ts - last_ble_lock_ts <= 5 )); then
			log "DEBUG" "Waiting for lock screen to settle (dt=$(( ts - last_ble_lock_ts ))s)"
			return
		fi

		# Distinguish user manual unlock from our own recent auto-unlock.
		if [[ "$state" == "PRESENT" ]] && (( ts - last_ble_unlock_ts <= 8 )); then
			log "DEBUG" "Confirmed BLE-initiated unlock"
		else
			allow_auto_unlock=0
			if [[ "$state" == "AWAY_LOCKED" ]]; then
				state="AWAY_MANUAL"
				away_since_ts=0
				reset_confirm_state
				log "INFO" "Manual unlock while device away -> AWAY_MANUAL (idle_timeout=${MANUAL_IDLE_TIMEOUT}s)"
			elif [[ "$state" == "UNKNOWN" ]]; then
				last_seen_ts="$ts"
				log "INFO" "Screen unlocked during startup probe"
			else
				log "INFO" "Manual unlock detected in state=$state"
			fi
		fi
	elif [[ "$last_screen_state" == "unlocked" && "$cur_screen" == "locked" ]]; then
		if (( ts - last_ble_lock_ts <= 5 )); then
			log "DEBUG" "Confirmed controller-initiated lock"
		else
			if [[ "$state" == "PRESENT" ]]; then
				allow_auto_unlock=0
				log "INFO" "Manual lock while device present -> auto-unlock suppressed until departure"
			elif [[ "$state" == "AWAY_MANUAL" ]]; then
				state="AWAY_LOCKED"
				allow_auto_unlock=1
				lock_confirmed=1
				away_since_ts=0
				reset_confirm_state
				log "INFO" "Manual lock in AWAY_MANUAL -> AWAY_LOCKED (auto-unlock armed on return)"
			elif [[ "$state" == "UNKNOWN" ]]; then
				allow_auto_unlock=0
				log "INFO" "Screen locked during startup probe"
			fi
		fi
	fi

	last_screen_state="$cur_screen"
}

handle_rssi_event() {
	local ts="$1"
	local rssi="$2"
	local mode="${3:-unknown}"

	if ! is_int "$ts" || ! is_int "$rssi"; then
		log "WARN" "Ignoring malformed RSSI event: ts=$ts rssi=$rssi"
		return
	fi
	if (( rssi >= 0 || rssi <= -127 )); then
		log "DEBUG" "Dropping invalid RSSI=$rssi"
		return
	fi

	bt_off=0
	last_seen_ts="$ts"

	case "$state" in
		UNKNOWN)
			if (( rssi >= UNLOCK_RSSI )); then
				state="PRESENT"
				away_since_ts=0
				reset_confirm_state
				reset_rssi_window "$rssi"
				log "INFO" "Initial state UNKNOWN -> PRESENT (rssi=$rssi, mode=$mode)"
			else
				push_rssi_sample "$rssi"
				if [[ "$last_screen_state" == "locked" ]]; then
					state="AWAY_LOCKED"
					away_since_ts=0
					reset_confirm_state
					log "INFO" "Initial state UNKNOWN -> AWAY_LOCKED (rssi=$rssi)"
				elif (( smoothed_rssi < LOCK_RSSI )); then
					if (( away_since_ts == 0 )); then
						away_since_ts="$ts"
					elif (( ts - away_since_ts >= PROXIMITY_TIMEOUT )); then
						state="AWAY_MANUAL"
						away_since_ts=0
						reset_confirm_state
						log "INFO" "Initial state UNKNOWN -> AWAY_MANUAL (weak signal at startup, median=$smoothed_rssi)"
					fi
				else
					away_since_ts=0
				fi
			fi
			;;

		AWAY_LOCKED)
			if (( rssi >= UNLOCK_RSSI )); then
				if (( unlock_confirm_count == 0 || ts > last_confirm_ts )); then
					unlock_confirm_count=$(( unlock_confirm_count + 1 ))
					last_confirm_ts="$ts"
				fi
				log "DEBUG" "AWAY_LOCKED close sample $unlock_confirm_count/$UNLOCK_CONFIRM_COUNT (rssi=$rssi, mode=$mode)"
				if (( unlock_confirm_count >= UNLOCK_CONFIRM_COUNT )); then
					state="PRESENT"
					away_since_ts=0
					reset_confirm_state
					reset_rssi_window "$rssi"
					if (( allow_auto_unlock == 1 )) && [[ "$(is_locked)" == "locked" ]]; then
						allow_auto_unlock=0
						last_ble_unlock_ts="$ts"
						log "INFO" "State AWAY_LOCKED -> PRESENT (rssi=$rssi, mode=$mode); unlocking screen"
						unlock_screen
					else
						log "INFO" "State AWAY_LOCKED -> PRESENT (rssi=$rssi, mode=$mode, allow_auto_unlock=$allow_auto_unlock)"
					fi
				fi
			else
				reset_confirm_state
			fi
			;;

		AWAY_MANUAL)
			if (( rssi >= UNLOCK_RSSI )); then
				if (( unlock_confirm_count == 0 || ts > last_confirm_ts )); then
					unlock_confirm_count=$(( unlock_confirm_count + 1 ))
					last_confirm_ts="$ts"
				fi
				log "DEBUG" "AWAY_MANUAL re-arm sample $unlock_confirm_count/$REARM_CONFIRM_COUNT (rssi=$rssi, mode=$mode)"
				if (( unlock_confirm_count >= REARM_CONFIRM_COUNT )); then
					state="PRESENT"
					away_since_ts=0
					reset_confirm_state
					reset_rssi_window "$rssi"
					log "INFO" "State AWAY_MANUAL -> PRESENT (rssi=$rssi, mode=$mode); BLE auto-lock re-armed"
				fi
			else
				reset_confirm_state
			fi
			;;

		PRESENT)
			push_rssi_sample "$rssi"
			log "DEBUG" "PRESENT rssi=$rssi median=$smoothed_rssi mode=$mode"
			if (( smoothed_rssi >= LOCK_RSSI )); then
				if (( away_since_ts != 0 )); then
					log "DEBUG" "Proximity timer canceled (median=$smoothed_rssi >= $LOCK_RSSI)"
					away_since_ts=0
				fi
			else
				if (( away_since_ts == 0 )); then
					away_since_ts="$ts"
					log "DEBUG" "Proximity timer started (median=$smoothed_rssi < $LOCK_RSSI)"
				elif (( ts - away_since_ts >= PROXIMITY_TIMEOUT )); then
					if typing_grace_active; then
						log "DEBUG" "Deferring away lock during active typing grace"
					else
						trigger_ble_lock "$ts" "away(median=${smoothed_rssi})"
					fi
				fi
			fi
			;;
	esac
}

handle_tick_event() {
	local ts="$1"
	if ! is_int "$ts"; then
		return
	fi
	if (( system_sleeping == 1 )); then
		return
	fi

	sync_screen_state "$ts" "poll"

	case "$state" in
		UNKNOWN)
			if (( bt_off == 0 && last_seen_ts > 0 && ts - last_seen_ts >= SIGNAL_TIMEOUT )); then
				if [[ "$last_screen_state" == "locked" ]]; then
					state="AWAY_LOCKED"
					log "INFO" "Initial state UNKNOWN -> AWAY_LOCKED (no signal for ${SIGNAL_TIMEOUT}s)"
				else
					state="AWAY_MANUAL"
					log "INFO" "Initial state UNKNOWN -> AWAY_MANUAL (no signal at startup; idle fallback active)"
				fi
			fi
			;;

		PRESENT)
			if (( bt_off == 1 )); then
				return
			fi
			if (( away_since_ts > 0 && ts - away_since_ts >= PROXIMITY_TIMEOUT )); then
				if typing_grace_active; then
					log "DEBUG" "Deferring away lock on tick during active typing grace"
				else
					trigger_ble_lock "$ts" "away(median=${smoothed_rssi})"
					return
				fi
			fi
			if (( last_seen_ts > 0 && ts - last_seen_ts >= SIGNAL_TIMEOUT )); then
				if typing_grace_active; then
					log "DEBUG" "Deferring lost-signal lock on tick during active typing grace"
				else
					trigger_ble_lock "$ts" "lost(${SIGNAL_TIMEOUT}s)"
					return
				fi
			fi
			;;

		AWAY_MANUAL)
			if [[ "$last_screen_state" == "unlocked" ]] && (( MANUAL_IDLE_TIMEOUT > 0 )); then
				local idle_sec
				idle_sec="$(get_idle_sec)"
				if (( idle_sec >= MANUAL_IDLE_TIMEOUT )); then
					if (( RESPECT_DISPLAY_ASSERTION == 1 )) && has_display_sleep_assertion; then
						log "DEBUG" "Deferring AWAY_MANUAL idle lock (PreventUserIdleDisplaySleep=1, idle=${idle_sec}s)"
					else
						state="AWAY_LOCKED"
						allow_auto_unlock=1
						lock_confirmed=0
						last_ble_lock_ts="$ts"
						away_since_ts=0
						reset_confirm_state
						log "INFO" "State AWAY_MANUAL -> AWAY_LOCKED (idle=${idle_sec}s >= ${MANUAL_IDLE_TIMEOUT}s); locking screen"
						lock_screen
						last_screen_state="locked"
					fi
				fi
			fi
			;;

		AWAY_LOCKED)
			# Stable state: never re-lock until device returns or user unlocks manually.
			;;
	esac
}

handle_event_line() {
	local line="$1"
	local ev ts arg1 arg2
	read -r ev ts arg1 arg2 <<< "$line"

	case "$ev" in
		RSSI)
			handle_rssi_event "$ts" "$arg1" "$arg2"
			;;
		TICK)
			handle_tick_event "$ts"
			;;
		LOCKED)
			if is_int "$ts"; then
				sync_screen_state "$ts" "locked"
			fi
			;;
		UNLOCKED)
			if is_int "$ts"; then
				sync_screen_state "$ts" "unlocked"
			fi
			;;
		SYSTEM_SLEEP)
			system_sleeping=1
			away_since_ts=0
			reset_confirm_state
			log "INFO" "System going to sleep; pausing proximity/signal timers"
			;;
		SYSTEM_WAKE)
			system_sleeping=0
			if is_int "$ts"; then
				last_seen_ts="$ts"
			fi
			away_since_ts=0
			reset_confirm_state
			log "INFO" "System woke up; resetting signal timers"
			;;
		BT_OFF)
			bt_off=1
			away_since_ts=0
			reset_confirm_state
			reset_rssi_window
			if [[ "$state" == "PRESENT" ]]; then
				if [[ "$(is_locked)" == "locked" ]]; then
					state="AWAY_LOCKED"
					last_screen_state="locked"
				else
					state="AWAY_MANUAL"
					last_screen_state="unlocked"
				fi
				log "WARN" "Mac Bluetooth powered off -> switching to $state (idle fallback active if unlocked)"
			else
				log "WARN" "Mac Bluetooth powered off"
			fi
			;;
		BT_ON)
			bt_off=0
			if is_int "$ts"; then
				last_seen_ts="$ts"
			fi
			away_since_ts=0
			reset_confirm_state
			log "INFO" "Mac Bluetooth powered on"
			;;
		MODE)
			log "INFO" "Scanner mode -> ${arg1} (${arg2})"
			;;
		READY)
			if is_int "$ts"; then
				last_seen_ts="$ts"
			fi
			log "INFO" "Scanner ready (configured=${arg1}, target=${UUID})"
			;;
		ERROR)
			log "ERROR" "Scanner fatal error: ${line#* * }"
			FATAL_SCANNER_ERROR=1
			;;
		"")
			;;
		*)
			log "DEBUG" "Ignoring unknown scanner line: $line"
			;;
	esac
}

# ===== Process Lifecycle & Single-Instance Management =====
ensure_state_dir() {
	mkdir -p "$STATE_DIR"
	chmod 700 "$STATE_DIR" 2>/dev/null || true
	if [[ -n "$LOG_FILE" ]]; then
		mkdir -p "$(dirname "$LOG_FILE")"
	fi
}

is_running_pid() {
	local pid="$1"
	[[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

is_bleunlock_pid() {
	local pid="$1"
	is_running_pid "$pid" || return 1
	local cmd
	cmd="$(ps -p "$pid" -o command= 2>/dev/null)" || return 1
	[[ "$cmd" == *bleunlock.sh* ]]
}

read_pid_file() {
	if [[ -f "$PID_FILE" ]]; then
		tr -dc '0-9' < "$PID_FILE"
	fi
}

cleanup() {
	if (( CLEANED_UP == 1 )); then
		return
	fi
	CLEANED_UP=1

	if [[ -n "$SCANNER_PID" ]] && is_running_pid "$SCANNER_PID"; then
		kill "$SCANNER_PID" 2>/dev/null || true
		wait "$SCANNER_PID" 2>/dev/null || true
	fi
	if [[ -n "$RUNTIME_DIR" && -d "$RUNTIME_DIR" ]]; then
		rm -rf "$RUNTIME_DIR"
	fi
	local cur_pid
	cur_pid="$(read_pid_file)"
	if [[ "$cur_pid" == "$$" ]]; then
		rm -f "$PID_FILE"
	fi
}

on_signal() {
	STOP_REQUESTED=1
	cleanup
	exit 0
}

stop_daemon() {
	local pid
	pid="$(read_pid_file)"
	if [[ -z "$pid" ]] || ! is_bleunlock_pid "$pid"; then
		rm -f "$PID_FILE"
		printf 'bleunlock is not running.\n'
		return 0
	fi
	kill "$pid" 2>/dev/null || true
	local i
	for (( i = 0; i < 20; i++ )); do
		if ! is_running_pid "$pid"; then
			rm -f "$PID_FILE"
			printf 'Stopped bleunlock (PID %s).\n' "$pid"
			return 0
		fi
		sleep 0.2
	done
	kill -9 "$pid" 2>/dev/null || true
	rm -f "$PID_FILE"
	printf 'Force-stopped bleunlock (PID %s).\n' "$pid"
}

show_status() {
	local pid
	pid="$(read_pid_file)"
	if [[ -n "$pid" ]] && is_bleunlock_pid "$pid"; then
		printf 'Status:   running (PID %s)\n' "$pid"
	else
		printf 'Status:   stopped\n'
	fi
	printf 'Target:   %s\n' "$UUID"
	printf 'Mode:     unlock=%s, passive_only=%s, idle_timeout=%ss\n' "$UNLOCK_MODE" "$PASSIVE_ONLY" "$MANUAL_IDLE_TIMEOUT"
	if has_keychain_password; then
		printf 'Keychain: configured (%s/%s)\n' "$KEYCHAIN_SERVICE" "$KEYCHAIN_ACCOUNT"
	else
		printf 'Keychain: NOT configured (run: %s --set-password)\n' "$0"
	fi
	if [[ -n "$LOG_FILE" ]]; then
		printf 'Log:      %s\n' "$LOG_FILE"
	else
		printf 'Log:      disabled (use --foreground to view live logs)\n'
	fi
}

validate_prereqs() {
	if [[ ! "$UUID" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
		printf 'ERROR: Please set UUID in bleunlock.sh (or BLEUNLOCK_UUID) to your BLE device UUID.\n' >&2
		return 1
	fi
	if ! is_int "$UNLOCK_RSSI" || ! is_int "$LOCK_RSSI" || ! is_int "$RSSI_WINDOW_SIZE" \
		|| ! is_int "$UNLOCK_CONFIRM_COUNT" || ! is_int "$REARM_CONFIRM_COUNT" \
		|| ! is_int "$PROXIMITY_TIMEOUT" || ! is_int "$SIGNAL_TIMEOUT" \
		|| ! is_int "$MANUAL_IDLE_TIMEOUT" || ! is_int "$TYPING_GRACE_SEC"; then
		printf 'ERROR: Numeric configuration parameter is not a valid integer.\n' >&2
		return 1
	fi
	if (( LOCK_RSSI > UNLOCK_RSSI )); then
		printf 'ERROR: LOCK_RSSI (%d) must be <= UNLOCK_RSSI (%d).\n' "$LOCK_RSSI" "$UNLOCK_RSSI" >&2
		return 1
	fi
	if (( RSSI_WINDOW_SIZE < 1 || UNLOCK_CONFIRM_COUNT < 1 || REARM_CONFIRM_COUNT < 1 || PROXIMITY_TIMEOUT < 1 || SIGNAL_TIMEOUT < 5 || MANUAL_IDLE_TIMEOUT < 0 || TYPING_GRACE_SEC < 0 )); then
		printf 'ERROR: One or more configuration thresholds are out of valid bounds.\n' >&2
		return 1
	fi
	if [[ "$UNLOCK_MODE" != "auto" && "$UNLOCK_MODE" != "wake_only" ]]; then
		printf 'ERROR: Invalid UNLOCK_MODE=%s (must be "auto" or "wake_only").\n' "$UNLOCK_MODE" >&2
		return 1
	fi
	if [[ ! -x "$SCANNER_BIN" ]]; then
		printf 'ERROR: Scanner binary not executable: %s (run ./build.sh first)\n' "$SCANNER_BIN" >&2
		return 1
	fi
	if [[ "$UNLOCK_MODE" == "auto" ]]; then
		if ! has_keychain_password; then
			printf 'ERROR: Keychain password not set for %s/%s.\n' "$KEYCHAIN_SERVICE" "$KEYCHAIN_ACCOUNT" >&2
			printf 'Run "%s --set-password" first, or set BLEUNLOCK_UNLOCK_MODE=wake_only.\n' "$0" >&2
			return 1
		fi
		if ! command -v cliclick >/dev/null 2>&1; then
			printf 'ERROR: cliclick not found in PATH (required when UNLOCK_MODE=auto).\n' >&2
			return 1
		fi
	fi
	return 0
}

run_foreground() {
	ensure_state_dir
	validate_prereqs || exit 1

	local existing_pid
	existing_pid="$(read_pid_file)"
	if [[ -n "$existing_pid" && "$existing_pid" != "$$" ]] && is_bleunlock_pid "$existing_pid"; then
		printf 'bleunlock is already running (PID %s).\n' "$existing_pid" >&2
		exit 1
	fi

	printf '%s\n' "$$" > "$PID_FILE"
	STOP_REQUESTED=0
	CLEANED_UP=0
	trap cleanup EXIT
	trap on_signal INT TERM

	last_screen_state="$(is_locked)"
	last_seen_ts="$(date +%s)"
	log "INFO" "Starting bleunlock (PID=$$, screen=${last_screen_state}, unlock_mode=${UNLOCK_MODE}, lock_rssi=${LOCK_RSSI}, unlock_rssi=${UNLOCK_RSSI}, idle_timeout=${MANUAL_IDLE_TIMEOUT}s)"

	local scanner_args=(--stream "$UUID" --active-interval "$ACTIVE_INTERVAL" --fallback-timeout "$FALLBACK_TIMEOUT" --tick-interval "$TICK_INTERVAL")
	if (( PASSIVE_ONLY == 1 )); then
		scanner_args+=(--passive)
	fi

	local fifo line exit_code
	while (( STOP_REQUESTED == 0 )); do
		FATAL_SCANNER_ERROR=0
		RUNTIME_DIR="$(mktemp -d "${STATE_DIR}/run.XXXXXX")"
		fifo="${RUNTIME_DIR}/events.fifo"
		mkfifo -m 600 "$fifo"

		"$SCANNER_BIN" "${scanner_args[@]}" >"$fifo" &
		SCANNER_PID=$!

		while IFS= read -r line; do
			handle_event_line "$line"
		done < "$fifo"

		wait "$SCANNER_PID" 2>/dev/null
		exit_code=$?
		SCANNER_PID=""
		rm -rf "$RUNTIME_DIR"
		RUNTIME_DIR=""

		if (( STOP_REQUESTED == 1 )); then
			break
		fi
		if (( FATAL_SCANNER_ERROR == 1 )); then
			log "ERROR" "Exiting due to fatal scanner error (code=$exit_code)"
			exit 1
		fi

		log "WARN" "Scanner exited unexpectedly (code=$exit_code); restarting in 2s"
		sleep 2
	done
}

start_background() {
	ensure_state_dir
	validate_prereqs || exit 1

	local existing_pid
	existing_pid="$(read_pid_file)"
	if [[ -n "$existing_pid" ]] && is_bleunlock_pid "$existing_pid"; then
		printf 'bleunlock is already running (PID %s).\n' "$existing_pid"
		return 0
	fi

	local log_target="${LOG_FILE:-/dev/null}"
	nohup "$0" --foreground >>"$log_target" 2>&1 </dev/null &
	local child_pid=$!
	sleep 0.3
	if is_running_pid "$child_pid"; then
		if [[ -n "$LOG_FILE" ]]; then
			printf 'Started bleunlock in background (PID %s). Log: %s\n' "$child_pid" "$LOG_FILE"
		else
			printf 'Started bleunlock in background (PID %s).\n' "$child_pid"
		fi
	else
		if [[ -n "$LOG_FILE" ]]; then
			printf 'ERROR: bleunlock failed to start. Check log: %s\n' "$LOG_FILE" >&2
		else
			printf 'ERROR: bleunlock failed to start. Run "%s --foreground" to inspect output.\n' "$0" >&2
		fi
		return 1
	fi
}

print_help() {
	cat <<EOF
Usage: $0 [command]

Commands:
  start | --start       Start daemon in background (default when no args)
  stop  | --stop        Stop running daemon
  restart | --restart   Restart daemon in background
  status | --status     Show daemon & Keychain status
  -f | --foreground     Run in foreground (logs to stdout)
  --set-password        Store login password securely in macOS Keychain
  --delete-password     Remove stored password from macOS Keychain
  -h | --help           Show this help message
EOF
}

main() {
	local cmd="${1:-start}"
	case "$cmd" in
		start|--start)
			start_background
			;;
		stop|--stop)
			stop_daemon
			;;
		restart|--restart)
			stop_daemon
			start_background
			;;
		status|--status)
			show_status
			;;
		-f|--foreground)
			run_foreground
			;;
		--set-password)
			set_keychain_password
			;;
		--delete-password)
			delete_keychain_password
			;;
		-h|--help)
			print_help
			;;
		*)
			printf 'ERROR: Unknown argument: %s\n' "$cmd" >&2
			print_help >&2
			exit 1
			;;
	esac
}

if [[ "${BLEUNLOCK_SOURCE_ONLY:-0}" != "1" ]]; then
	main "$@"
fi
