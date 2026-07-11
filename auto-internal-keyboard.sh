#!/usr/bin/env bash

set -Eeuo pipefail

readonly PROGRAM_NAME="auto-internal-keyboard"
readonly SERVICE_NAME="auto-internal-keyboard.service"

readonly CONFIG_DIR="/etc/auto-internal-keyboard"
readonly CONFIG_FILE="${CONFIG_DIR}/keyboards.tsv"

GRAB_PID=""
GRAB_DEVICE=""
MONITOR_PID=""

log() {
	logger -t "$PROGRAM_NAME" -- "$*"

	if [[ -t 2 ]]; then
		printf '%s\n' "$*" >&2
	fi
}

die() {
	printf '%s\n' "$*" >&2
	exit 1
}

require_root() {
	if [[ ${EUID} -ne 0 ]]; then
		die "This command must be run as root."
	fi
}

require_commands() {
	local command_name

	for command_name in \
		udevadm \
		evtest \
		logger \
		stdbuf \
		realpath \
		base64 \
		sha256sum \
		awk \
		sed \
		grep \
		head \
		mktemp \
		install; do
		if ! command -v "$command_name" >/dev/null 2>&1; then
			die "Required command not found: ${command_name}"
		fi
	done
}

ensure_config() {
	require_root

	install -d -m 0755 "$CONFIG_DIR"

	if [[ ! -e "$CONFIG_FILE" ]]; then
		{
			printf '# auto-internal-keyboard registry v2\n'
			printf '# Fields are tab-separated.\n'
			printf '# Empty values are stored as "-".\n'
			printf '# ID<TAB>NAME<TAB>ID_PATH<TAB>ID_SERIAL<TAB>PHYS<TAB>VENDOR<TAB>MODEL\n'
		} >"$CONFIG_FILE"

		chmod 0644 "$CONFIG_FILE"
	fi
}

encode_field() {
	local value="${1:-}"

	if [[ -z "$value" ]]; then
		printf '%s' '-'
	else
		printf '%s' "$value" | base64 -w 0
	fi
}

decode_field() {
	local value="${1:-}"

	if [[ -z "$value" || "$value" == "-" ]]; then
		printf ''
		return 0
	fi

	printf '%s' "$value" | base64 --decode 2>/dev/null
}

event_name() {
	local device="$1"
	local event="${device##*/}"
	local path="/sys/class/input/${event}/device/name"

	if [[ -r "$path" ]]; then
		cat "$path"
	fi
}

event_phys() {
	local device="$1"
	local event="${device##*/}"
	local path="/sys/class/input/${event}/device/phys"

	if [[ -r "$path" ]]; then
		cat "$path"
	fi
}

event_sysfs_path() {
	local device="$1"
	local event="${device##*/}"

	realpath -m "/sys/class/input/${event}/device"
}

udev_properties() {
	local device="$1"

	udevadm info \
		--query=property \
		--name="$device" \
		2>/dev/null || true
}

property_value() {
	local properties="$1"
	local property="$2"

	sed -n "s/^${property}=//p" <<<"$properties" | head -n 1
}

is_keyboard() {
	local device="$1"
	local properties

	[[ -e "$device" ]] || return 1

	properties="$(udev_properties "$device")"

	grep -qx 'ID_INPUT_KEYBOARD=1' <<<"$properties"
}

is_virtual_keyboard() {
	local device="$1"
	local properties
	local name
	local sysfs_path

	properties="$(udev_properties "$device")"
	name="$(event_name "$device")"
	sysfs_path="$(event_sysfs_path "$device")"

	# 这里只用于 list 输出分类，不参与白名单设备的运行时判定。
	if [[ "$sysfs_path" == *"/devices/virtual/input/"* ]] ||
		[[ "$sysfs_path" == *"/virtual/input/"* ]]; then
		return 0
	fi

	case "${name,,}" in
	*input-remapper* | \
		*kanata* | \
		*kmonad* | \
		*keyd* | \
		*uinput* | \
		*ydotool* | \
		*virtual\ keyboard*)
		return 0
		;;
	esac

	return 1
}

