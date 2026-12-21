#!/bin/bash

# MacOS 15.7.4 Sequoia - Discover AirPlay devices and speak the list
# Saves device mapping to ~/.airplay_devices for ConnectAirplay.sh

DEVICE_FILE="$HOME/.airplay_devices"
bonjour_tmp=$(mktemp)
uuid_tmp=$(mktemp)
DISCOVERY_MAX_SECONDS=30
NAMES_FILE="$HOME/.airplay_names"  # remembered "name|mac": Bonjour may be blocked by Local Network privacy
LOG_FILE="$HOME/Library/Logs/airplay-picker.log"
DNS_SD_SECONDS=4

cleanup() {
    pkill -P "$chime_pid" 2>/dev/null
    kill "$chime_pid" 2>/dev/null
    wait "$chime_pid" 2>/dev/null
    rm -f "$bonjour_tmp" "$uuid_tmp"
}
trap cleanup EXIT

(while true; do afplay /System/Library/Sounds/Blow.aiff; sleep 0.3; done) &
chime_pid=$!

run_discovery_scan() {
    : > "$bonjour_tmp"
    : > "$uuid_tmp"

    dns-sd -Z _airplay._tcp local. > "$bonjour_tmp" 2>&1 &
    local dns_pid=$!
    (sleep "$DNS_SD_SECONDS"; kill "$dns_pid" 2>/dev/null) &
    local sleep_pid=$!

    osascript -e '
tell application "System Events" to tell process "Control Center"
    if not (exists window "Control Center") then
        repeat with menuBarItem in every menu bar item of menu bar 1
            if description of menuBarItem as text is "Screen Mirroring" then
                click menuBarItem
                exit repeat
            end if
        end repeat
        delay 3
    end if
    set sa to scroll area 1 of group 1 of window "Control Center"
    try
        repeat with sb in every scroll bar of sa
            set value of sb to minimum value of sb
        end repeat
    end try
    delay 0.2
    try
        repeat with sb in every scroll bar of sa
            set value of sb to maximum value of sb
        end repeat
    end try
    delay 0.5
    set output to ""
    try
        repeat with cb in every checkbox of sa
            set axId to value of attribute "AXIdentifier" of cb as text
            if axId contains "screen-mirroring-device-" then
                if output is not "" then set output to output & linefeed
                set output to output & axId
            end if
        end repeat
    end try
    repeat with g in every group of sa
        try
            repeat with cb in every checkbox of g
                set axId to value of attribute "AXIdentifier" of cb as text
                if axId contains "screen-mirroring-device-" then
                    if output is not "" then set output to output & linefeed
                    set output to output & axId
                end if
            end repeat
        end try
    end repeat
    click (first menu bar item of menu bar 1 whose description is "Screen Mirroring")
    return output
end tell
' > "$uuid_tmp" 2>&1 &
    local uuid_pid=$!

    wait "$dns_pid" 2>/dev/null
    wait "$sleep_pid" 2>/dev/null
    wait "$uuid_pid"
}

