# mac-usb-smart

Read SMART health data from a SATA drive in a USB adapter on macOS. `smartctl` can't do this on a Mac, because Apple's USB storage drivers don't pass ATA commands through.

Flash drives and memory cards have no health data. For those, macsmart can [read all of it once](#flash-drives-and-memory-cards) and report what can't be read. And if macOS can't open a card or drive at all, macsmart can [get its files off](#rescue-files-from-a-card-that-wont-open).

There is an app and a command, and they give the same verdict:

<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/healthy-dark.png"><img src="App/Screenshots/healthy-light.png" alt="The macsmart app: a healthy 256 GB SSD, with its age, data written and share of write life used" width="100%"></picture>

```
$ sudo macsmart read
M4-CT256M4SSD2  256 GB SSD
via Insignia NS-PACS2B25(-C), UAS (USB 3 streams)

Verdict:            HEALTHY
Drive's own check:  passed
Life used:          7%  (Device Statistics: 4%, attribute 202: 7%)
Powered on:         78,570 hours (9.0 years)
Data written:       17.2 TB
Data read:          13.2 TB
Power cycles:       643
Temperature:        not reported

  [note] 24 flash program/erase failures: blocks the drive retired. Normal in small numbers; worth watching if it climbs.
```

## Install

```sh
brew install --cask freddicus/tap/macsmart-app    # the app, for macOS 13 or later
brew install freddicus/tap/macsmart               # the command, for macOS 12 or later
```

You can install either one or both. Both run on Apple silicon and Intel Macs, and are signed and notarized. With the command, Homebrew also installs smartmontools, for drive-specific attribute names (see [Attribute names](#attribute-names-optional-smartmontools)). To skip that, add `--without-smartmontools`.

Without Homebrew, download the app or the command from the [Releases page](https://github.com/Freddicus/mac-usb-smart/releases). The release notes have copy-and-paste install steps. On macOS 12 to 14 that's the easier way, because Homebrew no longer fully supports them.

**On macOS 12 to 14,** nobody has told us yet how reading a real drive goes. All the tests pass on macOS 12.6 in a virtual machine, but that can't show how macOS hands over a USB adapter. If you try it, please [tell us how it went](https://github.com/Freddicus/mac-usb-smart/issues/new?template=hardware-report.yml).

To build it yourself instead, you need Xcode 16 or later:

```sh
git clone https://github.com/Freddicus/mac-usb-smart.git
cd mac-usb-smart
swift build -c release          # the command is .build/release/macsmart
swift Scripts/build-app.swift   # .build/app/macsmart.app; needs a Developer ID certificate to sign with
```

## Use

```sh
macsmart list                    # drives, flash drives and memory cards
sudo macsmart read               # the only adapter connected
sudo macsmart read <USB serial>  # or --location 0x00200000
sudo macsmart read --details     # every attribute and statistic
sudo macsmart read --json        # for scripts
sudo macsmart read --dump ~/m4   # also save the raw pages
macsmart show ~/m4               # report from saved pages, no root
sudo macsmart selftest           # have the drive test itself (--extended for the full test)
sudo macsmart check disk4        # read a whole flash drive, card or drive once
sudo macsmart rescue disk4 --copy card.img --to ~/Rescued   # get files off one that macOS can't open
```

**What happens to your volumes:** `read` and `selftest` unmount the drive's volumes first, the same polite unmount Finder's Eject does. While the tool runs, the drive is gone from macOS. Afterwards, the tool waits for the volumes to come back and mounts any that macOS didn't. Use `--no-unmount` to refuse instead. Ctrl-C, or closing the terminal, at any point still puts the volumes back.

**AppleRAID sets:** when one member drive disappears from a live set, AppleRAID marks it Failed and the set goes offline until every drive is replugged. With `--allow-raid-member`, `read` also holds the set's other drives during the read (it captures them but sends them nothing). It then releases all of them together, so the set comes back whole: a software replug of every drive.

**Privacy settings:** macOS decides per app whether it may use removable volumes, and that goes for `sudo` too. If your terminal may not, macsmart says so before it touches anything, and exits with 77.

`read` and `selftest` refuse when:
- a volume on the drive is in use, so it can't be unmounted (it never forces an unmount);
- the drive is in an AppleRAID set, unless you pass `--allow-raid-member`;
- the serial matches more than one adapter (use `--location`);
- the USB device you name isn't a storage adapter.

**Self-tests:** `selftest` starts the drive's own short test, waits for it, and prints the same report as `read`. It takes the same options.
- The short test takes a minute or two. `--extended` reads the whole drive, which can take hours on a large hard drive. The drive's own estimate is shown at the start.
- The volumes stay unmounted until the test ends. macsmart has to keep the adapter, because giving it back resets it, and that may stop the test.
- Ctrl-C stops the test and puts the volumes back.
- A self-test doesn't change your files. The drive adds the result to its own log, which `read` shows as "Last self-test".
- **Exit codes** are the same as for `read`: a failed test gives 3 (watch), and a test that couldn't finish gives 1.

**Docks with several drives:** only the first drive an adapter offers is read. The report says so when there are others.

**Exit codes:** 0 healthy, 3 watch, 4 failing, 5 unknown, 1 error, 2 usage, 77 when macOS's privacy settings deny access to the drive. After `check`: 0 when all of it could be read, 4 when some of it couldn't, 5 when it didn't finish, 130 when you stopped it. After `rescue`: 0 when all that was found is fine, 4 when something is damaged or unreadable, 5 when it didn't finish, 1 when a file couldn't be written, 130 when you stopped it.

### Flash drives and memory cards

They have no standard way to report their health, so `read` and `selftest` say so and leave them alone. (Some fast sticks are really SSDs. `--anyway` asks for the data all the same.) What works on anything is reading all of it:

```
$ sudo macsmart check disk4
Example Flash Drive  64.2 GB flash drive  (disk4)

Read check:         PASSED, all of it could be read
Read:               64.2 GB in 6 min 52 s, 156 MB/s on average
```

- **It changes nothing.** `check` opens the disk read-only through macOS and sends no USB commands of its own. The volumes stay mounted, and you can keep using them, only slower.
- **It reports** areas that can't be read, spots that are much slower than the rest, and places that needed a second try. It stops early after 100 unreadable areas, or 10 minutes spent on them, because reading wears out a failing device further.
- **A pass is no promise.** Flash drives and cards often fail all at once, so keep a copy of anything that matters.
- **It doesn't detect fake capacity.** Some cards and sticks claim more room than they have, and their missing part may just read as empty. Finding out takes writing to the whole device, which macsmart never does.
- **It works on SATA drives too,** for example when an adapter won't pass on health data.
- **A card in the Mac's own SD slot** also shows its maker, age, speed class and lock switch in `list`. A USB card reader doesn't pass those on.
- **How it tells them apart:** a device that says its medium is removable is a flash drive, or a card if the device is a reader. If macsmart gets it wrong, `--anyway` still reads the health data.

### Rescue files from a card that won't open

macOS says that a card or flash drive isn't readable and offers to initialize it, which would erase it. Choose Ignore: the files are often still there. `rescue`, or **Rescue Files…** in the app, looks for them:

```sh
sudo macsmart rescue disk4 --copy card.img --to ~/Rescued   # copy it first, then save what is found
sudo macsmart rescue disk4 --to ~/Rescued                   # without a copy
macsmart rescue card.img                                    # list what is on a copy; no root
```

- **It writes nothing to the card or drive.** A small process running as root answers one question, "what is at this place?". Everything that makes sense of the answers runs as you, so a scrambled or hostile card is never interpreted as root, and the files belong to you. `--copy` and `--to` must be on another disk, and macsmart checks that.
- **Copy it first if you have the room.** A copy reads each place once, leaves places that can't be read for last, and can be gone on with after the device disappears or you stop: run the same command again. Without a copy, you see files sooner, but a failing device may stop working halfway.
- **If it keeps dropping out,** macsmart skips more of that area each time, reads the rest from the other end, and tells you when to save what it has instead of replugging once more. It leaves the places where it dropped out alone, unless you ask for them with `--try-again`, or **Try Those Places Again** in the app.
- **You can bring your own image.** Any raw one will do (`.img`, `.dd`, `.raw`, and a `.dmg` that isn't compressed), and it takes no root and no device. For compressed, encrypted and forensic images, and those of virtual machines, macsmart says how to make a raw one.
- **What it finds:** files in FAT and exFAT, also when their table of contents is gone, deleted files whose place is still intact, and recordings from security cameras that use a format of their own (one kind, so far). It then looks for photos, videos, documents and archives by their content. Without a copy, that last step needs `--by-content`, because it reads the whole device.
- **It says what is whole.** Only a file that was read in full and is in order from its start to its end is called complete. The others are damaged, incomplete, or not checked when macsmart has no test for that kind of file. Damaged and incomplete ones are saved in a folder of their own.
- **What it can't do:** open encrypted volumes, or put together a file that was stored in pieces when the table of contents is gone. It doesn't repair the card.
- **Afterwards, don't trust the device.** If it dropped out or had places that couldn't be read, stop using it.

## The Mac app

The app lists every drive in a USB adapter, every flash drive and every memory card, says what its readings mean in plain words, and has buttons for the read, the self-tests, the read check and the rescue. It has its own copy of the command inside.

<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/testing-dark.png"><img src="App/Screenshots/testing-light.png" alt="A drive testing itself: the steps, 40% done, and a Stop Test button" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/failing-dark.png"><img src="App/Screenshots/failing-light.png" alt="A failing drive: Copy your data off this drive now, with a button that opens it in Finder" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/stick-dark.png"><img src="App/Screenshots/stick-light.png" alt="A flash drive: it doesn't report its health, but macsmart can check that all of it can be read" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/checking-dark.png"><img src="App/Screenshots/checking-light.png" alt="A flash drive being checked: 38% read, and no unreadable areas so far" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/offer-dark.png"><img src="App/Screenshots/offer-light.png" alt="A memory card that macOS hasn't opened, with a Rescue Files button" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/gallery-dark.png"><img src="App/Screenshots/gallery-light.png" alt="A rescue: pictures of the photos that were found, and whether each one is complete, damaged or deleted" width="49%"></picture>

- **It needs your permission twice, the first time.** Reading a drive needs root, so the app comes with a small helper, and macOS asks you to turn it on in System Settings, under Login Items & Extensions. macOS then asks whether macsmart may use files on a removable volume, because that is what it takes a drive in a USB adapter for.
- **The helper has no drive code of its own.** It runs the same `macsmart` command that ships in the app, for exactly five things: a read, a short self-test, an extended one, a read check, and handing out a device's bytes for a rescue. What those bytes mean is worked out in the app, not as root. It only listens to this app, which macOS checks by its signature, and it quits when it has nothing to do.
- **It keeps your reports,** in `~/Library/Application Support/macsmart/Reports` unless you choose another folder in Settings, so it knows a drive again when you plug it back in, in any adapter. (A drive without partitions or a mounted volume has to be read again first.) Each one is a folder that `macsmart show` can read too. macsmart doesn't send them anywhere. Settings (Command-comma) can also clear them, which moves them to the Trash.
- **Attribute names** come from smartmontools here too, if you have it: `brew install smartmontools`. In Settings you can choose another `drivedb.h`, or generic names only.
- **Drives with a mounted volume** can be opened in Finder from the toolbar, the Drive menu, or by right-clicking them in the sidebar.
- **What isn't mounted can be mounted** with one click, if macOS knows its file system. It is a normal mount, as in Disk Utility, so macOS may write to the drive. This is the only thing in macsmart that can lead to that, and it only happens when you click **Mount**. If macOS refuses, or doesn't know the file system, the rescue is the next step.
- **A rescue shows what it found** as pictures or as a list, with a preview when you double-click one, and you choose what to save. It keeps its copy until you throw it away: when you close the rescue it asks, and Settings lists the copies. **File > Rescue Files from a Disk Image…** opens a copy, or any other raw image of a disk. You can also drop one on the window. Several rescues can be open at once, but only one of them reads a device at a time. **Start Over…** on a card's page begins a new one, and keeps or closes the one that is open.
- **It tells you when a check, self-test or rescue is over,** with a notification, if you're in another app by then. macOS asks for your permission the first time. Settings can turn it off.
- **The command has no settings.** Under `sudo` it would find root's instead of yours. Its flags do the same: `--drivedb`, `--no-drivedb` and `--dump`.
- **To remove it,** use `brew uninstall --cask macsmart-app`, which also turns the helper off. Without Homebrew, turn the helper off in Settings, or run `/Applications/macsmart.app/Contents/MacOS/macsmartApp --remove-helper` before you throw the app away.

## Why a Mac needs this

On Linux, `smartctl` sends ATA commands through the kernel's SCSI layer, which hands them on to the adapter. On macOS, the USB storage drivers have no pass-through path, so nothing above them can reach the drive. macsmart steps around those drivers. It borrows the whole USB device for a few seconds and speaks the adapter's protocol itself.

```mermaid
flowchart TB
    subgraph normal["Normal macOS stack (no SMART)"]
        direction TB
        fs["APFS / HFS+ volume"] --> media["IOMedia (disk9)"]
        media --> scsi["Apple SCSI disk driver"]
        scsi --> ms["Apple USB mass-storage driver<br/>(Bulk-Only or UAS)"]
        ms --> usb1["USB adapter"]
        smartctl["smartctl"] -. "no ATA pass-through" .-> scsi
    end
    subgraph ours["macsmart (while it runs)"]
        direction TB
        tool["macsmart (root)"] --> cap["IOUSBHostDevice<br/>with deviceCapture"]
        cap --> usb2["USB adapter"]
        usb2 --> bridge["USB-to-SATA bridge chip"]
        bridge -- "SAT: ATA PASS-THROUGH (16)" --> drive[("SATA drive")]
    end
```

Capturing needs only root; no entitlement or kernel extension is involved (see the `IOUSBHostObjectInitOptionsDeviceCapture` documentation in `IOUSBHost`).

## What one read does

```mermaid
sequenceDiagram
    autonumber
    participant U as macsmart
    participant M as macOS
    participant A as Adapter (bridge)
    participant D as Drive
    U->>M: safety checks (RAID), then unmount the drive's volumes
    U->>M: capture the USB device
    M-->>A: detach Apple's drivers
    U->>A: select UAS or Bulk-Only alternate setting
    U->>A: TEST UNIT READY
    U->>A: INQUIRY
    A-->>U: bridge name
    U->>A: ATA PASS-THROUGH: IDENTIFY DEVICE
    A->>D: IDENTIFY
    D-->>U: model, serial, firmware, capacity
    U->>A: ATA PASS-THROUGH: SMART RETURN STATUS
    D-->>U: passed / failing (in the sense data)
    U->>A: SMART READ DATA + THRESHOLDS
    U->>A: READ LOG EXT 0x04 (Device Statistics 1, 4, 7)
    U->>A: SMART READ LOG 0x06 (self-tests), or READ LOG EXT 0x07
    U->>M: release the device
    M-->>A: reset and re-attach Apple's drivers
    U->>M: wait for the volumes (by UUID), mount any still unmounted
    Note over U: build the report, assess it, print
```

## Transports

`--transport auto` (the default) uses UAS when the adapter offers a UAS alternate setting with all four pipes. Otherwise it uses Bulk-Only.

```mermaid
flowchart LR
    start(["captured"]) --> q{"UAS alt setting<br/>with 4 pipes?"}
    q -- no --> bot["Bulk-Only"]
    q -- yes --> ss{"SuperSpeed<br/>companion with<br/>MaxStreams > 0?"}
    ss -- yes --> streams["UAS with USB 3 streams"]
    ss -- no --> u2["UAS, USB 2 style"]
    streams -. "setup fails" .-> bot
    u2 -. "setup fails" .-> bot
```

**Bulk-Only** (`BOTTransport.swift`): a 31-byte CBW out, the data in, then a 13-byte CSW in.
- Proven on a Realtek USB3 card reader (`0bda:0306`).
- The Insignia adapters accept CBWs but never answer over Bulk-Only once macOS's UAS driver has used them. They need UAS.

**UAS** (`UASTransport.swift`): one command at a time.
- **SuperSpeed:** USB 3 bulk streams, with tag = stream ID. Before sending the Command IU, the tool queues the status read and the data-in read on stream `<tag>`, as Linux does:

  ```mermaid
  sequenceDiagram
      participant H as macsmart
      participant C as Command pipe
      participant S as Status pipe (stream tag)
      participant I as Data-in pipe (stream tag)
      H->>S: queue read (112 bytes)
      H->>I: queue read (512 bytes)
      H->>C: Command IU (tag, CDB)
      I-->>H: data (IDENTIFY, SMART page, ...)
      S-->>H: Sense IU (SCSI status + sense data)
  ```
- **USB 2:** no streams. The flow is Command IU, then READ READY on the status pipe, then the data-in read, then the Sense IU (as in SeaBIOS).
- **Sense data** arrives in the Sense IU, so no REQUEST SENSE is needed.
- **Recovery:** after a timeout, the transport refuses further commands. Releasing the device resets it.

## Read-only by construction

- No transport has a data-out path. UAS never opens its data-out pipe, and a WRITE READY from the device is a protocol error.
- Every command must pass `ReadOnlyPolicy.check` before it is sent. Allowed: TEST UNIT READY, INQUIRY, REQUEST SENSE, and ATA PASS-THROUGH (16) carrying IDENTIFY DEVICE, SMART READ DATA, SMART READ THRESHOLDS, SMART READ LOG (the self-test log only), SMART RETURN STATUS or READ LOG EXT, with data-in or no data.
- `selftest` may send three more: start a short test, start an extended test, and stop the test. They're compared byte for byte, because their neighbours run other kinds of test. `read` can't send them.
- The tests check that writes, SECURITY ERASE, every other SMART self-test or off-line command, PIO-out and malformed CDBs are refused.

## The report

The verdict comes from the drive's own check, the attribute thresholds, and a few attributes whose meaning is the same across vendors.

```mermaid
flowchart TD
    a{"Drive's own check<br/>says failing?"} -- yes --> F["FAILING"]
    a -- no --> g{"IDENTIFY or SMART page<br/>incomplete or bad checksum?"}
    g -- yes --> X["UNKNOWN"]
    g -- no --> p{"A pre-failure attribute<br/>at its threshold now?"}
    p -- yes --> F
    p -- no --> b{"Reallocated / pending / uncorrectable > 0,<br/>a failed self-test,<br/>pre-failure threshold hit in the past,<br/>age attribute at threshold now,<br/>or ≥ 100% life used?"}
    b -- yes --> W["WATCH"]
    b -- no --> t{"Thresholds page<br/>incomplete or bad checksum?"}
    t -- yes --> X
    t -- no --> c{"Clear self-check, or attributes<br/>with their thresholds?"}
    c -- yes --> H["HEALTHY"]
    c -- no --> X
```

- **Notes** don't change the verdict. They cover:
  - CRC errors (usually a cable or adapter problem);
  - SSD program/erase failures;
  - ≥ 80% life used;
  - temperature attributes past their limit (the drive ran hot, which isn't a failure);
  - age attributes that once hit their threshold.
- **Garbled thresholds** are never used. What the attributes warn about still counts.
- **Self-tests:** a failure counts until a later test covers it. An extended pass clears any failure, and a short pass clears only a short one.
- **Two self-test logs:** the standard one is used if it's sound and has entries, otherwise the extended one. Some drives only keep one of them properly.
- **An entry with no type and no result** is shown as just that, not as a passed test. The Transcend SSD220S loses those details after a few power cycles.
- **Self-test hours** are logged in 16 bits, so they start again after 65,535. The report shows the latest time that fits, marked "or earlier".
- **Life used** is the larger of the standard Device Statistics value and, on Crucial/Micron SSDs only (except the old Crucial M225), attribute 202.
- **Data written and read** come only from Device Statistics. Vendor attributes (241/242) use units that vary by model.
- **Checks follow the names.** A count like "reallocated sectors" is only checked when the attribute's name says that's what the ID means for this drive.

## Attribute names (optional smartmontools)

SMART attribute IDs mean different things on different drives. When smartmontools is installed, macsmart reads its drive database (`drivedb.h`) at runtime. It then shows the same names and raw-value formats as `smartctl`. For example, on a Crucial m4, 181 is `Non4k_Aligned_Access`, shown as three counters (`2476 1404 1072`). Without the database it would be one big number.

| | With smartmontools | Without |
|---|---|---|
| Attribute names | per drive model and firmware | built-in generic table |
| Raw values | smartctl's formats | smartctl's default formats for common IDs, otherwise one number |
| Verdict and exit code | same | same, except on SSDs that reuse an ID (below) |

- **SSDs that reuse an ID:** a few models store something else in 197 or 198 (some OCZ SSDs count host reads in 198). Only the database can tell, so without it they can get a false WATCH. The warning says the meaning is uncertain. It isn't hidden, because on most drives it means bad sectors.
- **Where it looks:** `drivedb.h` under `share/smartmontools` in `/opt/homebrew`, `/usr/local` or `/opt/local`. Local additions in `etc/smart_drivedb.h` are read first, as smartctl does.
- **`--drivedb FILE`** uses a specific file. It's an error if that file can't be read.
- **`--no-drivedb`** forces the generic names.
- **`--details` and `--json`** say which source was used (`attributeNames` in JSON).
- **Missing or unreadable database:** macsmart notes it and carries on with generic names. It never fails because smartmontools is absent.
- **Why it's loaded at runtime instead of bundled:** `drivedb.h` is GPL. This also means `update-smart-drivedb` keeps it current.

## Code layout

```mermaid
flowchart TB
    subgraph cli["macsmart (executable: IOKit, IOUSBHost)"]
        main["main.swift<br/>CLI: list, read, show"]
        selft["SelfTestCommand.swift<br/>selftest: start, follow, stop"]
        chk["CheckCommand.swift<br/>check: read it all through macOS"]
        resc["RescueCommand.swift<br/>rescue: get files off a device or a copy"]
        srv["ServeCommand.swift<br/>serve: a device's bytes, as root"]
        vol["Volumes.swift<br/>unmount / remount<br/>(Disk Arbitration)"]
        cap["CapturedAdapter.swift<br/>capture, interface, release"]
        botT["BOTTransport.swift"]
        uasT["UASTransport.swift"]
    end
    subgraph devices["MacSmartDevices (IOKit lookups, no root)"]
        reg["Registry.swift<br/>find adapters, disks, safety"]
        dbl["DriveDBLoader.swift<br/>find and load drivedb.h"]
    end
    subgraph rescue["MacSmartRescue (pure Swift, unit tested)"]
        src["ByteSource.swift, Serve.swift<br/>bytes, from anywhere"]
        cpy["Copier.swift, DeviceCopy.swift<br/>copying in the gentlest order"]
        fnd["FAT, ExFAT, Camera, FileCheck<br/>find files, and see if they are whole"]
        sav["Rescue.swift, Saver.swift<br/>the search, and saving"]
    end
    subgraph core["MacSmartCore (pure Swift, unit tested)"]
        cmds["Commands.swift<br/>CDBs + ReadOnlyPolicy"]
        botC["BOT.swift<br/>CBW / CSW"]
        uasC["UAS.swift<br/>IUs"]
        desc["Descriptors.swift<br/>endpoints, pipes, streams"]
        pars["Parsers.swift<br/>INQUIRY, IDENTIFY, SMART,<br/>statistics, sense"]
        rep["Report.swift<br/>report, assessment, rendering"]
        dump["Dump.swift<br/>save --dump pages"]
        stest["SelfTest.swift<br/>self-test log, following a test"]
        vres["VolumeRestore.swift<br/>when a volume is back"]
        rchk["ReadCheck.swift<br/>the read check and its report"]
        kind["DeviceKind.swift<br/>drive, flash drive or card"]
        names["AttributeNames.swift"]
    end
    main --> reg & dbl & cap & rep & vol
    dbl --> names
    cap --> desc
    botT --> cap & botC & cmds
    uasT --> cap & uasC & cmds
    main --> botT & uasT & dump
    vol --> vres
    main --> selft --> stest
    main --> chk --> rchk
    main --> resc -->|"starts, then gives up root"| srv --> src
    resc --> cpy --> src
    resc --> sav --> fnd --> src
    reg --> kind
    rep --> stest
    rep --> pars & names
```

- `MacSmartCore` never touches hardware. Everything in it is tested with `swift test`, including fixtures read from real drives (`Tests/MacSmartCoreTests/Fixtures`).
- `macsmart show DIR` renders a report from a `--dump` folder. Use it to work on the report without root or hardware.
- The Mac app is a package of its own in `App`, because it needs a newer macOS than the command:

```mermaid
flowchart LR
    app["macsmartApp<br/>the window"] -->|"request, over XPC"| helper["macsmartHelper<br/>root, started by launchd"]
    helper -->|"runs, with fixed arguments"| cli["macsmart<br/>the command, bundled"]
    cli -->|"JSON, raw pages, progress"| helper
    helper --> app
    app --- ac["AppCore<br/>wording, saved reports, requests;<br/>unit tested"]
    helper --- ac
    app --- mr["MacSmartRescue<br/>finds the files, as the user"]
    mr -->|"asks for bytes, over a socket"| cli
```

## Hardware results

**Tried it on something else?** Please [tell us how it went](https://github.com/Freddicus/mac-usb-smart/issues/new?template=hardware-report.yml), good or bad. Results from other people link to their report; we haven't checked those ourselves.

| Date | Adapter | Drive | Transport | Result |
|---|---|---|---|---|
| 2026-12-22 | Insignia NS-PACS2B25(-C) `6655:a578` | Crucial m4 256 GB | UAS, USB 3 streams | Everything read; matches `smartctl` on Linux |
| 2026-12-22 | Insignia NS-PACS2B25(-C) `6655:a578` | Transcend SSD220S 480 GB | UAS, USB 3 streams | Everything read; matches `smartctl` on Linux |
| 2026-12-22 | JMicron JMS578 `152d:0578`, firmware 2.09 | Transcend SSD220S 480 GB | UAS, USB 3 streams | Attributes, thresholds and statistics read. macOS itself drives this adapter with Bulk-Only, but it also offers UAS. Its SMART RETURN STATUS reply has empty ATA registers, so the drive's own check shows "not reported" and the verdict comes from the attributes, as `smartctl` does. Its USB serial is the shared placeholder `0123456789ABCDEF`, so use `--location`. |
| 2026-12-22 | Insignia + JMicron, as an AppleRAID span | Each drive in turn, with the other held | UAS, USB 3 streams | Set back online and remounted with no replug |
| 2026-12-22 | Both Insignia adapters, as an AppleRAID span | Each drive in turn, with the other held | UAS, USB 3 streams | Auto unmount, read, and the set back online and remounted with no replug |
| 2026-12-22 | Insignia NS-PACS2B25(-C) `6655:a578` | Crucial m4 256 GB | UAS, USB 3 streams | Self-test log read; its entries match `smartctl`, plus an extended test that finished later |
| 2026-12-22 | Both Insignia adapters, as an AppleRAID span | Transcend SSD220S 480 GB, with the other held | UAS, USB 3 streams | `selftest` ran the short test to the end and it passed, with progress in steps of 10%. In a second run, Ctrl-C at 50% stopped it. Both times the set came back online and remounted with no replug. |
| 2026-12-22 | Both Insignia adapters, as an AppleRAID span | Crucial m4 256 GB, with the other held | UAS, USB 3 streams | `selftest --extended` ran to the end and it passed. The set came back online and remounted with no replug. |
| 2026-12-23 | Both Insignia adapters, as an AppleRAID span | Each drive in turn, with the other held | UAS, USB 3 streams | Read through the Mac app and its helper, after macOS asked for access to removable volumes. The Transcend also passed a short self-test started from the app, and another self-test was stopped with the Stop button. The set came back online and remounted each time, with no replug. |
| 2026-12-23 | the SD card slot of a MacBook Pro (M5 Pro) | SanDisk SDXC card, 63.9 GB, lock switch on | none; read through macOS | A check from the Mac app read all of it in 12 min 7 s, 88 MB/s on average, with no errors, and its volume was mounted afterwards. |
| 2026-12-23 | SanDisk 3.2Gen1 `0781:5595` | (flash drive, 123 GB) | none; read through macOS | A check from the Mac app (1.4.0, from Homebrew) read all of it in 16 min 16 s, 126 MB/s on average, with no errors, and its volume stayed mounted. |
| 2026-12-23 | Samsung Flash Drive FIT `090c:1000` | (flash drive, 64.2 GB) | none; read through macOS | `check` read all of it in 4 min 59 s, 215 MB/s on average, with no errors, and its volume stayed mounted. Started from the Mac app, a check ran and was stopped with the Stop button. |
| 2026-12-24 | the SD card slot of a MacBook Pro (M5 Pro) | no-name SDHC card from a security camera, claims 31.4 GB, lock switch on | none; read through macOS | `rescue`, straight from the card, saved 51 clips, all complete and byte for byte the same as from an earlier image of the card. Its index lists 8 more with nothing in their place, and all data ends at about 8 GB, so it probably holds less than it claims. |
| 2026-12-24 | Corsair Flash Voyager `090c:1000` | (flash drive, 4.0 GB, failing) | none; read through macOS | `rescue --copy` got 92.7% of it. The stick dropped out at five places, four of them between 91% and 93%, and each time the copy went on after a replug. 1,262 files were saved from that copy, 1,026 of them complete. Since then, macsmart skips such an area faster. |
| 2026-12-21 | Realtek card reader `0bda:0306` | (no SATA) | Bulk-Only | TEST UNIT READY and INQUIRY work |
| 2026-12-21 | Insignia, as above | Crucial m4 | Bulk-Only | No answers; the adapter needs UAS once macOS has used it |

Not yet tested: other bridge chips (ASMedia, VIA, Realtek SATA, other JMicron models), the USB 2 UAS path (adapter behind a USB 2 hub), spinning drives, and any real drive on a macOS older than the maintainer's (27).

## Prior art

[USBSmart](https://github.com/JoeMatt/usbsmart) takes a different route. It's a DriverKit extension that replaces Apple's SCSI disk driver for listed USB IDs and sends ATA PASS-THROUGH through Apple's `UserSendCDB`.
- **What it's good at:** the disk stays mounted, no root is needed, and it works through Apple's own UAS driver (verified on one Seagate UAS bridge).
- **What it costs:** installing and approving a system extension. Its driver also matches exact USB IDs, so a new adapter needs a catalog entry and a rebuild.

macsmart needs only `sudo` and nothing installed. The price is that the drive is briefly taken away from macOS.

**References:**
- UAS: the INCITS 471 spec; Linux `drivers/usb/storage/uas.c`, `uas-detect.h` and `include/linux/usb/uas.h`; SeaBIOS `src/hw/usb-uas.c`.
- SAT and ATA: T10 SAT-3 (ATA PASS-THROUGH) and T13 ACS-3 (IDENTIFY, SMART, Device Statistics).

## Known gaps

- Flash drives and memory cards: no health data, and no test for fake capacity (see [above](#flash-drives-and-memory-cards)).
- Rescue: FAT, exFAT and one camera format. NTFS, APFS, HFS+ and ext4 are only named, and searched by content. No encrypted volumes.
- Self-tests: only the short and extended ones, and the volumes stay unmounted while they run.
- Standard SAT only. Bridges that need vendor commands, or only support ATA PASS-THROUGH (12), report that IDENTIFY failed.
- No UAS task-management recovery. A timeout ends the session.
- AppleRAID sets: holding every member brings the set back without a replug (verified on a two-drive span). If a member is on something other than a USB adapter, `read` refuses.

## Roadmap

Ideas, roughly in order. Nothing here writes to a drive; that stays a hard rule.

- **Error log.** A read-only log page, so it fits the rules.
- **More bridges.** ASMedia, JMicron and Realtek SATA bridges, and the USB 2 (Bulk-Only) path, need testing on real hardware. Results go in the table above.
- **Rescue from Linux file systems.** Files with their names and folders from ext4 first, which most Linux computers and many Raspberry Pi cards use, and maybe Btrfs and XFS later. As with FAT and exFAT, macsmart would read them itself: the tools that Homebrew has for this are GPL, need Linux, or can write.
- **NVMe in USB enclosures.** Realtek RTL9210 and JMicron JMS583 bridges pass NVMe health data through vendor commands. It's a bigger piece of work.
- **Watching.** A `launchd` job that checks drives on a schedule and notifies when a verdict gets worse.

## License

MIT. See [LICENSE](LICENSE). Copyright Freddicus Game Studios, LLC.