is_ignored_keyboard() {
	local device="$1"
	local name

	name="${2:-$(event_name "$device")}"

	case "${name,,}" in
	*power\ button* | \
		*sleep\ button* | \
		*lid\ switch* | \
		*video\ bus* | \
		*consumer\ control* | \
		*system\ control*)
		return 0
		;;
	esac

	return 1
}

keyboard_devices() {
	local device

	for device in /dev/input/event*; do
		[[ -e "$device" ]] || continue
		is_keyboard "$device" || continue

		printf '%s\n' "$device"
	done
}

internal_score() {
	local device="$1"

	local properties
	local name
	local bus
	local devpath
	local sysfs_path
	local phys
	local score=0

	properties="$(udev_properties "$device")"
	name="$(event_name "$device")"
	bus="$(property_value "$properties" ID_BUS)"
	devpath="$(property_value "$properties" DEVPATH)"
	sysfs_path="$(event_sysfs_path "$device")"
	phys="$(event_phys "$device")"

	if is_ignored_keyboard "$device" "$name"; then
		printf '%d\n' "-10000"
		return
	fi

	case "$bus" in
	usb | bluetooth)
		score=$((score - 200))
		;;
	platform | serio | i8042)
		score=$((score + 80))
		;;
	esac

	case "$name" in
	"AT Translated Set 2 keyboard")
		score=$((score + 150))
		;;
	*[Ii]nternal*[Kk]eyboard* | \
		*[Bb]uilt-in*[Kk]eyboard* | \
		*[Bb]uiltin*[Kk]eyboard*)
		score=$((score + 120))
		;;
	esac

	if [[ "$devpath" == *"/i8042/"* ]] ||
		[[ "$devpath" == *"/serio"* ]] ||
		[[ "$sysfs_path" == *"/i8042/"* ]] ||
		[[ "$sysfs_path" == *"/serio"* ]] ||
		[[ "$phys" == *"isa"* ]]; then
		score=$((score + 120))
	fi

	if [[ "$sysfs_path" == *"/platform/"* ]]; then
		score=$((score + 40))
	fi

	printf '%d\n' "$score"
}

detect_internal_keyboard() {
	local device
	local score

	local best_device=""
	local best_score=-10000
	local best_count=0

	while IFS= read -r device; do
		[[ -n "$device" ]] || continue

		score="$(internal_score "$device")"

		if ((score > best_score)); then
			best_device="$device"
			best_score="$score"
			best_count=1
		elif ((score == best_score)); then
			best_count=$((best_count + 1))
		fi
	done < <(keyboard_devices)

	if ((best_score < 80)); then
		return 1
	fi

	if ((best_count != 1)); then
		return 1
	fi

	printf '%s\n' "$best_device"
}

registry_rows() {
	[[ -r "$CONFIG_FILE" ]] || return 0

	grep -vE '^[[:space:]]*(#|$)' "$CONFIG_FILE" || true
}

validate_registry_row() {
	local entry_id="$1"
	local encoded_name="$2"
	local encoded_path="$3"
	local encoded_serial="$4"
	local encoded_phys="$5"
	local encoded_vendor="$6"
	local encoded_model="$7"

	[[ -n "$entry_id" ]] || return 1
	[[ -n "$encoded_name" ]] || return 1
	[[ -n "$encoded_path" ]] || return 1
	[[ -n "$encoded_serial" ]] || return 1
	[[ -n "$encoded_phys" ]] || return 1
	[[ -n "$encoded_vendor" ]] || return 1
	[[ -n "$encoded_model" ]] || return 1

	return 0
}

