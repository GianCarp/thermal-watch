# thermal-logger.sh internals

This document explains how the script actually works. For motivation and setup,
see [README.md](README.md).

## The three rules

The script exists to detect heat being generated at the CPU but not reaching the
coolant loop. It evaluates three rules against every sample, each rule is
referred to throughout this document by name.

| Rule | Condition                                            | Strikes |
| ---- | ---------------------------------------------------- | ------- |
| pump | pump RPM is 0                                        | 1       |
| gap  | Tctl minus coolant exceeds `GAP_LIMIT` (default 40C) | 3       |
| Tctl | Tctl exceeds `TCTL_LIMIT` (default 90C)              | 3       |

The **gap rule** is the important one, and the reason the project exists.
Coolant temperature is a proxy for how much heat the loop is actually carrying,
so a hot CPU sitting next to cold coolant means circulation has stopped, this is
exactly the failure described in the README. Neither number alone reveals it:
the CPU throttling at 95C could be due to an inadequate cooler, high workloads,
excessively high ambient conditions, etc, and coolant at 33C looks perfectly
healthy in isolation.

The **pump rule** catches the same failure more directly when the AIO reports an
RPM of 0. The **Tctl rule** is a general backstop for overheating from any
cause - a failed fan, blocked radiator, or a cooler that simply cannot keep up.

