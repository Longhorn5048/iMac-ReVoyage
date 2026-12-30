#!/bin/bash
# Catalina: run in a fresh sibling staging directory over SSH without a PTY.
# The countdown and rollback run on the iMac, not on the machine displaying it.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
root="$HOME/Applications/iMac ReVoyage"
name='iMac ReVoyage Rescue.app'
installed="$root/$name"
candidate="$PWD/$name"
heartbeat="$HOME/Library/Application Support/TargetBridge Receiver/picture-heartbeat"
log="$HOME/Library/Logs/iMac ReVoyage/rescue.err.log"
domain="gui/$(id -u)"
job="$domain/re.voyage.rescue"
lock="$root/.rescue-trial-lock"

pid() { launchctl print "$1" | awk '$1 == "pid" && $2 == "=" {print $3}'; }
build() { /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$1/Contents/Info.plist"; }
frame() { stat -f %m "$heartbeat"; }
fresh() {
    local stamp age
    stamp=$(frame) || return 1
    age=$(( $(date +%s) - stamp ))
    (( age >= 0 && age <= 4 && stamp > "$1" ))
}
swap() {
    # Catalina ships Python 2.7. RENAME_SWAP keeps the launchd path valid
    # throughout and parks the previous signed bundle at the staging path.
    /usr/bin/python -c 'import ctypes,sys
libc=ctypes.CDLL(None,use_errno=True)
if libc.renamex_np(sys.argv[1].encode("utf8") if sys.version_info[0] >= 3 else sys.argv[1],
                   sys.argv[2].encode("utf8") if sys.version_info[0] >= 3 else sys.argv[2], 2):
    raise OSError(ctypes.get_errno(), "renamex_np")' "$installed" "$candidate"
}
restart() {
    local attempt
    for attempt in 1 2 3; do
        launchctl kickstart -k "$job" && return 0
        sleep 2
    done
    return 1
}

[[ "$PWD" == "$root"/.rescue-trial.* && -d "$candidate" && ! -L "$candidate" ]]
[[ -d "$installed" && ! -L "$installed" && -x /usr/bin/python && -f "$log" ]]
[[ "$(build "$installed")" == "$1" && "$(build "$candidate")" == "$2" && "$1" != "$2" ]]
[[ -x "$candidate/Contents/MacOS/RescueReceiver" ]]
codesign --verify --deep --strict -R='identifier "re.voyage.rescue"' "$candidate"
receiver=$(pid "$domain/re.voyage.receiver")
old=$(pid "$job")
[[ "$receiver" =~ ^[0-9]+$ && "$old" =~ ^[0-9]+$ ]]
before=$(frame)
sleep 2
fresh "$before" || { echo 'No advancing network picture. No change.'; exit 1; }
mkdir "$lock"
committed=0
finish() {
    local result=$?
    trap - EXIT
    set +e
    if [[ "$committed" == 0 && "$(build "$installed")" == "$2" ]]; then
        echo 'Reverting Rescue...'
        if swap; then
            if [[ "$(pid "$job")" != "$old" ]]; then restart; fi
            echo "Rollback build=$(build "$installed") pid=$(pid "$job")"
        else
            echo "Rollback failed. Old bundle: $candidate" >&2
        fi
    fi
    rmdir "$lock"
    exit "$result"
}
trap 'finish "$@"' EXIT
trap '' HUP PIPE
trap 'exit 1' INT TERM
echo "Trial: Receiver PID=$receiver (unchanged), Rescue PID=$old, backup=$candidate"
before=$(frame)
swap
restart
ready=0
for ((i=0; i<35; ++i)); do
    sleep 1
    new=$(pid "$job") || continue
    if [[ "$new" =~ ^[0-9]+$ && "$new" != "$old" ]] && fresh "$before" &&
       tail -n 60 "$log" | grep -q "RescueReceiver\\[$new:.*Rescue HDMI frames received"; then
        ready=1
        break
    fi
done
[[ "$ready" == 1 ]] || { echo 'No fresh HDMI/network picture.'; exit 1; }
before=$(frame)
echo "Rescue $2 PID=$new. HDMI + network frames OK."
if [[ "${4:-}" == --confirm-dialog ]]; then
    code='visible'
    echo '[confirm-picture] 请在 Mac mini 弹窗中确认画面。'
else
    code="KEEP-$RANDOM"
    echo "若画面可见，请在 90 秒内输入 $code 并回车。否则自动恢复旧版。"
fi
read -r -t 90 answer && [[ "$answer" == "$code" ]] || exit 1
sleep 2
fresh "$before" && [[ "$(pid "$job")" == "$new" && "$(pid "$domain/re.voyage.receiver")" == "$receiver" ]] || exit 1
committed=1
echo "Confirmed: Rescue $(build "$installed") PID=$new Receiver PID=$receiver heartbeat=$(frame)"
if [[ "${3:-}" == --silence-alerts ]]; then
    alert=$(osascript -e 'alert volume of (get volume settings)')
    [[ "$alert" =~ ^[0-9]+$ && "$alert" -le 100 ]]
    printf '%s\n' "$alert" > alert-volume.before
    echo "Saved iMac alert volume=$alert in $PWD/alert-volume.before"
    osascript -e 'set volume alert volume 0'
    osascript -e 'get volume settings'
fi
pmset -g | awk '$1 == "sleep" || $1 == "SleepDisabled" {print $1, $2}'
ioreg -r -n IODisplayWrangler -d 1 | awk '/"IOPowerManagement"/'