device_registry_id() {
	local device="$1"

	local properties
	local name
	local id_path
	local id_serial
	local phys
	local vendor
	local model

	properties="$(udev_properties "$device")"

	name="$(event_name "$device")"
	id_path="$(property_value "$properties" ID_PATH)"
	id_serial="$(property_value "$properties" ID_SERIAL)"
	phys="$(event_phys "$device")"
	vendor="$(property_value "$properties" ID_VENDOR_ID)"
	model="$(property_value "$properties" ID_MODEL_ID)"

	{
		printf 'name=%s\n' "$name"
		printf 'path=%s\n' "$id_path"
		printf 'serial=%s\n' "$id_serial"
		printf 'phys=%s\n' "$phys"
		printf 'vendor=%s\n' "$vendor"
		printf 'model=%s\n' "$model"
	} |
		sha256sum |
		awk '{print substr($1, 1, 16)}'
}

registry_contains_id() {
	local wanted_id="$1"

	awk -F '\t' -v wanted_id="$wanted_id" '
		$0 ~ /^[[:space:]]*#/ {
			next
		}

		NF == 0 {
			next
		}

		$1 == wanted_id {
			found = 1
			exit
		}

		END {
			exit found ? 0 : 1
		}
	' "$CONFIG_FILE"
}

registry_match_id() {
	local device="$1"

	local properties
	local current_name
	local current_path
	local current_serial
	local current_phys
	local current_vendor
	local current_model

	local entry_id
	local encoded_name
	local encoded_path
	local encoded_serial
	local encoded_phys
	local encoded_vendor
	local encoded_model
	local extra

	local entry_name
	local entry_path
	local entry_serial
	local entry_phys
	local entry_vendor
	local entry_model

	properties="$(udev_properties "$device")"

	current_name="$(event_name "$device")"
	current_path="$(property_value "$properties" ID_PATH)"
	current_serial="$(property_value "$properties" ID_SERIAL)"
	current_phys="$(event_phys "$device")"
	current_vendor="$(property_value "$properties" ID_VENDOR_ID)"
	current_model="$(property_value "$properties" ID_MODEL_ID)"

	while IFS=$'\t' read -r \
		entry_id \
		encoded_name \
		encoded_path \
		encoded_serial \
		encoded_phys \
		encoded_vendor \
		encoded_model \
		extra; do

		[[ -z "${extra:-}" ]] || continue

		validate_registry_row \
			"$entry_id" \
			"$encoded_name" \
			"$encoded_path" \
			"$encoded_serial" \
			"$encoded_phys" \
			"$encoded_vendor" \
			"$encoded_model" ||
			continue

		entry_name="$(decode_field "$encoded_name")"
		entry_path="$(decode_field "$encoded_path")"
		entry_serial="$(decode_field "$encoded_serial")"
		entry_phys="$(decode_field "$encoded_phys")"
		entry_vendor="$(decode_field "$encoded_vendor")"
		entry_model="$(decode_field "$encoded_model")"

		# 序列号优先。允许设备更换 USB 端口。
		if [[ -n "$entry_serial" ]] &&
			[[ "$current_serial" == "$entry_serial" ]] &&
			[[ "$current_name" == "$entry_name" ]]; then
			printf '%s\n' "$entry_id"
			return 0
		fi

		# 蓝牙设备通常以 phys 中的 MAC 地址作为稳定身份。
		if [[ -n "$entry_phys" ]] &&
			[[ "$current_phys" == "$entry_phys" ]] &&
			[[ "$current_name" == "$entry_name" ]]; then
			printf '%s\n' "$entry_id"
			return 0
		fi

		# USB 设备可以按物理端口路径匹配。
		if [[ -n "$entry_path" ]] &&
			[[ "$current_path" == "$entry_path" ]] &&
			[[ "$current_name" == "$entry_name" ]]; then
			printf '%s\n' "$entry_id"
			return 0
		fi

		# 最后的保守回退。
		if [[ -n "$entry_vendor" ]] &&
			[[ -n "$entry_model" ]] &&
			[[ "$current_vendor" == "$entry_vendor" ]] &&
			[[ "$current_model" == "$entry_model" ]] &&
			[[ "$current_name" == "$entry_name" ]]; then
			printf '%s\n' "$entry_id"
			return 0
		fi
	done < <(registry_rows)

	return 1
}

