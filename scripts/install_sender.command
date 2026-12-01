#!/bin/zsh
# Install a single current Sender and explicitly launch that path.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE="${1:-$SCRIPT_DIR/iMac ReVoyage Sender.app}"
APPLICATIONS_DIR="${REVOYAGE_SENDER_APPLICATIONS_DIR:-$HOME/Applications}"
# The virtual camera only registers from /Applications. A Sender that was moved
# there is updated in place; otherwise a second copy would appear at home.
SYSTEM_COPY_LOCKED=0
if [[ -z "${REVOYAGE_SENDER_APPLICATIONS_DIR:-}" && -d "/Applications/iMac ReVoyage Sender.app" &&
      ! -d "$HOME/Applications/iMac ReVoyage Sender.app" ]]; then
    if [[ -w /Applications ]]; then APPLICATIONS_DIR=/Applications; else SYSTEM_COPY_LOCKED=1; fi
fi
DEST="$APPLICATIONS_DIR/iMac ReVoyage Sender.app"
STAGE="$APPLICATIONS_DIR/.ReVoyage-Sender-install-$$.app"
BACKUP="$APPLICATIONS_DIR/.ReVoyage-Sender-previous.app.backup"
# Update trial. A running Sender rewrites $HEARTBEAT (holding the iMac's
# address) every second while the iMac reports a picture. If that was the case
# when this update began, the new Sender reconnects by itself and must get the
# picture back within $TRIAL_SECONDS, otherwise the previous Sender returns.
SUPPORT_DIR="${REVOYAGE_SENDER_SUPPORT_DIR:-$HOME/Library/Application Support/TargetBridge}"
HEARTBEAT="$SUPPORT_DIR/picture-heartbeat"
TRIAL_LOG="${REVOYAGE_SENDER_SUPPORT_DIR:-$HOME/Library/Logs}/iMac ReVoyage Sender-update.log"
TRIAL_SECONDS="${REVOYAGE_SENDER_TRIAL_SECONDS:-180}"
TRIAL_HOLD_SECONDS="${REVOYAGE_SENDER_TRIAL_HOLD_SECONDS:-20}"
heartbeat_time() { /usr/bin/stat -f %m "$HEARTBEAT" 2>/dev/null || echo 0; }
# Heartbeat content: "<iMac address> <session number>".
heartbeat_target() { /usr/bin/head -c 80 "$HEARTBEAT" 2>/dev/null | /usr/bin/tr -d '\r\n' || true; }
TRIAL=0
RECEIVER=auto
SESSION=""
if [[ "${REVOYAGE_SENDER_TRIAL:-1}" != 0 && -d "$DEST" ]] && (( $(/bin/date +%s) - $(heartbeat_time) <= 15 )); then
    TRIAL=1
    # The Sender's own update button names the iMac it has just updated.
    TARGET="${REVOYAGE_SENDER_TRIAL_TARGET:-$(heartbeat_target)}"
    if [[ "$TARGET" =~ '^([0-9A-Za-z.:-]+) ([1-9][0-9]?)$' ]]; then
        RECEIVER="${match[1]}"
        SESSION="${match[2]}"
    fi
fi

fail() { echo "$1"; read -r '?按回车退出。' || true; exit 1; }
# Installing a second copy at home would stop the working Sender without a
# trial run or a way back, so refuse before anything is touched.
[[ "$SYSTEM_COPY_LOCKED" == 0 ]] || fail '当前账户无法写入 /Applications，旧 Sender 未改动。请用管理员账户运行安装入口。'
[[ -f "$SOURCE/Contents/Info.plist" ]] || fail '找不到安装包中的 Sender。请先完整解压，再运行安装入口。'
IDENTIFIER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE/Contents/Info.plist")
[[ "$IDENTIFIER" == com.targetbridge.sender ]] || fail '此应用不是 Sender。'
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE/Contents/Info.plist")
codesign --verify --deep --strict "$SOURCE" || fail '应用签名校验失败，请重新解压安装包。'