# AirPlay AX ids use MAC (e.g. 26:71:...). Bonjour psi is often a UUID whose tail encodes
# the MAC, while deviceid is the same MAC — match on normalized 12 hex digits.
add_bonjour_keys() {
    local name="$1" dev="$2" psi="$3" n
    if [[ -n "$dev" ]]; then
        n=$(printf '%s' "$dev" | tr -d ':' | tr '[:upper:]' '[:lower:]')
        if [[ ${#n} -eq 12 ]]; then
            bonjour_psis+=("$name|$n")
        fi
    fi
    if [[ -n "$psi" ]]; then
        n=$(printf '%s' "$psi" | tr -d ':' | tr -d '-' | tr '[:upper:]' '[:lower:]')
        if [[ ${#n} -ge 12 ]]; then
            bonjour_psis+=("$name|${n: -12}")
        fi
    fi
}

parse_bonjour_file() {
    bonjour_psis=()
    local current_name=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^_airplay._tcp[[:space:]]+PTR[[:space:]]+(.*)\._airplay\._tcp$ ]]; then
            current_name="${BASH_REMATCH[1]}"
            current_name="${current_name//\\032/ }"
            current_name="${current_name//\\039/\'}"
        elif [[ -n "$current_name" && "$line" =~ [[:space:]]TXT[[:space:]] ]]; then
            local dev="" psi=""
            [[ "$line" =~ \"deviceid=([^\"]+)\" ]] && dev="${BASH_REMATCH[1]}"
            [[ "$line" =~ \"psi=([^\"]+)\" ]] && psi="${BASH_REMATCH[1]}"
            if [[ -n "$dev" || -n "$psi" ]]; then
                add_bonjour_keys "$current_name" "$dev" "$psi"
            fi
            current_name=""
        fi
    done < "$bonjour_tmp"
}

# On failure, record the real error and the Control Center UI tree: Apple moves it between macOS versions.
log_failure() {
    {
        echo "=== $(date) macOS $(sw_vers -productVersion)"
        echo "--- scan output"
        cat "$uuid_tmp"
        echo "--- Control Center UI"
        osascript <<'APPLESCRIPT' 2>&1
on info(e)
    tell application "System Events"
        set r to "?"
        set d to ""
        set i to ""
        try
            set r to role of e as text
        end try
        try
            set d to description of e as text
        end try
        try
            set i to value of attribute "AXIdentifier" of e as text
        end try
    end tell
    return r & " | " & d & " | " & i & linefeed
end info
with timeout of 20 seconds
    tell application "System Events" to tell process "Control Center"
        set out to ""
        set target to missing value
        repeat with m in every menu bar item of menu bar 1
            set out to out & my info(m)
            try
                if (description of m as text) contains "Screen Mirroring" then set target to contents of m
            end try
        end repeat
        if target is missing value then return out & "NO SCREEN MIRRORING ICON"
        if (count of windows) is 0 then
            click target
            delay 2
        end if
        repeat with w in every window
            set out to out & "WINDOW " & my info(w)
            repeat with e in (entire contents of w)
                set out to out & my info(e)
            end repeat
        end repeat
        if (count of windows) > 0 then click target
        return out
    end tell
end timeout
APPLESCRIPT
    } > "$LOG_FILE"
}

remember_names() {
    touch "$NAMES_FILE"
    if [[ ${#bonjour_psis[@]} -gt 0 ]]; then
        local merged
        merged=$(printf '%s\n' "${bonjour_psis[@]}" | cat - "$NAMES_FILE" | awk -F'|' '!seen[$NF]++')
        printf '%s\n' "$merged" > "$NAMES_FILE"
    fi
}

nudge_bonjour() {
    # Refreshes multicast DNS cache when permitted (often needs admin once in Privacy settings).
    killall -HUP mDNSResponder 2>/dev/null || true
}

start=$SECONDS
attempt=0
bonjour_psis=()
device_uuids=""

while (( SECONDS - start < DISCOVERY_MAX_SECONDS )); do
    attempt=$((attempt + 1))
    if (( attempt > 1 )); then
        nudge_bonjour
        echo "Still searching for AirPlay devices... (${attempt}, $((SECONDS - start))s / ${DISCOVERY_MAX_SECONDS}s)" >&2
        sleep 2
    fi

    run_discovery_scan
    parse_bonjour_file
    device_uuids=$(<"$uuid_tmp")
    device_uuids="${device_uuids//$'\r'/}"
    device_uuids=$(printf '%s\n' "$device_uuids" | grep -E 'screen-mirroring-device-.*AirPlay:' | awk '!seen[$0]++')

    if grep -qE 'screen-mirroring-device-' <<< "$device_uuids"; then
        break
    fi
    (( attempt == 1 )) && log_failure
done

if ! grep -qE 'screen-mirroring-device-' <<< "$device_uuids"; then
    echo "No screen mirroring devices available (after ${DISCOVERY_MAX_SECONDS}s). See $LOG_FILE" >&2
    say "AirPlay search failed"
    exit 1
fi

if [[ ${#bonjour_psis[@]} -eq 0 ]]; then
    echo "Note: Bonjour did not list devices yet; names may show as Unknown." >&2
    { echo "=== $(date) Bonjour returned no devices:"; cat "$bonjour_tmp"; } > "$LOG_FILE"
fi
remember_names

lookup_name() {
    local ax_norm
    ax_norm=$(printf '%s' "$1" | tr -d ':' | tr -d '-' | tr '[:upper:]' '[:lower:]')
    [[ ${#ax_norm} -gt 12 ]] && ax_norm="${ax_norm: -12}"
    local entry
    while IFS= read -r entry; do
        local name="${entry%%|*}"
        local key="${entry##*|}"
        if [[ "$ax_norm" == "$key" ]]; then
            echo "$name"
            return
        fi
    done < "$NAMES_FILE"
    echo "Unknown ($1)"
}

# Build device list and save to file
> "$DEVICE_FILE"
display_names=()

while IFS= read -r axid || [[ -n "$axid" ]]; do
    [[ -z "$axid" ]] && continue
    uuid="${axid##*AirPlay:}"
    name=$(lookup_name "$uuid")
    display_names+=("$name")
    echo "$axid|$name" >> "$DEVICE_FILE"
done <<< "$device_uuids"

pkill -P "$chime_pid" 2>/dev/null
kill "$chime_pid" 2>/dev/null
wait "$chime_pid" 2>/dev/null

if [[ "${1:-}" == "--list-only" ]]; then
    for i in "${!display_names[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${display_names[$i]}"
    done
    printf '\n'
    exit 0
fi

speech=""
for i in "${!display_names[@]}"; do
    speech+="$((i + 1)), ${display_names[$i]}. "
done
say "$speech"

echo "$speech"

script_dir=$(cd "$(dirname "$0")" && pwd)
connect_script="$script_dir/ConnectAirplay.sh"
selection_prompt="Choose device (1-${#display_names[@]}): "
terminal_output=''
for i in "${!display_names[@]}"; do
    terminal_output+=$(printf '  %d) %s\n' "$((i + 1))" "${display_names[$i]}")
done
terminal_output+=$'\n'

if [[ -t 0 ]]; then
    read -rsn1 -p "$selection_prompt" selection </dev/tty
    echo
else
    printf -v inner_cmd 'clear; printf %%s %q; read -rsn1 -p %q selection; printf "\\n"; if [[ "$selection" =~ ^[1-%d]$ ]]; then %q "$selection"; ec=$?; osascript -e '"'"'tell application "Terminal" to close (selected tab of front window)'"'"'; exit $ec; fi; printf "Invalid choice: %%s\\n" "$selection"; sleep 2; osascript -e '"'"'tell application "Terminal" to close (selected tab of front window)'"'"'; exit 1' \
        "$terminal_output" \
        "$selection_prompt" \
        "${#display_names[@]}" \
        "$connect_script"
    printf -v terminal_cmd 'bash -lc %q' "$inner_cmd"
    osascript - "$terminal_cmd" <<'APPLESCRIPT' 2>/dev/null
on run argv
    tell application "Terminal"
        activate
        do script (item 1 of argv)
    end tell
end run
APPLESCRIPT
    exit 0
fi

if [[ -n "$selection" ]]; then
    exec "$(dirname "$0")/ConnectAirplay.sh" "$selection"
fi