is_configured_keyboard() {
	registry_match_id "$1" >/dev/null
}

is_external_keyboard() {
	local device="$1"
	local internal_device="$2"

	[[ "$device" != "$internal_device" ]] || return 1
	is_keyboard "$device" || return 1

	# 白名单是最终判定依据。
	# 物理、蓝牙、UHID 和 uinput 设备都允许。
	is_configured_keyboard "$device" || return 1

	return 0
}

external_keyboard_count() {
	local internal_device="$1"
	local device
	local count=0

	while IFS= read -r device; do
		[[ -n "$device" ]] || continue

		if is_external_keyboard "$device" "$internal_device"; then
			count=$((count + 1))
		fi
	done < <(keyboard_devices)

	printf '%d\n' "$count"
}

release_internal_keyboard() {
	local pid="${GRAB_PID:-}"

	if [[ "$pid" =~ ^[0-9]+$ ]] &&
		kill -0 "$pid" 2>/dev/null; then

		if [[ -r "/proc/${pid}/comm" ]] &&
			[[ "$(<"/proc/${pid}/comm")" == "evtest" ]]; then

			kill "$pid" 2>/dev/null || true

			for _ in {1..20}; do
				kill -0 "$pid" 2>/dev/null || break
				sleep 0.05
			done

			if kill -0 "$pid" 2>/dev/null; then
				kill -KILL "$pid" 2>/dev/null || true
			fi

			wait "$pid" 2>/dev/null || true
		fi
	fi

	if [[ -n "${GRAB_DEVICE:-}" ]]; then
		log "Released internal keyboard: ${GRAB_DEVICE}"
	fi

	GRAB_PID=""
	GRAB_DEVICE=""
}

grab_internal_keyboard() {
	local device="$1"
	local pid

	if [[ "$GRAB_DEVICE" == "$device" ]] &&
		[[ "$GRAB_PID" =~ ^[0-9]+$ ]] &&
		kill -0 "$GRAB_PID" 2>/dev/null; then
		return 0
	fi

	release_internal_keyboard

	if [[ ! -r "$device" ]]; then
		log "Cannot open internal keyboard: ${device}"
		return 1
	fi

	evtest --grab "$device" >/dev/null 2>&1 &
	pid=$!

	sleep 0.1

	if ! kill -0 "$pid" 2>/dev/null; then
		wait "$pid" 2>/dev/null || true
		log "Failed to grab internal keyboard: ${device}"
		return 1
	fi

	GRAB_PID="$pid"
	GRAB_DEVICE="$device"

	log "Disabled internal keyboard: ${device} ($(event_name "$device"))"
}

apply_current_state() {
	local internal_device
	local external_count

	if ! internal_device="$(detect_internal_keyboard)"; then
		release_internal_keyboard
		log "Internal keyboard could not be identified unambiguously; no device was disabled"
		return 0
	fi

	external_count="$(external_keyboard_count "$internal_device")"

	if ((external_count > 0)); then
		grab_internal_keyboard "$internal_device"
	else
		release_internal_keyboard
	fi
}

cleanup() {
	local exit_status=$?

	trap - EXIT INT TERM HUP

	release_internal_keyboard

	if [[ -n "${MONITOR_PID:-}" ]] &&
		kill -0 "$MONITOR_PID" 2>/dev/null; then
		kill "$MONITOR_PID" 2>/dev/null || true
		wait "$MONITOR_PID" 2>/dev/null || true
	fi

	exit "$exit_status"
}

