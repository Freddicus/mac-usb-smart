# How macsmart works

The technical side of [macsmart](../README.md): what it says to a drive, how it reaches a verdict, and how the code is laid out.

## Why a Mac needs this

On Linux, `smartctl` sends ATA commands through the kernel's SCSI layer, which hands them on to the adapter. Apple's USB storage drivers offer ordinary programs no such path, so `smartctl` can't reach the drive on its own. macsmart steps around those drivers. It borrows the whole USB device for a few seconds and speaks the adapter's protocol itself.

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

## What it can send to a drive

- No transport has a data-out path. UAS never opens its data-out pipe, and a WRITE READY from the device is a protocol error.
- Every command must pass `ReadOnlyPolicy.check` before it is sent. Allowed: TEST UNIT READY, INQUIRY, REQUEST SENSE, and ATA PASS-THROUGH (16) carrying IDENTIFY DEVICE, SMART READ DATA, SMART READ THRESHOLDS, SMART READ LOG (the self-test log only), SMART RETURN STATUS or READ LOG EXT, with data-in or no data.
- `selftest` may send three more: start a short test, start an extended test, and stop the test. They're compared byte for byte, because their neighbours run other kinds of test. `read` can't send them.
- The tests check that writes, SECURITY ERASE, every other SMART self-test or off-line command, PIO-out and malformed CDBs are refused.
- macOS may still write to a device when it mounts or unmounts it, as it always does. `read` and `selftest` need an unmount, and the app has buttons for both. `image` unmounts volumes that macOS could write to, and mounts them again. `check` and `rescue` leave that alone, except that a copy of a card in the app does it as `image` does, if a part of the card is mounted.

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
        img["ImageCommand.swift<br/>image: one file with every byte"]
        srv["ServeCommand.swift, OpenDisk.swift<br/>serve: a device's bytes, as root"]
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
        fnd["FAT, ExFAT, Ext, Camera, FileCheck<br/>find files, and see if they are whole"]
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
    main --> img --> srv
    img --> vol
    img --> cpy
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

## References

- UAS: the INCITS 471 spec; Linux `drivers/usb/storage/uas.c`, `uas-detect.h` and `include/linux/usb/uas.h`; SeaBIOS `src/hw/usb-uas.c`.
- SAT and ATA: T10 SAT-3 (ATA PASS-THROUGH) and T13 ACS-3 (IDENTIFY, SMART, Device Statistics).
