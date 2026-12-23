# Contributing

## Tell us what hardware works

This is the most useful thing you can do. We only have a few adapters, drives and Macs, so the [Hardware results](README.md#hardware-results) table depends on people trying their own.

1. Run `macsmart list`, then `sudo macsmart read`. Try `sudo macsmart selftest` too if you have a few minutes.
2. Fill in a [hardware report](https://github.com/Freddicus/mac-usb-smart/issues/new?template=hardware-report.yml), whether it worked or not.
3. We add it to the table with a link to your report. We can't check it ourselves, so the table says it was reported.

**Before you start:**
- `read` and `selftest` unmount the drive's volumes and mount them again afterwards. macsmart never writes to your files, but if the drive holds your only copy of something, back it up first.
- **Leave serial numbers out of anything you post.** `list`, `--details`, `--json` and the files from `--dump` all contain them. Please don't attach a `--dump` folder.

We're most curious about:
- older Macs, especially Intel ones (macsmart needs macOS 15 or later for now);
- adapters with ASMedia, VIA or Realtek chips;
- spinning drives;
- adapters behind a USB 2 port or hub.

## Bugs and ideas

[Open an issue](https://github.com/Freddicus/mac-usb-smart/issues/new/choose). For a bug, include the command, what it printed (without serial numbers), and your macOS and macsmart versions.

## Code

Pull requests are welcome. For anything big, open an issue first.

- **macsmart only reads.** A change that writes to a drive, erases it or changes its settings won't be accepted. The only commands beyond reading are the ones `selftest` uses to start and stop a drive's own test.
- **Swift only,** and nothing copied from smartmontools, because its license (GPL) doesn't fit this project's (MIT).
- **Run `swift test`,** and add tests for anything new in `MacSmartCore`. CI builds with Xcode 16.4, which rejects some long expressions that newer versions accept.