run_service() {
	local line

	require_root
	require_commands
	ensure_config

	trap cleanup EXIT
	trap 'exit 0' INT TERM HUP

	log "Service started"

	apply_current_state

	coproc UDEV_MONITOR {
		exec stdbuf -oL udevadm monitor \
			--udev \
			--subsystem-match=input
	}

	MONITOR_PID="$UDEV_MONITOR_PID"

	while IFS= read -r line <&"${UDEV_MONITOR[0]}"; do
		case "$line" in
		*" add "*"(input)"* | \
			*" remove "*"(input)"* | \
			*" change "*"(input)"*)
			sleep 0.25
			apply_current_state
			;;
		esac
	done

	log "udevadm monitor exited unexpectedly"
	return 1
}

restart_service_if_running() {
	if ! command -v systemctl >/dev/null 2>&1; then
		return 0
	fi

	if systemctl is-active --quiet "$SERVICE_NAME"; then
		systemctl restart "$SERVICE_NAME"
		printf 'Restarted %s to apply the configuration.\n' "$SERVICE_NAME"
	fi
}

add_keyboard() {
	local device="${1:-}"

	local internal_device
	local properties
	local id
	local name
	local id_path
	local id_serial
	local phys
	local vendor
	local model

	require_root
	require_commands
	ensure_config

	[[ -n "$device" ]] ||
		die "Usage: ${PROGRAM_NAME} add /dev/input/eventN"

	[[ -e "$device" ]] ||
		die "Device does not exist: ${device}"

	device="$(realpath "$device")"

	is_keyboard "$device" ||
		die "The device is not marked as a keyboard: ${device}"

	internal_device="$(detect_internal_keyboard 2>/dev/null || true)"

	if [[ -n "$internal_device" ]] &&
		[[ "$device" == "$internal_device" ]]; then
		die "Refusing to add the detected internal keyboard: ${device}"
	fi

	properties="$(udev_properties "$device")"

	id="$(device_registry_id "$device")"
	name="$(event_name "$device")"
	id_path="$(property_value "$properties" ID_PATH)"
	id_serial="$(property_value "$properties" ID_SERIAL)"
	phys="$(event_phys "$device")"
	vendor="$(property_value "$properties" ID_VENDOR_ID)"
	model="$(property_value "$properties" ID_MODEL_ID)"

	if registry_contains_id "$id"; then
		printf 'Keyboard is already configured: %s\n' "$id"
		return 0
	fi

	if registry_match_id "$device" >/dev/null 2>&1; then
		printf 'Keyboard is already configured: %s\n' \
			"$(registry_match_id "$device")"
		return 0
	fi

	if [[ -z "$id_path" &&
		-z "$id_serial" &&
		-z "$phys" &&
		(-z "$vendor" || -z "$model") ]]; then
		die "The device has no sufficiently stable identity properties."
	fi

	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$id" \
		"$(encode_field "$name")" \
		"$(encode_field "$id_path")" \
		"$(encode_field "$id_serial")" \
		"$(encode_field "$phys")" \
		"$(encode_field "$vendor")" \
		"$(encode_field "$model")" \
		>>"$CONFIG_FILE"

	printf 'Added external keyboard:\n'
	printf '  ID:     %s\n' "$id"
	printf '  Device: %s\n' "$device"
	printf '  Name:   %s\n' "$name"
	printf '  Path:   %s\n' "${id_path:--}"
	printf '  Serial: %s\n' "${id_serial:--}"
	printf '  Phys:   %s\n' "${phys:--}"
	printf '  Vendor: %s\n' "${vendor:--}"
	printf '  Model:  %s\n' "${model:--}"

	restart_service_if_running
}

