# usb-smart

Read SMART health data from a SATA drive in a USB adapter on macOS, which `smartctl` can't do: Apple's USB storage driver has no ATA pass-through.

**How it works:**
1. Captures the USB adapter away from macOS (needs root, no entitlement; see the `IOUSBHostObjectInitOptionsDeviceCapture` header docs).
2. Switches the adapter to Bulk-Only Transport.
3. Sends standard SAT ATA PASS-THROUGH(16) commands.
4. Hands the adapter back. macOS resets it and re-attaches its own drivers.

**Read-only by construction:**
- There's no data-out code path.
- Every command must pass `ReadOnlyPolicy.check`. Only these are allowed: INQUIRY, REQUEST SENSE, TEST UNIT READY, IDENTIFY DEVICE, SMART READ DATA, SMART READ THRESHOLDS, SMART RETURN STATUS and READ LOG EXT.

## Use

```sh
swift build -c release
.build/release/usb-smart list                       # adapters, USB serials, locations, disks
sudo .build/release/usb-smart read <USB serial>     # or: --location 0x00200000
sudo .build/release/usb-smart read <serial> --dump /tmp/m4 --verbose
```

`read` refuses in these cases:
- Anything on the drive is mounted.
- The drive is an AppleRAID member, unless you pass `--allow-raid-member`.
- The serial is ambiguous.

## Layout

- `Sources/USBSmartCore`: pure byte logic. It's unit tested (`swift test`).
  - Builds CDBs, CBW/CSW and UAS IUs, and enforces the allowlist.
  - Parses USB descriptors (UAS pipe usage, SuperSpeed streams), INQUIRY, IDENTIFY, SMART, the Device Statistics log and sense data.
- `Sources/usb-smart`: IOKit and IOUSBHost.
  - `Registry.swift`: discovery and safety checks.
  - `CapturedAdapter.swift`: capture, interface setup and release.
  - `BOTTransport.swift` and `UASTransport.swift`: the two transports.
  - `main.swift`: the CLI.
- `capture-test.swift`: the original standalone capture probe.

## Transports

`--transport auto` (the default) uses UAS when the adapter offers a UAS alternate setting with all four pipes. Otherwise it uses Bulk-Only.

**Bulk-Only** (`BOTTransport.swift`): the 31-byte CBW out, the data in, the 13-byte CSW in.
- Proven on a Realtek USB3 card reader (`0bda:0306`): TEST UNIT READY and INQUIRY both work.
- The Insignia adapters accept CBWs but never answer on Bulk-Only once macOS's UAS driver has used them, even after SET_CONFIGURATION. Use UAS for them.

**UAS** (`UASTransport.swift`): one command at a time.
- **SuperSpeed:** USB 3 bulk streams, with tag = stream ID (1...16). The status read and data-in read are posted on stream `<tag>` before the Command IU is sent, as Linux does.
- **USB 2:** no streams. Command IU, then READ READY, then data-in, then the Sense IU (the SeaBIOS flow).
- **Sense data** arrives in the Sense IU, so no REQUEST SENSE is needed.
- **Read-only:** the data-out pipe is never opened, and WRITE READY is a protocol error.
- **Timeouts:** after a timeout the transport refuses further commands, and releasing the device resets it. There's no task-management abort yet.

**References:**
- The UAS spec (INCITS 471).
- Linux `drivers/usb/storage/uas.c`, `uas-detect.h` and `include/linux/usb/uas.h`.
- SeaBIOS `src/hw/usb-uas.c`.

## Prior art

[USBSmart](https://github.com/JoeMatt/usbsmart) takes a different route. It's a DriverKit extension that replaces Apple's SCSI disk driver for listed USB IDs and sends ATA PASS-THROUGH through Apple's `UserSendCDB`.
- **What it's good at:** the disk stays mounted, no root is needed, and it works through Apple's own UAS driver (verified on one Seagate UAS bridge).
- **What it costs:** installing and approving a system extension, and the driver matches exact USB IDs, so `6655:a578` would need adding to its `bridges.json` and a rebuild, or a request to its maintainer.

This project needs only `sudo` and nothing installed, at the price of briefly taking the adapter away from macOS. No user-space UAS implementation for macOS turned up as of 2026-12-22.

## Hardware results

- **2026-12-22, Crucial m4 behind an Insignia NS-PACS2B25(-C), UAS with USB 3 streams.** Every step worked on the first run.
  - TEST UNIT READY, INQUIRY and IDENTIFY all worked, and the health check returned PASSED.
  - All 23 attributes and Device Statistics pages 1, 4 and 7 match the Pi's `smartctl` output.
  - The raw pages are kept as test fixtures (`Tests/USBSmartCoreTests/Fixtures/crucial-m4`).
- **2026-12-22, Transcend SSD220S through the other Insignia adapter.** It also matched the Pi, with all 29 attributes read. Its fixtures are in `Fixtures/transcend-ssd220s`.

## Hardware test plan

**Hardware:**
- Insignia NS-PACS2B25(-C) (`6655:a578`). Serial `ADAPTERSERIAL001` = Crucial m4, `ADAPTERSERIAL002` = Transcend SSD220S.
- Both drives are members of the "Jam Pool" AppleRAID span.
- The Pi's `smartctl` reference output is in `~/drive-inventory/smart-*.txt`.

**Steps:**
1. Run `diskutil unmount "/Volumes/Jam Pool"`. The set may stay assembled; that's OK, because the volume is unmounted. Afterwards the m4 may be marked Failed, and replugging both adapters fixes it.
2. Run:
   ```sh
   sudo .build/release/usb-smart read ADAPTERSERIAL001 --allow-raid-member --verbose --timeout 10 --dump <dir>
   ```
   The verbose output starts with the raw configuration descriptor and the parsed endpoints and streams.
3. Compare against `smart-crucial-m4-2026-12-21.txt`: model `M4-CT256M4SSD2`, firmware `0309`, Power_On_Hours about 78.5k, attribute 202 = 7.
4. Repeat for the Transcend.
5. Replug both adapters if Jam Pool is offline, then run `diskutil verifyVolume`.

**Milestone ladder:**
1. TEST UNIT READY gets a Sense IU back. This proves the UAS plumbing and streams work.
2. INQUIRY returns "Insignia NS-PACS2B25(-C)".
3. IDENTIFY returns the model string. This proves SAT works.
4. Attributes and device statistics match the Pi.

## Known gaps

- Attribute names are generic. Vendors reuse IDs (for example, the Transcend's 241/242 units). A later version could load smartctl's `drivedb.h`.
- No self-test log yet, and no way to start self-tests. Starting one is deliberately disallowed for now.
- Standard SAT only. Pre-SAT bridges (old JMicron, Cypress, etc.) report "may not support SAT".
- UAS has no task-management recovery. A timeout ends the session.
