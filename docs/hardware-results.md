# Hardware results

Everything we have tried [macsmart](../README.md) on. It's a short list, so take it as what works for us, not as a promise for your adapter. What we haven't tested yet is [in the README](../README.md#hardware-results).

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
| 2026-12-28 | the SD card slot of a MacBook Pro (M5 Pro) | Samsung SDXC card from a Raspberry Pi, 64.1 GB, lock switch on | none; read through macOS | **Linux Files…** and **Create Image…** in the Mac app both worked. |
| 2026-12-21 | Realtek card reader `0bda:0306` | (no SATA) | Bulk-Only | TEST UNIT READY and INQUIRY work |
| 2026-12-21 | Insignia, as above | Crucial m4 | Bulk-Only | No answers; the adapter needs UAS once macOS has used it |