resolve_delete_id() {
	local value="$1"

	local matched_id=""
	local match_count=0
	local entry_id
	local device

	if [[ "$value" == /dev/input/event* ]]; then
		[[ -e "$value" ]] ||
			die "Device does not exist: ${value}"

		registry_match_id "$value"
		return
	fi

	while IFS=$'\t' read -r entry_id _; do
		[[ -n "$entry_id" ]] || continue

		if [[ "$entry_id" == "$value"* ]]; then
			matched_id="$entry_id"
			match_count=$((match_count + 1))
		fi
	done < <(registry_rows)

	if ((match_count == 1)); then
		printf '%s\n' "$matched_id"
		return 0
	fi

	if ((match_count > 1)); then
		die "ID prefix is ambiguous: ${value}"
	fi

	return 1
}

delete_keyboard() {
	local value="${1:-}"
	local delete_id
	local temporary_file

	require_root
	require_commands
	ensure_config

	[[ -n "$value" ]] ||
		die "Usage: ${PROGRAM_NAME} delete ID|/dev/input/eventN"

	if ! delete_id="$(resolve_delete_id "$value")"; then
		die "Configured keyboard not found: ${value}"
	fi

	temporary_file="$(mktemp "${CONFIG_DIR}/keyboards.tsv.XXXXXX")"

	awk -F '\t' -v delete_id="$delete_id" '
		$0 ~ /^[[:space:]]*#/ {
			print
			next
		}

		NF == 0 {
			print
			next
		}

		$1 != delete_id {
			print
		}
	' "$CONFIG_FILE" >"$temporary_file"

	chmod 0644 "$temporary_file"
	mv -f "$temporary_file" "$CONFIG_FILE"

	printf 'Deleted configured keyboard: %s\n' "$delete_id"

	restart_service_if_running
}

find_online_device_for_id() {
	local wanted_id="$1"
	local device
	local matched_id

	while IFS= read -r device; do
		[[ -n "$device" ]] || continue

		matched_id="$(registry_match_id "$device" 2>/dev/null || true)"

		if [[ "$matched_id" == "$wanted_id" ]]; then
			printf '%s\n' "$device"
			return 0
		fi
	done < <(keyboard_devices)

	return 1
}

list_configured_keyboards() {
	local entry_id
	local encoded_name
	local encoded_path
	local encoded_serial
	local encoded_phys
	local encoded_vendor
	local encoded_model
	local extra

	local name
	local id_path
	local id_serial
	local phys
	local vendor
	local model
	local match
	local online
	local online_device

	printf '%-18s %-8s %-30s %-22s %s\n' \
		"ID" "ONLINE" "NAME" "DEVICE" "MATCH"

	while IFS=$'\t' read -r \
		entry_id \
		encoded_name \
		encoded_path \
		encoded_serial \
		encoded_phys \
		encoded_vendor \
		encoded_model \
		extra; do

		[[ -z "${extra:-}" ]] || continue

		validate_registry_row \
			"$entry_id" \
			"$encoded_name" \
			"$encoded_path" \
			"$encoded_serial" \
			"$encoded_phys" \
			"$encoded_vendor" \
			"$encoded_model" ||
			continue

		name="$(decode_field "$encoded_name")"
		id_path="$(decode_field "$encoded_path")"
		id_serial="$(decode_field "$encoded_serial")"
		phys="$(decode_field "$encoded_phys")"
		vendor="$(decode_field "$encoded_vendor")"
		model="$(decode_field "$encoded_model")"

		online="no"
		online_device="-"

		if online_device="$(find_online_device_for_id "$entry_id")"; then
			online="yes"
		fi

		if [[ -n "$id_serial" ]]; then
			match="serial=${id_serial}"
		elif [[ -n "$phys" ]]; then
			match="phys=${phys}"
		elif [[ -n "$id_path" ]]; then
			match="path=${id_path}"
		elif [[ -n "$vendor" || -n "$model" ]]; then
			match="id=${vendor:-?}:${model:-?}"
		else
			match="-"
		fi

		printf '%-18s %-8s %-30s %-22s %s\n' \
			"$entry_id" \
			"$online" \
			"$name" \
			"$online_device" \
			"$match"
	done < <(registry_rows)
}

