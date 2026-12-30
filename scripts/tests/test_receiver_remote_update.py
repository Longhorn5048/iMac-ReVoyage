#!/usr/bin/env python3
"""Exercise install_receiver.command --remote-update with launchctl stubs.

The dry-run fixture used by the updater tests never reaches the deployment
commands, so this harness replaces launchctl with a stateful stub (a service is
"loaded" while its marker file exists) and runs the real remote-update path
against a temporary HOME. No real service, socket or system setting is touched.
"""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
LABELS = ["re.voyage.rescue", "re.voyage.receiver", "re.voyage.storage", "re.voyage.updater"]
CORE_LABELS = LABELS[:3]

LAUNCHCTL_STUB = """#!/bin/sh
# Stateful launchctl stand-in: a job is loaded while its marker file exists.
marker() { printf '%s' "$REVOYAGE_TEST_SERVICES/$1"; }
case "$1" in
  print)
    domain="${2##*/}"
    if [ -f "$(marker "$domain")" ]; then echo "stub: $domain loaded"; exit 0; fi
    echo "stub: $domain not loaded" >&2; exit 113 ;;
  bootout)
    domain="${2##*/}"
    if [ -f "$(marker "$domain")" ]; then rm -f "$(marker "$domain")"; exit 0; fi
    echo "stub: bootout $domain failed" >&2; exit 113 ;;
  bootstrap)
    label="$(basename "$3" .plist)"
    echo "$3" > "$REVOYAGE_TEST_BOOTSTRAPPED/$label"
    if [ "${REVOYAGE_TEST_BOOTSTRAP_FAILS:-}" = "$label" ] &&
       [ ! -f "$REVOYAGE_TEST_BOOTSTRAPPED/$label.failed" ]; then
      : > "$REVOYAGE_TEST_BOOTSTRAPPED/$label.failed"
      echo 'stub: bootstrap failed' >&2; exit 5
    fi
    : > "$(marker "$label")"; exit 0 ;;
esac
exit 0
"""


class ReceiverRemoteUpdateTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory(prefix="revoyage-install-test-")
        self.base = Path(self.work.name).resolve()
        self.home = self.base / "home"
        (self.home / "Applications/iMac ReVoyage").mkdir(parents=True)
        (self.home / "Library/LaunchAgents").mkdir(parents=True)
        self.services = self.base / "services"
        self.services.mkdir()
        self.bootstrapped = self.base / "bootstrapped"
        self.bootstrapped.mkdir()
        self.stubs = self.base / "bin"
        self.stubs.mkdir()
        for name, body in {"launchctl": LAUNCHCTL_STUB}.items():
            path = self.stubs / name
            path.write_text(body)
            path.chmod(0o755)
        for label in LABELS:
            (self.home / f"Library/LaunchAgents/{label}.plist").write_text(f"old {label}\n")
            (self.services / label).write_text("")
        self.extract_package()
        self.install_previous_receiver()

    def install_previous_receiver(self):
        # The updater runs from the installed Receiver bundle, so the fixture
        # needs a real, signed, Catalina-compatible Receiver already in place.
        source = Path(__file__).resolve().parents[2] / "build/rv-updater-test-stub"
        if not source.exists():
            self.fail("missing fixture helper build/rv-updater-test-stub")
        bundle = self.home / "Applications/iMac ReVoyage/iMac ReVoyage Receiver.app"
        macos = bundle / "Contents/MacOS"
        macos.mkdir(parents=True)
        for name in ["TargetBridgeReceiver", "ReVoyageReceiverUpdater"]:
            shutil.copy(source, macos / name)
        (bundle / "Contents/previous-install").write_text("previous")
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "re.voyage.receiver", "CFBundleExecutable": "TargetBridgeReceiver",
            "CFBundlePackageType": "APPL", "CFBundleVersion": "previous", "LSMinimumSystemVersion": "10.15"}))
        subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(bundle)], check=True, capture_output=True)
        # The previous install also owned the other two core bundles, so a failed
        # transaction has something to restore for them as well.
        for name in ["Rescue", "Storage Watcher"]:
            (self.home / f"Applications/iMac ReVoyage/iMac ReVoyage {name}.app").mkdir()

    @property
    def package(self):
        # The updater extracts the archive so that Receiver/ holds the new apps.
        return self.base / "package"

    def extract_package(self):
        # Use the system extractor, exactly as the updater does: Python's
        # zipfile does not restore the executable bits the bundles need.
        archive = os.environ.get("REVOYAGE_UPDATE_PACKAGE")
        if not archive:
            self.skipTest("REVOYAGE_UPDATE_PACKAGE is not set")
        (self.base / "package").mkdir()
        subprocess.run(["/usr/bin/unzip", "-qq", archive, "Receiver/*", "-d", str(self.base / "package")], check=True)

    def run_installer(self, *arguments, bootstrap_fails=None):
        environment = dict(os.environ,
            PATH=str(self.stubs) + ":" + os.environ["PATH"],
            HOME=str(self.home),
            REVOYAGE_TEST_SERVICES=str(self.services),
            REVOYAGE_TEST_BOOTSTRAPPED=str(self.bootstrapped))
        if bootstrap_fails:
            environment["REVOYAGE_TEST_BOOTSTRAP_FAILS"] = bootstrap_fails
        return subprocess.run(["/bin/zsh", str(self.package / "Receiver/install_receiver.command"), *arguments],
            env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True)

    def installed(self, name):
        return (self.home / f"Applications/iMac ReVoyage/iMac ReVoyage {name}.app").exists()

    def assert_old_install(self):
        # Every bundle this update replaced came from the previous install, so a
        # rollback restores those, markers and all.
        for name in ["Receiver", "Rescue", "Storage Watcher"]:
            self.assertTrue(self.installed(name), f"{name} should have been restored")
        receiver = self.home / "Applications/iMac ReVoyage/iMac ReVoyage Receiver.app"
        self.assertTrue((receiver / "Contents/previous-install").exists(), "previous Receiver not restored")
        for label in LABELS:
            self.assertTrue((self.home / f"Library/LaunchAgents/{label}.plist").exists(), label)
        # Rescue and Storage Watcher must be running again; the update service is
        # never stopped by the transaction in the first place.
        for label in CORE_LABELS[:1] + CORE_LABELS[2:]:
            self.assertTrue((self.services / label).exists(), f"{label} should be running again")

    def test_remote_update_installs_core_and_updater_without_touching_updater_process(self):
        result = self.run_installer("--remote-update")
        self.assertEqual(result.returncode, 0, result.stdout)
        for name in ["Receiver", "Rescue", "Storage Watcher", "Media Bridge"]:
            self.assertTrue(self.installed(name), f"{name} missing\n{result.stdout}")
        # The core bundles really are the new ones now.
        for name in ["Receiver", "Rescue", "Storage Watcher"]:
            self.assertFalse((self.home / f"Applications/iMac ReVoyage/iMac ReVoyage {name}.app/Contents/previous-install").exists(),
                             f"{name} was not replaced")
        # The Receiver bundle is replaced too, and the fresh one carries the
        # updater that keeps this service alive; the old copy is gone.
        receiver = self.home / "Applications/iMac ReVoyage/iMac ReVoyage Receiver.app"
        self.assertFalse((receiver / "Contents/previous-install").exists(), result.stdout)
        self.assertTrue((receiver / "Contents/MacOS/ReVoyageReceiverUpdater").exists(), result.stdout)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(receiver)], check=True, capture_output=True)
        # The updater is the caller: it must keep its own job and never be
        # bootstrapped or booted out during the transaction.
        self.assertFalse((self.bootstrapped / "re.voyage.updater").exists(), result.stdout)
        self.assertTrue((self.services / "re.voyage.updater").exists())
        for label in CORE_LABELS:
            self.assertTrue((self.bootstrapped / label).exists(), f"{label} not bootstrapped\n{result.stdout}")
        self.assertFalse(list((self.home / "Applications/iMac ReVoyage").glob(".install.*")), result.stdout)

    def test_remote_update_rolls_back_when_a_core_service_cannot_start(self):
        result = self.run_installer("--remote-update", bootstrap_fails="re.voyage.receiver")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assert_old_install()

    def test_remote_update_registers_an_unloaded_updater_job_instead_of_failing(self):
        # A receiver whose update service was started outside launchd, or whose
        # agent was unloaded, can still answer the upload over its socket. That
        # must not turn into a permanent failure: the job is registered from the
        # installed plist and the update proceeds.
        (self.services / "re.voyage.updater").unlink()
        result = self.run_installer("--remote-update")
        self.assertEqual(result.returncode, 0, result.stdout)
        for name in ["Receiver", "Rescue", "Storage Watcher"]:
            self.assertTrue(self.installed(name), result.stdout)
        self.assertTrue((self.services / "re.voyage.updater").exists(), result.stdout)
        # Recovery is allowed to re-register it; what must never happen is the
        # transaction treating it like a replaced service.
        self.assertTrue((self.home / "Library/LaunchAgents/re.voyage.updater.plist").exists(), result.stdout)


if __name__ == "__main__":
    unittest.main()
