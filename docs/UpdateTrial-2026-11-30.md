# Update trial and automatic rollback

The Mac mini has no display other than the iMac, so an update that installs
cleanly but shows no picture must undo itself.

## Receiver (iMac)

- The Receiver touches `~/Library/Application Support/TargetBridge Receiver/picture-heartbeat`
  once a second while it presents network video.
- Sender adds `X-ReVoyage-Trial: 1` to the upload when it was streaming to
  that iMac. The updater passes `--trial` to the installed installer.
- With `--trial`, `install_receiver.command` keeps its transaction open after
  starting the new services. It succeeds once the heartbeat is touched at
  least 20 s after the start; after 180 s without that it exits 75 and the
  existing rollback restores the previous apps and agents. The updater
  reports `failed` / `no_picture`.
- While the installer waits, `/status` reports phase `verifying`. Sender
  reconnects its sessions on that phase, not on `completed`.
- After a successful install the replaced apps are kept in
  `~/Applications/iMac ReVoyage/.previous`. On the Rescue page, pressing **U**
  twice runs the installer with `--restore-previous`, which installs that
  copy (and keeps the replaced one, so pressing it again switches back).
  Log: `~/Library/Logs/iMac ReVoyage/restore-previous.log`.

## Sender (Mac mini)

- While the iMac reports a picture, the Sender rewrites
  `~/Library/Application Support/TargetBridge/picture-heartbeat` with the
  iMac's address.
- `install_sender.command` runs a trial when that file was written in the
  last 15 s. It launches the new Sender with `--connect --receiver <address>`
  and leaves a detached watcher. If the heartbeat is not written again
  (20 s after launch, within 180 s), the watcher quits the new Sender,
  restores the previous one and launches it with the same arguments.
  Log: `~/Library/Logs/iMac ReVoyage Sender-update.log`.
- `REVOYAGE_SENDER_TRIAL=0` disables the trial.

## One button

Sender settings → Receiver update → "Update iMac and this Sender" updates the
iMac first and, only after the iMac kept the new version, unpacks the same
ZIP and runs its Sender installer.

## Limits

- The trial only detects "no picture". Wrong colors or stutter are not
  detected.
- The first update to a version with this feature is installed by the old
  installer and updater, which have no trial.
- An older Sender does not send the trial header, so the iMac behaves as
  before with it.
- Not verified on hardware. In particular, the Rescue restore key relies on
  the installer surviving the restart of the Rescue agent (it runs in its own
  process group).
