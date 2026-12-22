# usb-smart

A Swift command-line tool for macOS. It reads SMART health data from SATA drives in USB adapters by capturing the USB device and speaking UAS or Bulk-Only to it directly. The README covers the design, with diagrams; read it first.

## Build, test, run

```sh
swift build -c release        # binary: .build/release/usb-smart
swift test                    # Swift Testing; all of USBSmartCore, including real-drive fixtures
.build/release/usb-smart list
.build/release/usb-smart show Tests/USBSmartCoreTests/Fixtures/crucial-m4 [--details | --json]
```

- **`read` needs root, and Claude can't run sudo.** Ask the user to run it, typing `! <command>` so the output lands in the conversation. Give the exact command, including `cd ~/git-projects/usb-smart &&`.
- **Use `show` to work on the report without hardware.** It renders a report from any `--dump` folder or fixture folder.
- **To check Mermaid diagrams,** parse them with the `mermaid` npm package under jsdom, in a scratch directory. Don't add Node tooling to the repo.

## Rules

- **Read-only, always.** The tool exists to inspect drives that may hold the only copy of someone's data.
  - Never add a data-out path, or a command that writes, erases, changes settings or starts self-tests, without the user explicitly asking.
  - Every CDB goes through `ReadOnlyPolicy.check` (`Sources/USBSmartCore/Commands.swift`). A new command needs a policy entry and a refusal test for its dangerous neighbours.
  - UAS never opens the data-out pipe.
- **Swift only** for anything that stays in the repo. No Python, not even for scripts. Throwaway helpers outside the repo can be anything.
- **Keep `USBSmartCore` pure.** No IOKit and no hardware access, only bytes in and values out. Anything new there gets tests. IOKit and IOUSBHost code lives in `Sources/usb-smart`.
- **Hardware findings go in the README's "Hardware results" table,** with the date, adapter USB ID, drive, transport and outcome. When a new drive works, add its `--dump` pages as a fixture with a test, like `RealDriveTests.swift`.
- **Don't commit or push unless asked.** Commit messages end with the `Co-Authored-By` line.
- **Run a code review on non-trivial changes before calling them done,** then verify the fixes build and pass the tests.

## Hardware gotchas (learned the hard way)

- **Capture resets the device on release** (`IOUSBHostDevice.destroy()`). macOS then re-attaches its drivers and remounts.
- **AppleRAID members:** capturing one can mark it Failed and take the set offline even when the volume is unmounted. A physical replug of both drives fixes it. `read` refuses RAID members unless `--allow-raid-member` is passed.
- **Adapters that macOS drove with UAS may ignore Bulk-Only afterwards** (the Insignia `6655:a578` does). That's why `auto` prefers UAS.
- **IOUSBHost reports stalls as `0xE0005000`** (`kUSBHostReturnPipeStalled`), not the older `0xE000404F`. `isStall` accepts both.
- **Streams have no built-in completion timeout.** `UASTransport` waits on a semaphore in short slices and checks for Ctrl-C. After a timeout or a pending stream read, the transport is "wedged" and refuses further commands.
- **The host controller may support fewer streams than the descriptor advertises.** The streams are opened up front, and only the IDs that worked are used.
- **SMART RETURN STATUS answers in the sense data** (CK_COND). Over UAS the sense data comes with the Sense IU; over Bulk-Only it needs a REQUEST SENSE.

## Test rig (maintainer's)

- **Two Insignia NS-PACS2B25(-C) adapters** (`6655:a578`, UAS + Bulk-Only):
  - USB serial `ADAPTERSERIAL001`: Crucial m4 256 GB.
  - USB serial `ADAPTERSERIAL002`: Transcend SSD220S 480 GB.
- **Both drives form the AppleRAID span "Jam Pool".** Unmount it before `read`, and expect to replug afterwards.
- **A Realtek USB3 card reader** (`0bda:0306`) is the Bulk-Only control.
- **Reference `smartctl` output** from Linux is in `~/drive-inventory/smart-*.txt`.

## Before publishing

- Blank out the drive serials in `Tests/USBSmartCoreTests/Fixtures/*/identify.bin` and update the tests.
- Remove the test-rig section above.
- Pick a name distinct from JoeMatt/usbsmart.
- Choose a license.