# Stops every running Sender. With "force", one that ignores the request is killed.
stop_sender() {
    local pid BIN RUNNING_APP RUNNING_ID attempt
    for pid in $(pgrep -x TargetBridge 2>/dev/null || true); do
        BIN=$(ps -p "$pid" -o comm= 2>/dev/null || true)
        RUNNING_APP="${BIN%/Contents/MacOS/*}"
        [[ -f "$RUNNING_APP/Contents/Info.plist" ]] || continue
        RUNNING_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$RUNNING_APP/Contents/Info.plist" 2>/dev/null || true)
        [[ "$RUNNING_ID" == com.targetbridge.sender ]] || continue
        kill -TERM "$pid" 2>/dev/null || true
        for attempt in {1..25}; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2
        done
        if kill -0 "$pid" 2>/dev/null; then
            [[ "${1:-}" == force ]] || return 1
            kill -KILL "$pid" 2>/dev/null || true
            sleep 0.5
        fi
    done
    return 0
}

launch_sender() {
    if [[ "$TRIAL" == 1 && -n "$SESSION" ]]; then
        open -n "$DEST" --args --connect --receiver "$RECEIVER" --session "$SESSION"
    elif [[ "$TRIAL" == 1 ]]; then open -n "$DEST" --args --connect --receiver "$RECEIVER"
    else open -n "$DEST"
    fi
}

# Runs after this script has finished, detached from the terminal.
watch_trial() {
    local start now
    start="$(/bin/date +%s)"
    echo "$(/bin/date) 试运行 Sender $VERSION：等待 iMac 显示画面（最多 $TRIAL_SECONDS 秒）。"
    while true; do
        sleep 1
        now="$(/bin/date +%s)"
        # With several iMacs, only the picture on the one being verified counts.
        if (( $(heartbeat_time) >= start + TRIAL_HOLD_SECONDS )) &&
           [[ -z "$SESSION" || "$(heartbeat_target)" == "$RECEIVER "* ]]; then
            echo "$(/bin/date) iMac 已显示画面，保留 Sender $VERSION。"
            return 0
        fi
        (( now - start < TRIAL_SECONDS )) || break
    done
    echo "$(/bin/date) $TRIAL_SECONDS 秒内没有画面，恢复上一版 Sender。"
    [[ -d "$BACKUP" ]] || { echo "找不到上一版 Sender。"; return 1; }
    stop_sender force
    rm -rf "$DEST" && mv "$BACKUP" "$DEST" || { echo "恢复失败。"; return 1; }
    launch_sender
    echo "$(/bin/date) 已恢复并启动上一版 Sender。"
}

# Stage and verify the copy while the old Sender still shows the picture: a
# full disk or an unwritable folder must not leave the iMac without a Sender.
mkdir -p "$APPLICATIONS_DIR" || fail '无法创建安装目录，旧应用未替换。'
trap 'if [[ -d "$STAGE" ]]; then rm -rf "$STAGE"; fi' EXIT
ditto "$SOURCE" "$STAGE" || fail '无法复制新版，旧应用未替换。'
xattr -cr "$STAGE"
codesign --verify --deep --strict "$STAGE" || fail '安装副本校验失败，旧应用未替换。'

echo "安装 Sender $VERSION；正在关闭旧 Sender…"
stop_sender || fail '旧 Sender 尚未退出，请在旧窗口按 Command+Q 后再运行安装入口。'
if [[ -e "$DEST" ]]; then
    [[ ! -e "$BACKUP" ]] || rm -rf "$BACKUP"
    mv "$DEST" "$BACKUP"
fi
if ! mv "$STAGE" "$DEST"; then
    if [[ -e "$BACKUP" && ! -e "$DEST" ]]; then mv "$BACKUP" "$DEST"; fi
    fail '安装失败，已恢复旧应用。'
fi
echo "已安装 Sender $VERSION：$DEST"
echo '现在启动此安装副本；无需配对码。若 macOS 提示录屏授权，请允许这个新版。'
launch_sender
if [[ "$TRIAL" == 1 ]]; then
    echo "新版会自动重新连接 iMac。若 $TRIAL_SECONDS 秒内 iMac 没有画面，将自动恢复上一版 Sender。"
    mkdir -p "$(dirname "$TRIAL_LOG")"
    if [[ "${REVOYAGE_SENDER_TRIAL_FOREGROUND:-0}" == 1 ]]; then
        watch_trial >> "$TRIAL_LOG" 2>&1 || true
    else
        ( trap '' HUP INT; watch_trial >> "$TRIAL_LOG" 2>&1 < /dev/null & ) > /dev/null 2>&1
    fi
fi