list_keyboards() {
	local device
	local properties
	local name
	local bus
	local role
	local internal_device
	local configured_id

	internal_device="$(detect_internal_keyboard 2>/dev/null || true)"

	printf '%-14s %-24s %-12s %-18s %s\n' \
		"ROLE" "DEVICE" "BUS" "CONFIG-ID" "NAME"

	while IFS= read -r device; do
		[[ -n "$device" ]] || continue

		properties="$(udev_properties "$device")"
		name="$(event_name "$device")"
		bus="$(property_value "$properties" ID_BUS)"
		configured_id="$(registry_match_id "$device" 2>/dev/null || true)"

		role="unconfigured"

		if [[ "$device" == "$internal_device" ]]; then
			role="internal"
		elif [[ -n "$configured_id" ]]; then
			role="external"
		elif is_virtual_keyboard "$device"; then
			role="virtual"
		elif is_ignored_keyboard "$device"; then
			role="ignored"
		fi

		printf '%-14s %-24s %-12s %-18s %s\n' \
			"$role" \
			"$device" \
			"${bus:--}" \
			"${configured_id:--}" \
			"$name"
	done < <(keyboard_devices)
}

show_detection() {
	local internal_device

	if internal_device="$(detect_internal_keyboard)"; then
		printf '%s\t%s\n' \
			"$internal_device" \
			"$(event_name "$internal_device")"
	else
		die "Unable to identify one unambiguous internal keyboard."
	fi
}

show_status() {
	local internal_device
	local external_count
	local expected_state
	local service_state

	if ! internal_device="$(detect_internal_keyboard)"; then
		printf 'Internal keyboard: unresolved\n'
		printf 'State: fail-safe; no keyboard should be disabled\n'
		exit 1
	fi

	external_count="$(external_keyboard_count "$internal_device")"

	if ((external_count > 0)); then
		expected_state="disabled"
	else
		expected_state="enabled"
	fi

	service_state="unknown"

	if command -v systemctl >/dev/null 2>&1; then
		if systemctl is-active --quiet "$SERVICE_NAME"; then
			service_state="active"
		else
			service_state="inactive"
		fi
	fi

	printf 'Internal keyboard: %s (%s)\n' \
		"$internal_device" \
		"$(event_name "$internal_device")"
	printf 'Configured external keyboards online: %s\n' "$external_count"
	printf 'Expected internal keyboard state: %s\n' "$expected_state"
	printf 'Service state: %s\n' "$service_state"
	printf 'Configuration: %s\n' "$CONFIG_FILE"
}

usage() {
	cat <<EOF
Usage:
  ${PROGRAM_NAME} run
  ${PROGRAM_NAME} list
  ${PROGRAM_NAME} configured
  ${PROGRAM_NAME} detect
  ${PROGRAM_NAME} status
  ${PROGRAM_NAME} add /dev/input/eventN
  ${PROGRAM_NAME} delete ID
  ${PROGRAM_NAME} delete /dev/input/eventN

Commands:
  run          Run the service in the foreground
  list         List current keyboard devices
  configured   List configured external keyboards
  detect       Show the detected internal keyboard
  status       Show the current expected state
  add          Add a keyboard to the whitelist
  delete       Remove a keyboard from the whitelist

Aliases:
  del
  remove
EOF
}

main() {
	case "${1:-}" in
	run)
		run_service
		;;
	list)
		require_commands
		list_keyboards
		;;
	configured)
		require_commands
		list_configured_keyboards
		;;
	detect)
		require_commands
		show_detection
		;;
	status)
		require_commands
		show_status
		;;
	add)
		add_keyboard "${2:-}"
		;;
	delete | del | remove)
		delete_keyboard "${2:-}"
		;;
	-h | --help | help)
		usage
		;;
	*)
		usage >&2
		exit 2
		;;
	esac
}

main "$@"
