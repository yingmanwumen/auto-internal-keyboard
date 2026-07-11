# auto-internal-keyboard

`auto-internal-keyboard` disables the detected built-in keyboard while a configured external keyboard is present, and releases the built-in keyboard when no configured external keyboard is present. This is useful when an external keyboard is preferred over a laptop keyboard, for example to avoid accidental input while the lid is open.

The program only acts on keyboards explicitly added to its registry. An unconfigured keyboard is not treated as an external keyboard.

## How it works

The script:

1. Enumerates `/dev/input/event*` devices and keeps devices whose udev properties contain `ID_INPUT_KEYBOARD=1`.
2. Scores candidates to identify one unambiguous internal keyboard. Platform, serio, and i8042 devices are preferred; common laptop keyboard names receive additional weight. Power, sleep, lid, video-bus, consumer-control, and system-control devices are ignored.
3. Matches online external keyboards against the registry in this order:
   - `ID_SERIAL` plus the device name;
   - `phys` plus the device name;
   - `ID_PATH` plus the device name;
   - vendor ID and model ID plus the device name.
4. Uses `evtest --grab` to exclusively grab the internal keyboard when at least one configured external keyboard is online. Releasing the grab makes the internal keyboard available again.
5. Monitors udev input-subsystem add, remove, and change events, then reapplies the state after a short delay.

If the internal keyboard cannot be identified unambiguously, the script fails safe: it does not disable a keyboard.

Virtual keyboards are classified by `list` output, but this classification does not override the registry-based runtime decision. The configured registry is the final authority for external keyboards.

## Known limitation: many 2.5G wireless receivers

Many 2.5G wireless keyboard receivers do not emit input-device add/remove events when the keyboard behind the receiver is powered off, disconnected, or goes out of range. The receiver can remain online while the actual keyboard is unavailable, and this program cannot reliably determine whether the device behind such a receiver is online.

As a result, this program is generally ineffective for those receivers. It does not solve or work around this limitation. Do not assume that a configured 2.5G receiver accurately represents the presence of its wireless keyboard.

## Dependencies and requirements

- Linux with `/dev/input`, sysfs, and udev support.
- Bash.
- Root privileges for `run`, `add`, and `delete`.
- The following commands must be available: `udevadm`, `evtest`, `logger`, `stdbuf`, `realpath`, `base64`, `sha256sum`, `awk`, `sed`, `grep`, `head`, `mktemp`, and `install`.
- A systemd installation is required only for the service setup and systemd commands; the script can also be run directly with `run`.

On Debian-like systems, `evtest` is typically provided by the `evtest` package. The other commands are normally supplied by the base system or standard core utilities; install the corresponding packages for the target distribution if any command is missing.

## Installation

From the repository root, install the script and unit file:

```sh
sudo install -Dm0755 auto-internal-keyboard.sh /usr/local/bin/auto-internal-keyboard.sh
sudo install -Dm0644 auto-internal-keyboard.service /etc/systemd/system/auto-internal-keyboard.service
sudo install -d -m0755 /etc/auto-internal-keyboard
sudo install -Dm0644 /dev/null /etc/auto-internal-keyboard/keyboards.tsv
sudo systemctl daemon-reload
sudo systemctl enable --now auto-internal-keyboard.service
```

The configuration directory and file are created before the service starts because the unit protects the system configuration paths as read-only. The service runs as root and starts after, and requires, `systemd-udevd.service`.

## Configuration

The registry is `/etc/auto-internal-keyboard/keyboards.tsv`. Use the `add` and `delete` commands rather than editing this file manually. Each non-comment row has seven tab-separated fields:

```text
ID<TAB>NAME<TAB>ID_PATH<TAB>ID_SERIAL<TAB>PHYS<TAB>VENDOR<TAB>MODEL
```

Text fields are stored as base64 without line wrapping. Empty fields are stored as `-`. The ID is a short hash derived from the recorded device identity fields. Matching prefers a serial number, then Bluetooth `phys`, then USB physical path, and finally vendor/model IDs. The device name is included in every match.

To identify available event devices before adding one:

```sh
sudo /usr/local/bin/auto-internal-keyboard.sh list
```

Add the external keyboard shown by that command:

```sh
sudo /usr/local/bin/auto-internal-keyboard.sh add /dev/input/eventN
```

The script refuses to add the keyboard it currently detects as internal and refuses devices without sufficiently stable identity properties. If the service is active, changing the registry automatically restarts it.

## CLI reference

The installed command is `/usr/local/bin/auto-internal-keyboard.sh`.

