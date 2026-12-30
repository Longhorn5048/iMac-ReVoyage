#!/bin/sh
# Run in the iMac login session, locally or via: ssh user@imac /bin/sh -s < scripts/report_display.sh
# Do not wake the panel to inspect it. Only report display-related events.
set -u
date
sw_vers -productVersion
sysctl -n hw.model
for app in Receiver Rescue; do
    plist="$HOME/Applications/iMac ReVoyage/iMac ReVoyage $app.app/Contents/Info.plist"
    printf '%s build: ' "$app"
    /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist"
done
launchctl list | awk '$3 == "re.voyage.receiver" || $3 == "re.voyage.rescue"'
printf '\nHost and LCD (IODisplayWrangler CurrentPowerState):\n'
pmset -g | awk '$1 == "sleep" || $1 == "displaysleep" || $1 == "SleepDisabled" {print $1, $2}'
ioreg -r -n IODisplayWrangler -d 1 | awk '/"IOPowerManagement"/'
pmset -g assertions | awk '/PreventUserIdle(System|Display)Sleep|PreventSystemSleep|ReVoyage/ {print substr($0,1,180)}'
printf '\nIdle minutes: '
defaults read re.voyage.rescue idleDisplaySleepMinutes.v1 2>/dev/null || echo '10 (default)'

printf '\nRecent Rescue events:\n'
rescue="$HOME/Library/Logs/iMac ReVoyage/rescue.err.log"
if [ -r "$rescue" ]; then
    tail -n 5000 "$rescue" | grep -E 'Display-off request|Display wake result|Rescue (panel|Sender|HDMI|state:|idle display|host system|capture format|capture permissions|capture session|UVC stalled|brightness )' | tail -80
else
    echo 'Rescue log unavailable'
fi
printf '\nRecent system display transitions:\n'
pmset -g log | awk '/Display is turned (on|off)|Entering Sleep state|Wake from / {print substr($0,1,120)}' | tail -60
