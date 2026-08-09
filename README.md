# thermal-watch

Thermal logger with notification system for Linux desktops with an AIO liquid
cooler. Samples key temperatures on a timer, appends them to a daily CSV. Fires
a desktop notification the moment the numbers look like a cooling failure.

**Hardware notes:** written against an AMD system (k10temp) with an NZXT Kraken
2023 (kraken2023-hid kernel driver) on a Gigabyte board (gigabyte_wmi). The jq
selectors in thermal-logger.sh match sensor chips by name prefix, so other
hardware will need those selectors adjusted - run `sensors -j` to see your chip
names.

## Motivation

This project was written as a result of an AIO that had an out of box failure
with its pump.

I only discovered the failure by chance. After installing the AIO, on booting
the system for the first time I happened to look at the temperature reading on
the AIO screen itself and noticed the coolant was already ~50C with nothing
running, and climbing - past 60C within minutes. With no circulation, the small
volume of coolant sitting at the CPU block was soaking up heat with nowhere to
send it. `sensors` showed the CPU (Tctl) at ~95C at idle, thermal throttling.

The pump was found to have a failure out of the box, as setting pump duty to
100% with `sudo liquidctl set pump speed 100` had no effect on the actual pump
speed; it was still observed at 0 rpm with `sudo liquidctl status`, while the
fans responded to commands normally.

Later readings from a cool start made the failure mode clearer. CPU at 70C+
while the coolant sat at ~35C. Heat was being generated at the CPU but never
reaching the loop. A large gap between coolant and CPU temperatures, combined
with a pump RPM of 0 when duty was set to 100% made it evident that it was
indeed a failure with the pump. The entire AIO was replaced under warranty.

thermal-watch monitors for exactly this failure mode: pump RPM at zero or a
sustained gap between CPU and coolant temperature. The next cooling failure is a
desktop notification within a minute or two, not a chance glance at a screen.

The logger runs as a normal, unprivileged user as opposed to requiring root like
`liquidctl` does. `liquidctl` requires root as it sends commands to the cooler,
which involves writing to a USB HID device. Monitoring only reads: the kernel's
hwmon drivers publish the required values as world-readable files under
`/sys/class/hwmon/`, and `sensors -j` simply reads these files, meaning root
privileges are not required for thermal-watch. This also means the systemd
service can be per-user as opposed to system-wide, enabling desktop
notifications without requiring plumbing between root and user sessions.

## How thermal-watch monitors

- Samples every 30s (configurable): CPU usage, Tctl, coolant temp, pump RPM, fan
  RPM, motherboard temp3 (VRM area), NVMe composite
- Appends to a daily CSV in `~/.local/share/thermal-watch/`
- Alerts via desktop notification (and `alerts.log`) on:
  - Pump RPM at 0
  - Tctl and coolant temperature gap over 40C for 3 consecutive samples
  - Tctl over 90C for 3 consecutive samples

The consecutive-sample requirement exists because Ryzen CPUs boost aggressively
on tiny background tasks, producing spikes in Tctl that last a second or two.
For circulation failure, the temperature gap is sustained for longer durations.

See [thermal-logger.md](thermal-logger.md) for how the script works internally.

## Dependencies

```
sudo apt install lm-sensors jq libnotify-bin -y
```

| Package       | Used for                                    |
| ------------- | ------------------------------------------- |
| lm-sensors    | `sensors -j` - all temperature/RPM readings |
| jq            | Parsing the JSON sensor output              |
| libnotify-bin | `notify-send` desktop notifications         |

## Setup

Clone the repo, then install the script to `~/.local/bin`:

```
cd thermal-watch
mkdir -p ~/.local/bin
cp thermal-logger.sh ~/.local/bin/
chmod +x ~/.local/bin/thermal-logger.sh
```

### Why ~/.local/bin

`~/.local` is the per-user mirror of the system directories, defined by the XDG
Base Directory specification. Where system-wide software installed by the
package manager lands in `/usr/bin` (one shared copy on disk that every user
runs), `~/.local/bin` holds executables installed just for the current user - no
sudo required, and invisible to other accounts on the machine. The same
convention is why this project logs to `~/.local/share/thermal-watch/` as
`~/.local/share` is the per-user equivalent of `/usr/share` for application
data.

Keeping the executable in `~/.local/bin` separates the installed script from the
source; you can move, edit, or delete the cloned repo without breaking the
running service, and re-install by copying again. The systemd unit points at
`%h/.local/bin/thermal-logger.sh` (where %h is your home directory).

On modern Ubuntu systems, `~/.profile` adds `~/.local/bin` to your PATH
automatically when the directory exists, so after installing you can run
`thermal-logger.sh` from anywhere.

### Test it interactively first

Run in the foreground with a fast interval:

```
THERMAL_INTERVAL=5 ~/.local/bin/thermal-logger.sh
```

In another terminal, watch the CSV grow:

```
tail -f ~/.local/share/thermal-watch/$(date +%Y-%m-%d).csv
```

Every column should populate: cpu_usage, tctl, coolant, pump_rpm, fan_rpm,
temp3, nvme.

To sanity-check alerting, temporarily lower the gap threshold:

```
THERMAL_INTERVAL=5 THERMAL_GAP_LIMIT=1 ~/.local/bin/thermal-logger.sh
```

A notification should appear after 3 samples (~15s), since Tctl always sits more
than 1C above coolant.

### Install as a user service (runs at login)

```
mkdir -p ~/.config/systemd/user
cp thermal-watch.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now thermal-watch.service
systemctl --user status thermal-watch.service
```

One CSV per day accumulates in `~/.local/share/thermal-watch/`.

## Configuration

All settings are environment variables with sensible defaults. For a permanent
change, add `Environment=` lines to the service file.

| Variable               | Default                      | Meaning                                 |
| ---------------------- | ---------------------------- | --------------------------------------- |
| THERMAL_INTERVAL       | 30                           | Seconds between samples                 |
| THERMAL_GAP_LIMIT      | 40                           | Max Tctl minus coolant (C) before alert |
| THERMAL_GAP_STRIKES    | 3                            | Consecutive over-gap samples to alert   |
| THERMAL_TCTL_LIMIT     | 90                           | Sustained Tctl alarm level (C)          |
| THERMAL_TCTL_STRIKES   | 3                            | Consecutive over-limit samples to alert |
| THERMAL_ALERT_COOLDOWN | 300                          | Seconds between repeat notifications    |
| THERMAL_LOG_DIR        | ~/.local/share/thermal-watch | Log location                            |

Example - sample every 60s with a stricter gap:

```
[Service]
Environment=THERMAL_INTERVAL=60
Environment=THERMAL_GAP_LIMIT=35
```