```text
auto-internal-keyboard.sh run
auto-internal-keyboard.sh list
auto-internal-keyboard.sh configured
auto-internal-keyboard.sh detect
auto-internal-keyboard.sh status
auto-internal-keyboard.sh add /dev/input/eventN
auto-internal-keyboard.sh delete ID
auto-internal-keyboard.sh delete /dev/input/eventN
```

- `run`: Run the service in the foreground. It requires root and remains attached to the udev monitor.
- `list`: List current keyboard devices and classify them as `internal`, `external`, `virtual`, `ignored`, or `unconfigured`.
- `configured`: List registered keyboards, whether a matching device is currently found, and the match key in use.
- `detect`: Print the detected internal keyboard device and name. It exits unsuccessfully unless exactly one valid candidate is identified.
- `status`: Show the detected internal keyboard, configured external count, expected internal-keyboard state, service state, and configuration path.
- `add`: Add a keyboard to the registry. The argument must be an existing `/dev/input/eventN` device.
- `delete` (also `del` and `remove`): Remove a configured keyboard by its full ID, an unambiguous ID prefix, or its current event-device path.
- `help`, `-h`, `--help`: Print usage.

`list`, `configured`, `detect`, and `status` check the required commands but do not themselves require root. Device access and system configuration may still require appropriate permissions.

## systemd usage

Start, stop, and inspect the service:

```sh
sudo systemctl start auto-internal-keyboard.service
sudo systemctl stop auto-internal-keyboard.service
sudo systemctl restart auto-internal-keyboard.service
sudo systemctl status auto-internal-keyboard.service
```

Enable or disable automatic startup:

```sh
sudo systemctl enable auto-internal-keyboard.service
sudo systemctl disable auto-internal-keyboard.service
```

The unit uses `Restart=on-failure` with a two-second delay. It runs as root with several systemd hardening options, including a read-only protected system, `PrivateTmp`, and no new privileges. The script writes its registry under `/etc/auto-internal-keyboard`, so that path must remain writable by the service's root process.

The script logs through `logger` with the tag `auto-internal-keyboard`. View service and program logs with:

```sh
sudo journalctl -u auto-internal-keyboard.service
sudo journalctl -t auto-internal-keyboard
```

## Uninstallation

Stop and disable the service, remove the installed files, and remove the registry if it is no longer needed:

```sh
sudo systemctl disable --now auto-internal-keyboard.service
sudo rm -f /etc/systemd/system/auto-internal-keyboard.service
sudo rm -f /usr/local/bin/auto-internal-keyboard.sh
sudo rm -rf /etc/auto-internal-keyboard
sudo systemctl daemon-reload
```

Removing the registry deletes the configured external-keyboard list. Keep a copy of `/etc/auto-internal-keyboard/keyboards.tsv` first if it may be needed later.

## Troubleshooting

### The internal keyboard is not disabled

Run:

```sh
sudo /usr/local/bin/auto-internal-keyboard.sh detect
sudo /usr/local/bin/auto-internal-keyboard.sh list
sudo /usr/local/bin/auto-internal-keyboard.sh configured
sudo /usr/local/bin/auto-internal-keyboard.sh status
```

Confirm that the intended external keyboard is registered and shown as online. If detection is ambiguous or has no sufficiently strong internal candidate, no keyboard is disabled by design. Check that `evtest` is installed and inspect the journal for grab failures.

### The external keyboard is not shown as online

The registry matches identity properties captured when the device was added. The device name, serial, physical path, `phys`, and vendor/model values may have changed or may not be stable enough for that device. Remove the stale entry and add the currently present event device again. For a 2.5G receiver, also see the known limitation above: the receiver may remain online even when the keyboard behind it is not.

### The service will not start

Check the unit and recent logs:

```sh
sudo systemctl status auto-internal-keyboard.service
sudo journalctl -u auto-internal-keyboard.service -b
```

Common causes include a missing required command, a missing executable at `/usr/local/bin/auto-internal-keyboard.sh`, incorrect permissions, or an unavailable `systemd-udevd.service`. Run the script directly as root to see immediate diagnostics:

```sh
sudo /usr/local/bin/auto-internal-keyboard.sh run
```

Stop it with `Ctrl-C`.

### The keyboard remains disabled after stopping

The script releases its `evtest --grab` process on normal shutdown and on termination. Restart or stop the service, then verify the service logs. If the process was forcibly terminated or the system state is otherwise inconsistent, check for an `evtest` process and terminate only the process belonging to this service before starting it again.
