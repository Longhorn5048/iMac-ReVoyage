#!/bin/sh
# Source-only regression: synthetic loopback, generated images and temporary
# installation trees. Never activates an extension, installs a HAL driver,
# captures physical devices or uninstalls the user's application.
set -eu
root="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/revoyage-media-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT HUP INT TERM
clang -O1 -g -Wall -Wextra -fobjc-arc -fsanitize=address,undefined -mmacosx-version-min=10.15 \
  "$root/MediaBridge/main.m" -framework AppKit -framework AVFoundation -framework CoreImage \
  -framework CoreMedia -framework CoreVideo -framework ImageIO -o "$work/service"
clang -O1 -g -Wall -Wextra -fobjc-arc -fsanitize=address,undefined -mmacosx-version-min=10.15 \
  "$root/MediaBridge/tests/test_queue.m" -framework AppKit -framework AVFoundation -framework CoreImage \
  -framework CoreMedia -framework CoreVideo -framework ImageIO -o "$work/queue"
clang -O1 -g -Wall -Wextra -fobjc-arc -fsanitize=address,undefined -mmacosx-version-min=14.0 \
  "$root/VirtualDevices/Camera/test_output.m" -framework Foundation -framework CoreGraphics \
  -framework CoreMediaIO -framework CoreAudio -framework CoreMedia -framework CoreVideo -framework ImageIO -o "$work/camera"
clang -O1 -g -Wall -Wextra -std=c11 -fsanitize=address,undefined -mmacosx-version-min=14.0 \
  "$root/VirtualDevices/Microphone/test_driver.c" -framework CoreFoundation -framework Security -o "$work/microphone"
clang -O1 -g -Wall -Wextra -fobjc-arc -mmacosx-version-min=10.15 \
  "$root/Lifecycle/ReVoyageUninstaller.m" -framework AppKit -framework Security -o "$work/uninstaller"
clang -O1 -g -Wall -Wextra -fobjc-arc -mmacosx-version-min=14.0 \
  "$root/VirtualDevices/Camera/test_demand.m" -framework Foundation -framework Security \
  -framework CoreMediaIO -framework CoreAudio -framework CoreMedia -framework CoreVideo -o "$work/demand"
"$work/queue"
"$work/camera"
"$work/demand"
"$work/microphone"
# Check the compiled HAL bundles through the interface Core Audio actually
# receives. The test host never installs the products or opens a real device.
clang -Wall -Wextra -Werror "$root/scripts/tests/check_hal_bundle.c" -framework CoreFoundation -o "$work/check-hal"
DEVELOPMENT_TEAM=TEST000000 CODE_SIGNING_ALLOWED=NO /bin/sh "$root/scripts/build_virtual_devices.sh" "$work/Sender.app" "$(uname -m)"
for device in Microphone Speaker; do
  driver="$work/Sender.app/Contents/Resources/ReVoyage$device.driver"
  codesign --force --sign - "$driver"
  "$work/check-hal" "$device" "$driver/Contents/MacOS/ReVoyage$device"
done
# Exercise the shipping transport and its real dispatch timers against the loopback service.
sender="$root/TargetBridge-Sender"
{
  sed -e '/^@MainActor @Observable/,$d' -e 's/TBMediaProtocol.port/UInt16(CommandLine.arguments[1])!/' "$sender/TBDisplaySender/TBMediaBridge.swift"
  echo 'enum TBReceiverPairingCredential {'
  sed -n '/static func normalizedCode(/,/^    }/p' "$sender/TBDisplayShared/TBReceiverPairingCredential.swift"
  echo '}'
  cat "$root/MediaBridge/tests/test_transport.swift"
} > "$work/main.swift"
swiftc -swift-version 5 "$work/main.swift" "$sender/TBDisplayShared/TBMediaProtocol.swift" -o "$work/transport"
# Run the app-level reconnect logic with an isolated preference suite.
{
  echo 'let testDefaults = UserDefaults(suiteName: "re.voyage.tests." + UUID().uuidString)!'
  sed -e 's/TBMediaProtocol.port/UInt16(CommandLine.arguments[1])!/' -e 's/UserDefaults.standard/testDefaults/g' "$sender/TBDisplaySender/TBMediaBridge.swift"
  echo 'enum TBReceiverPairingCredential {'
  sed -n '/static func normalizedCode(/,/^    }/p' "$sender/TBDisplayShared/TBReceiverPairingCredential.swift"
  echo '}'
  sed '/^private extension TBMediaTransport/,$d' "$root/MediaBridge/tests/test_transport.swift"
  cat "$root/MediaBridge/tests/test_restore.swift"
} > "$work/main.swift"
swiftc -swift-version 5 "$work/main.swift" "$sender/TBDisplayShared/TBMediaProtocol.swift" -o "$work/restore"
RV_TEST_RESTORE="$work/restore" RV_TEST_TRANSPORT="$work/transport" python3 "$root/MediaBridge/tests/test_service.py" "$work/service"
python3 "$root/Lifecycle/tests/test_uninstaller.py" "$work/uninstaller"
python3 "$root/Lifecycle/tests/test_receiver_install.py"