The "strikes" column is how many consecutive samples must violate a rule before
it alerts; see [Alert state](#alert-state-strike-counters-and-last_alert) for
why two of them need more than one.

## Where the numbers come from

The script reads two kernel interfaces. Every hardware reading (temperatures,
pump RPM, fan RPM) comes from `/sys/class/hwmon/`. The only non-hardware column
in thermal-logger is CPU usage, which comes from `/proc/stat`.

### /sys/class/hwmon/ - the hardware monitoring framework

Before discussing hwmon, a note on the word "chip" is required as the term is
used throughout this section and by lm-sensors itself. "Chip" means one
registered source of sensor readings, so one hwmon device that is not
necessarily a physical chip. The term is historical. Hardware monitoring
originally meant a dedicated IC on the motherboard, typically a Super I/O chip
sitting on the LPC or SMBus, whose whole job was reading thermistors and fan
tachometers, and exposing them over registers. One chip, many sensors. hwmon was
built for that, and the name stuck.

Most hwmon devices today are not that at all:

| Driver       | What it actually talks to                     |
| ------------ | --------------------------------------------- |
| k10temp      | a register inside the AMD CPU                 |
| nvme         | SMART data from the SSD controller over PCIe  |
| kraken2023   | a USB HID microcontroller in the pump head    |
| gigabyte_wmi | the board's embedded controller, via ACPI/WMI |
| amdgpu       | registers on the GPU                          |

Different hardware, buses, and mechanisms entirely. What they share is being one
addressable thing that answers questions about sensor values, so hwmon models
them identically. So, treat the term "chip" as 'one sensor source with a name
and a set of readings'. This abstraction is desirable as it allows `sensors` to
read hardware it knows nothing about, due to a common interface.

hwmon is the kernel subsystem that sensor drivers register with. Each driver
that can report temperatures, fan speeds, or voltages gets a directory under
`/sys/class/hwmon/`. These directories are named sequentially: `hwmon0`,
`hwmon1`, `hwmon2`, and so on.

These directories appear as drivers register at runtime, typically at boot as
hardware is probed but also as hardware is plugged in. Plug in a USB-connected
AIO and its driver binds and registers a new hwmon device, unplug it and the
directory disappears. The directory numbering is simply registration order,
which is why it can differ between boots and why the script matches chips by
name rather than by number.

Each `hwmonN` directory contains:

- a `name` file holding the driver's identifier, this is the stable handle for
  identifying which chip a directory belongs to. For example, these are some of
  the namefiles for my system: `k10temp`, `kraken2023`, `gigabyte_wmi`, `nvme`.
- one file per individual reading: `temp1_input`, `temp2_input`, `fan1_input`,
  `fan2_input`, `in0_input` for voltages, etc. The naming is a kernel-wide
  convention: type, index, then the kind of value.
- optional metadata files alongside them: `temp1_label` for a "friendlier" name
  like "Coolant temp", `temp1_crit` for the critical threshold, or temp1_max,
  fan1_min, etc.

The layout of `/sys/class/hwmon` is something like this:

```
/sys/class/hwmon/
├── hwmon0 -> ../../devices/.../hwmon/hwmon0     symlinks into /sys/devices
├── hwmon1 -> ...
├── hwmon2/                                      the AIO
│   ├── name                "kraken2023"         chip identifier
│   ├── temp1_input         29500                coolant, millidegrees C
│   ├── temp1_label         "Coolant temp"       Friendly name
│   ├── fan1_input          1950                 pump, RPM
│   ├── fan1_label          "Pump speed"
│   ├── fan2_input          780                  radiator fan, RPM
│   ├── fan2_label          "Fan speed"
│   └── pwm1                128                  writable: duty control
│
├── hwmon3/                                      the CPU
│   ├── name                "k10temp"
│   ├── temp1_input         41200                41.2 C
│   ├── temp1_label         "Tctl"
│   ├── temp2_input         38000
│   └── temp2_label         "Tccd1"
│
└── hwmon4/                                      the NVMe SSD
    ├── name                "nvme"
    ├── temp1_input         46900
    ├── temp1_label         "Composite"
    ├── temp1_crit          84850                critical threshold
    └── temp1_max           81850
```

The pattern is always the same three layers: directory = one chip, `name` =
which chip it is, `<type><index>_input` = one live reading, with optional
`_label` / `_crit` / `_max` files describing it. Every driver follows this
convention, which is what makes a single generic tool like sensors able to read
hardware it knows nothing about.

Each `_input` file contains one number in fixed, driver-independent units -
millidegrees Celsius for temperatures, RPM for fans, millivolts for voltages.
So:

```
$ cat /sys/class/hwmon/hwmon3/name
k10temp
$ cat /sys/class/hwmon/hwmon3/temp1_input
41200
```

That is Tctl at 41.2C. Worth exploring on your own machine:

```
ls -l /sys/class/hwmon/
cat /sys/class/hwmon/hwmon*/name
grep . /sys/class/hwmon/hwmon*/temp1_input
```

### These files are interfaces

sysfs is a virtual filesystem, none of it exists on disk - nothing is
periodically writing updated values into these files. The driver is not
maintaining a file; it has registered a handler.

What (roughly) happens on `cat temp1_input`:

1. The read syscall reaches sysfs rather than a real filesystem.
2. sysfs looks up the attribute behind that filename and calls the driver's
   `show()` function for it.
3. The driver queries the hardware right then - reading a CPU register, an I2C
   transaction to a sensor chip, or a USB HID report to the AIO controller.
4. The driver formats the result as text into the read buffer.

The value is produced at the instant of the read, not fetched from something
continuously updated. The file is a stable interface to a live query. This is
the "everything is a file" philosophy applied to device state, allowing ordinary
`read()` and therefore `cat`, `grep`, shell redirection, etc becomes the API
with no special syscalls, no library, and no daemon in between.

Note that many drivers cache internally, refusing to re-query the hardware more
than every second or two. This is accepted as the underlying bus transaction can
be slow or the chip itself only updates that often. So "queried at read time" is
true of the driver call, while the number may be up to a second or so old. This
has no effects for thermal-logger as it has a 30s sampling interval.

As these are ordinary readable files with permissive modes, any user can read
them. That is the entire reason thermal-watch needs no privileges: monitoring is
reading, whereas setting pump duty goes through a different path (a USB HID
device node) that does require root, which is why `liquidctl` needs `sudo` and
this script does not.

### From sysfs to a usable snapshot

Everything above is what a program could read directly. thermal-logger does not.
Reading sysfs directly means globbing `/sys/class/hwmon/hwmon*/`, opening each
`name` file to work out which chip is which, opening every `_input` file
individually, pairing each with its `_label`, and dividing raw millidegrees down
to Celsius. That is a lot of file handling to produce one row of a CSV, and the
`hwmonN` numbering shifts between boots, so the globbing has to be re-resolved
every time anyway.

lm-sensors already does exactly this work. Once per sample, thermal-logger forks
to exec `sensors -j`, which returns every chip's readings as JSON; already
grouped, labelled, and scaled. `sensors` is a C program, internally it walks
`/sys/class/hwmon/` and reads each file with `open()` and `read()` syscalls in
one process, so the whole machine's state is gathered microseconds apart and a
CSV row captures effectively one moment in time.

### Reading every chip at once: sensors -j

So, `sensors` (from lm-sensors) is a convenience layer over the virtual file
system interface. Specifically, `sensors -j` does the following:

1. Walks every `hwmonN` directory.
2. Reads each directory's `name` file, appends the bus location to disambiguate
   multiple chips of the same type, and uses that as the chip identifier - e.g.
   `k10temp-pci-00c3`, `kraken2023-hid-3-2`, `nvme-pci-0200`.
3. Groups that chip's readings into features. This is libsensors' own data
   model, a chip has features, and a feature has subfeatures. A feature is one
   thing being measured - the coolant, Tctl, the pump; and its subfeatures are
   the individual values associated with it: the current reading (`_input`), a
   critical threshold (`_crit`), a maximum (`_max`), an alarm flag. Each feature
   takes its name from the corresponding `_label` file if one exists, so
   `temp1_input` is presented under `Tctl` rather than `temp1`.
4. Applies scaling, e.g. dividing the raw millidegrees to give 41.2C. Also does
   any renaming or computation configured in `/etc/sensors3.conf` and
   `/etc/sensors.d/`.

`sensors` prints this as a text table. The `-j` flag emits it as JSON instead,
with a top-level key per chip, whose value holds the features, each of which
holds the original sysfs field names as keys:

```json
"kraken2023-hid-3-2": {          <- level 1: chip
    "Coolant temp": {            <- level 2: feature (from temp1_label)
      "temp1_input": 29.5        <- level 3: sysfs field name -> value
    }
}
```

Note the three levels of nesting: chip, then feature, then subfeature. Reaching
a value means descending all three. This is why the structure is not simply chip
-> value: a feature can carry several subfeatures, as with the NVMe temperature,
which reports its current reading alongside the thresholds at which it
throttles:

```json
"Composite": {
  "temp1_input": 46.9,
  "temp1_crit": 84.85,
  "temp1_max": 81.85
}
```

Both naming systems from earlier survive into the JSON: the friendly `_label`
text becomes the feature key (`Tctl`, `Coolant temp`), while the kernel's own
sysfs filename remains the subfeature key (`temp1_input`, `fan1_input`). The
script's selectors match on one layer or the other depending on which is more
stable for that chip, as described below.

### Parsing the JSON with jq

`sensors -j` gives one JSON object per sample containing all the state of
interest. The previous section described its exact shape: chip, then feature,
then subfeature (sysfs field). What remains is pulling individual values out of
this JSON object.

That is what jq is for. jq is a command-line JSON parser. It takes JSON on stdin
and a query expression as its argument, and prints whatever the expression
selects. The script holds the whole JSON object in a shell variable and runs a
jq query against it for each value it needs.

The CPU temperature, for example:

```sh
tctl=$(jq -r 'to_entries[] | select(.key | startswith("k10temp")) | .value.Tctl.temp1_input // empty' <<<"$j")
```

Read left to right: turn the top-level object into key/value pairs, keep the one
whose key starts with `k10temp`, then descend `Tctl` -> `temp1_input`. `-r`
outputs a bare value rather than a quoted JSON string, and `// empty` yields an
empty string instead of `null` if the path is missing. `<<<"$j"` feeds the
stored JSON object in on stdin.

The two parts of this query, which chip and which value inside it, are each
matched in a way chosen for stability, and it is worth being explicit about why.

The chip is matched by prefix rather than by its full identifier because that
identifier is `name` plus a bus location, and only the first half is stable.
`k10temp-pci-00c3` embeds a PCI address; `kraken2023-hid-3-2` embeds a USB bus
and port number. Move the AIO's internal USB cable to a different header and the
suffix changes. The same is true across some kernel or firmware updates. The
driver name in front never changes, so matching on it and ignoring the rest
survives any of that.

The value inside the chip is reached by label: `.value.Tctl` - as for k10temp
the label is the meaningful discriminator. This chip exposes several
temperatures (`temp1_input` is Tctl, `temp2_input` is Tccd1), and which index
maps to which is a detail of the driver, whereas `Tctl` names the thing we
actually want.

The Kraken selectors go one level deeper and match on the sysfs field name
rather than the feature label:

```sh
pump=$(jq -r '[..|objects|to_entries[]|select(.key|startswith("fan1_input"))][0].value // empty' <<<"$kraken")
```

`..` recurses through the whole subtree, so this finds `fan1_input` wherever it
sits regardless of what the feature above it is called. This is the choice
between naming layers mentioned earlier: feature labels are the friendly layer
and can vary, while `fan1_input` is the kernel's own naming and is stable. For
this chip, `fan1_input` is the pump, `fan2_input` the radiator fan, and
`temp1_input` the coolant.

The reasoning inverts here compared to the CPU query. There, the label was the
stable discriminator, here it is the field name. `fan1` versus `fan2` is fixed
by the driver, while the labels above them are only a presentation layer, read
from `_label` files and overridable by user config in /etc/sensors.d/.

Each of these is a separate fork and exec of jq, so a sample costs several
short-lived processes. At a 30 second interval this is irrelevant, but it could
be collapsed into a single jq call emitting all values at once if the sampling
rate ever mattered.

## CPU usage: /proc/stat

The one column that is not a hardware reading is CPU usage, and it comes from a
different kernel interface, namely procfs.

### procfs

The procfs interface is accessible via `/proc`, which is a pseudo-filesystem. It
uses the same idea as sysfs - nothing exists on disk, and the kernel generates
each file's content when requested. It predates sysfs and is less structured.
Where sysfs is a strict one-value-per-file device tree, procfs does not follow a
clean convention.

For example, `ps` and `top` are procfs consumers which read the per-process
directories at `/proc/<pid>/`. `top`'s CPU percentages come from `/proc/stat` in
exactly the way described below.

### What /proc/stat contains

`/proc/stat` is a single virtual file containing the kernel's accounting of
scheduler activity since boot, i.e. how CPU time has been spent, plus counters
for context switches, interrupts, processes created, and the boot timestamp.
Unlike sysfs, where each file holds exactly one value, this is a multi-line text
file that a reader is expected to parse. `cat /proc/stat` to see the whole
thing.

The script only needs the first line, e.g.:

```
cpu 123456 234 45678 9876543 3210 0 456 0 0 0
```

Each column corresponds to a field in the table below, in this order. The
numbers are counts of ticks, where a tick is 1/100th of a second - the fixed
unit `/proc/stat` reports in. So in the example above, the first field is `user`
at 123,456 ticks, meaning roughly 20 minutes have been spent running user-space
code since boot.

| Field      | Meaning                                     |
| ---------- | ------------------------------------------- |
| user       | running user-space code                     |
| nice       | running user-space code at lowered priority |
| system     | running kernel code on behalf of a process  |
| idle       | doing nothing                               |
| iowait     | idle, but with a process blocked on I/O     |
| irq        | servicing hardware interrupts               |
| softirq    | servicing deferred interrupt work           |
| steal      | time taken by the hypervisor (VMs only)     |
| guest      | running a guest VM (host kernels only)      |
| guest_nice | running a guest VM at lowered priority      |

The script reads the first eight fields and discards `guest` and `guest_nice`,
which is what the trailing _ in its `read` call is for. The kernel already
includes guest time within `user` and `guest_nice` within `nice`, so summing all
ten would double-count it. `steal` is read and summed normally, however on
hardware with no hypervisor beneath `steal` stays zero.

Below the first line, which is an aggregate of all cores, the same field data is
presented but for each individual core - e.g. `cpu0`, `cpu1`, and so on. A
second corresponds to 100 ticks, so for every second that passes the sum of all
fields on a given core's line increase by 100. These 100 ticks are spread across
whichever fields describe what that core was actually doing.

As the first line is the sum of all cores, a CPU with n cores has this first
line increase by n * 100 ticks each second. So this aggregate line accounts
total CPU time, not real time. For example, on an 8-core machine 800 ticks will
occur per second. This means that a tick count from the aggregate line cannot be
converted into a real-world elapsed time without knowing the core count. The
usage calculation below is unaffected, as the core count cancels out however it
is still important to understand this distinction.

### Counters, not gauages

Every hwmon value read is a gauge, it represents the state of something right
now. This property makes a single read meaningful, e.g. Tctl is 41.2C at this
instant.

Conversely, the `/proc/stat` fields are monotonically increasing counters. Each
field represents a total accumulated since boot, so a single read is useless.
idle 123456 indicates that the CPU has spent 123456 ticks idle since boot. This
reading alone does not help determine the state of the machine. To determine the
state of the machine, a rate is required. To get a rate, two readings are
required. Specifically, to determine the percentage of time the CPU has been
busy, we need the difference in total time between our two reads
($\Delta{total}$) and the difference in idle time ($\Delta{idle}$). Then:

$$\%busy = \frac{\Delta{total}-\Delta{idle}}{\Delta{total}}\times 100$$

**Example using the script's default 30 seconds interval, on a single-core
machine:**

- Sample 1 at 12:00:00 with total = 1,000,000 and idle = 900,000
- Sample 2 at 12:00:30 with total = 1,003,000 and idle = 901,000

Between the two reads, total increased by 3,000 ticks. 1,000 of these ticks were
idle. So, the CPU was doing work for ~66.6% of the time over this elapsed
window. With more cores the same 30 seconds accumulates more ticks, e.g. 24,000
on an 8-core machine as each core contributes its own 100 per second. The
formula is unchanged as $\Delta{total}$ becomes the total CPU capacity in the
window as opposed to the single core in the example above. Similarly,
$\Delta{idle}$ is the sum of unused ticks across all cores.

Note that the interval is never measured with a clock directly, but rather by
the number of ticks which have accumulated between the two reads. This example
should make it obvious why a single read is of no use.

### cpu_usage()

With this theory in mind, let's examine `cpu_usage()`

```sh
prev_total=0
prev_idle=0
cpu_usage() {
    read -r _ user nice system idle iowait irq softirq steal _ < /proc/stat
    local total=$((user + nice + system + idle + iowait + irq + softirq + steal))
    local didle=$((idle + iowait - prev_idle))
    local dtotal=$((total - prev_total))
    prev_total=$total
    prev_idle=$((idle + iowait))
    if (( dtotal <= 0 )); then echo 0; return; fi
    echo $(( (100 * (dtotal - didle)) / dtotal ))
}
```

- `read` consumes only the first line of the file and unpacks it into variables.
  The leading `_` discards the `cpu` label, the trailing `_` absorbs `guest` and
  `guest_nice`. `read` is a shell builtin, so no process is forked to do this.
- `prev_total` and `prev_idle` are declared _outside_ the function. Bash
  functions can write caller-scope variables, so these persist across calls:
  each call computes its delta against the previous call's values, then
  overwrites them ready for the next one.
- `iowait` is folded into idle, since the CPU is not executing instructions
  during it. `top` and most other tools classify it the same way.
- The `(( dtotal <= 0 ))` guard returns 0 for the degenerate cases: a delta
  computed against the initial zeros, or two calls landing within the same tick,
  which would otherwise divide by zero.
- Each call reports average usage since the previous call, which is exactly the
  window each CSV row covers.

`prev_total` and `prev_idle` are set to 0 prior to the first call to
`cpu_usage`, which initialises `prev_*` to the real values by reading
`/proc/stat`. As this first call subtracts 0, its result covers the machine's
entire uptime rather than a sampling interval, so its stdout is redirected to
`/dev/null`. The `prev_*` assignments persist after the call because they are
not declared `local`, unlike `total`, `dtotal`, and `didle`.

## notify()

```sh
notify() {
    notify-send -u critical "Thermal watch" "$1" 2>/dev/null || true
    echo "$(date -Is) ALERT: $1" >> "$LOG_DIR/alerts.log"
}
```

This function delivers each alert twice, to two places. notify-send raises a
desktop notification at critical urgency, which on most desktops stays on screen
until dismissed. The echo appends a timestamped line to alerts.log, so the alert
survives being dismissed, or never being seen at all if the session was locked
or the notification daemon was not running.

The `2>/dev/null || true` makes notification failure non-fatal: if no
notification daemon is reachable, the error is discarded and the `|| true`
prevents a non-zero exit status from mattering.

## Alert state: strike counters and last_alert

Each pass of the main loop is otherwise self-contained: read the sensors, write
a row, evaluate the rules. Three variables are declared before the loop because
they must persist across iterations, for the same reason `prev_total` and
`prev_idle` sit outside `cpu_usage()`.

```sh
over_tctl_count=0
over_gap_count=0
last_alert=0
```

### The spike counters

`over_tctl_count` and `over_gap_count` each count how many consecutive samples
have violated their rule, and reset to zero the moment a sample comes back under
the limit.

They exist because of how Ryzen CPUs behave. Any tiny background task triggers
an aggressive boost, spiking Tctl for a second or two. A sample landing
mid-spike shows a large Tctl-to-coolant gap that is entirely benign, and without
the counters that alone would fire an alert.

A real circulation failure does not look like that: the gap is sustained for
minutes and keeps growing. Requiring N consecutive violations (default 3, so
~90s at the default interval) filters out the spikes while delaying a genuine
alert by only a couple of samples.

The pump rule needs no counter. A pump reporting 0 RPM is never a transient, so
it alerts on the first sample that sees it.

### last_alert and maybe_alert()

`last_alert` holds the epoch timestamp of the most recent notification sent. It
exists because alert conditions persist: once "pump RPM is 0" is true it stays
true on every subsequent sample, so without rate limiting a single failure would
produce a notification every 30 seconds until shutdown.

`maybe_alert()` is where that timestamp is read and written. It wraps `notify()`
and decides whether an alert should actually be sent:

```sh
maybe_alert() {
    local msg="$1"
    local now
    now=$(date +%s)
    if (( now - last_alert >= ALERT_COOLDOWN )); then
        notify "$msg"
        last_alert=$now
    fi
}
```

It compares the current epoch time against `last_alert` and only calls
`notify()` if at least `ALERT_COOLDOWN` seconds (default 300) have passed,
recording the new timestamp when it does. Suppressed alerts are simply not sent;
the condition is re-evaluated from scratch next sample, so the next one past the
cooldown alerts again.

The cooldown is deliberately global rather than per-rule. The failure modes
overlap, a dead pump trips the pump rule immediately, the gap rule will trigger
shortly after, and the Tctl rule later still. All three notifications about one
problem is noise. One every five minutes is enough to act on.

## The main loop

```sh
while true; do
    ...
    sleep "$INTERVAL"
done
```

An infinite loop, where each iteration is one sample.

The iteration opens by timestamping with `date -Is`, which becomes the row's
first column, then makes a single `sensors -j` call and captures the whole
snapshot into a variable. Every hardware value for the row is extracted from
that one JSON object by the jq queries described above, so all of them come from
the same instant. `cpu_usage()` supplies the remaining column, reporting average
usage over the window since the previous iteration.

The row is then appended to `LOG_FILE`. The header is written only when the file
is empty, which is true when the file does not exist and when it has zero size.
Since `LOG_FILE` embeds the current date, this starts a fresh file with a fresh
header each day the script runs. Values are written with `${var:-}` so that a
missing sensor leaves an empty cell rather than aborting the script, as the
script runs under `set -u`.

With the row written, the three rules are evaluated. The pump rule comes first
and alerts immediately, then the gap and Tctl rules update their strike
counters. All the temperature comparisons go through `awk`, since sensor values
are decimals like `41.2` and bash arithmetic is integer-only.

The iteration ends with `sleep "$INTERVAL"`. The effective period is therefore
the interval plus however long sampling took, so the loop drifts slightly rather
than firing on exact wall-clock boundaries. For one sensors call and a few jq
invocations that drift is milliseconds, and nothing here depends on precise
timing.

## Configuration

Every setting at the top follows the same pattern:

```sh
INTERVAL="${THERMAL_INTERVAL:-30}"
```

Environment variables rather than command-line flags are used as systemd feeds
them natively. `Environment=` lines in the [Service] section of the unit file
become the config, with no argument parsing in the script. The same variables
can be set as a one-shot prefix when running interactively
(`THERMAL_INTERVAL=5 ./thermal-logger.sh`), and the defaults apply when neither
is present.

## Designed to run under systemd

The script is written to be run as a systemd service, not as a standalone
daemon. This has shaped the script to a simple infinte loop that uses no
explicit fork calls or signal handling. systemd owns the lifecycle.

The unit declares `Type=simple`, which tells systemd to exec the script and
treat it as running for as long as that process lives. The script stays in the
foreground of its own process and never tries to detach or background itself;
systemd is its parent and supervisor, captures its stdout and stderr into the
journal, and restarts it via `Restart=on-failure` if it ever exits abnormally.
`systemctl --user start` and `stop` are what begin and end it.

Two properties of the unit shape how it behaves:

- It is a **user unit**, installed in `~/.config/systemd/user/` and managed with
  `systemctl --user`, so the process runs as your user inside your session. That
  is what lets `notify-send` reach your desktop's notification daemon directly.
  A system-wide root service would need extra plumbing to find and talk to a
  user's session bus.
- `WantedBy=default.target` starts it at login rather than at boot, so the
  logger only runs while you are logged in - which is also when you are at the
  machine to see a notification.

Configuration flows from the unit into the script through the environment.
`Environment=` lines in the `[Service]` section become part of the environment
systemd passes when it executes the script, where the `${VAR:-default}`
expansions pick them up. The unit file is therefore also the config file.
