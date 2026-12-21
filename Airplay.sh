#!/bin/bash

# Discover devices, speak the list, press a number key (no Enter) to connect.

script_dir=$(cd "$(dirname "$0")" && pwd)
DEVICE_FILE="$HOME/.airplay_devices"
connect_script="$script_dir/ConnectAirplay.sh"

"$script_dir/ListAirplayDevices.sh" --list-only >/dev/null || exit $?

names=()
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" ]] && continue
    names+=("${line#*|}")
done < "$DEVICE_FILE"

if [[ ${#names[@]} -eq 0 ]]; then
    echo "No devices in list."
    exit 1
fi

list_output=''
for i in "${!names[@]}"; do
    list_output+=$(printf '  %d) %s\n' "$((i + 1))" "${names[i]}")
done
list_output+=$'\n'

(
    last=$((${#names[@]} - 1))
    for i in "${!names[@]}"; do
        say "$((i + 1)), ${names[i]}."
        (( i < last )) && sleep 0.05
    done
) &
say_job=$!

stop_speaking() {
    [[ -n "${say_job:-}" ]] || return
    kill -TERM "$say_job" 2>/dev/null
    pkill -P "$say_job" 2>/dev/null
    wait "$say_job" 2>/dev/null
}

selection_prompt="Choose device (1-${#names[@]}), press a number: "

pick_and_connect() {
    printf '%s' "$list_output"
    read -rsn1 -p "$selection_prompt" choice </dev/tty || { stop_speaking; exit 1; }
    echo
    stop_speaking
    if [[ ! "$choice" =~ ^[1-9]$ ]] || (( choice > ${#names[@]} )); then
        echo "Invalid choice: $choice"
        exit 1
    fi
    exec "$connect_script" "$choice"
}

if [[ -t 0 ]]; then
    pick_and_connect
else
    # Native dialog, not Terminal: connecting must run under AeroSpace, which holds the Accessibility permission.
    choice=$(osascript -l JavaScript - "${names[@]}" <<'JXA'
ObjC.import('AppKit');
function run(names) {
    const app = $.NSApplication.sharedApplication;
    app.setActivationPolicy($.NSApplicationActivationPolicyAccessory);
    const alert = $.NSAlert.alloc.init;
    alert.messageText = 'AirPlay';
    alert.informativeText = 'Press a number to connect, Esc to cancel.';
    names.forEach((name, i) => {
        const button = alert.addButtonWithTitle(`${i + 1}) ${name}`);
        button.keyEquivalent = i < 9 ? String(i + 1) : '';
    });
    alert.addButtonWithTitle('Cancel').keyEquivalent = '\x1b';
    alert.window.level = $.NSFloatingWindowLevel;
    app.activateIgnoringOtherApps(true);
    const picked = Number(alert.runModal) - 1000;  // NSAlertFirstButtonReturn
    return picked >= 0 && picked < names.length ? String(picked + 1) : '';
}
JXA
    )
    stop_speaking
    [[ -n "$choice" ]] || exit 0
    if ! "$connect_script" "$choice" 2>"$HOME/Library/Logs/airplay-connect.log"; then
        say "AirPlay connection failed"
        exit 1
    fi
    exit 0
fi
