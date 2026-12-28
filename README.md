<p align="center">
  <a href="https://freddicusgames.com"><img src="docs/images/freddicus-game-studios.png" alt="Freddicus Game Studios: a grinning, bearded man with orange glasses and a colander for a hat" width="180"></a>
</p>

# macsmart

**A free Mac app and command from [Freddicus Game Studios](https://freddicusgames.com), for drives, flash drives and memory cards you're worried about.**

We think getting your own files back should never cost you money when it takes no extra hardware. So this is free: no trial, no account, no ads, nothing sent anywhere, and the source is right here.

We make games. We built macsmart because we needed it: first to see how the SSDs in our USB adapters were doing, then when a flash drive started dying, and again when the Mac wouldn't open a security camera's memory card. It did those jobs for us, and maybe it can do one for you.

| What you have | What macsmart does |
|---|---|
| A flash drive or card that macOS won't open | Looks for the files on it, tells you which ones are whole, and saves the ones you choose. [More](#rescue-files-from-a-card-that-wont-open) |
| A Raspberry Pi card, or another one from Linux | Shows the folders on it that macOS can't read, and saves what you choose. [More](#linux-cards) |
| A flash drive or card you aren't sure about | Reads all of it once, and tells you if any part can't be read. [More](#flash-drives-and-memory-cards) |
| A card or drive that still works | Makes an image of it, for the day it doesn't. [More](#make-an-image-while-it-works) |
| A SATA drive in a USB adapter | Reads the drive's own health data (SMART) and says what it means. [More](#drive-health) |

<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/healthy-dark.png"><img src="App/Screenshots/healthy-light.png" alt="The macsmart app: a healthy 256 GB SSD, with its age, data written and share of write life used" width="100%"></picture>

## Before you count on it

- **It can't promise your files.** Some are gone, some come back damaged, and macsmart tells you which. If the device doesn't show up on your Mac at all, no software will help, ours included.
- **We've tested it on what we own:** two models of USB adapter, two SSDs, and a handful of flash drives and cards, all on macOS 27. [The whole list is below.](#hardware-results)
- **Drive health is for SATA drives.** NVMe drives in USB enclosures don't work yet.
- **It isn't the only tool for this,** and another one may suit you better. [We list the ones we know.](#other-tools)
- **It's the best we can do, not a guarantee.** As the [license](LICENSE) says, it comes without a warranty. The best rescue is still a backup.

## Install

```sh
brew install --cask freddicus/tap/macsmart-app    # the app, for macOS 13 or later
brew install freddicus/tap/macsmart               # the command, for macOS 12 or later
```

You can install either one or both. Both run on Apple silicon and Intel Macs, are signed by Freddicus Game Studios, LLC, and are notarized by Apple. With the command, Homebrew also installs smartmontools, for drive-specific attribute names (see [Attribute names](docs/how-it-works.md#attribute-names-optional-smartmontools)). To skip that, add `--without-smartmontools`.

Without Homebrew, download the app or the command from the [Releases page](https://github.com/Freddicus/mac-usb-smart/releases). The release notes have copy-and-paste install steps. On macOS 12 to 14 that's the easier way, because Homebrew no longer fully supports them.

**On macOS 12 to 14,** nobody has told us yet how reading a real drive goes. All the tests pass on macOS 12.6 in a virtual machine, but that can't show how macOS hands over a USB adapter. If you try it, please [tell us how it went](https://github.com/Freddicus/mac-usb-smart/issues/new?template=hardware-report.yml).

To build it yourself instead, you need Xcode 16 or later:

```sh
git clone https://github.com/Freddicus/mac-usb-smart.git
cd mac-usb-smart
swift build -c release          # the command is .build/release/macsmart
swift Scripts/build-app.swift   # .build/app/macsmart.app; needs a Developer ID certificate to sign with
```

## The Mac app

The app lists every drive in a USB adapter, every flash drive and every memory card, and says in plain words what it found. It has its own copy of the command inside, so you don't need both.

<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/testing-dark.png"><img src="App/Screenshots/testing-light.png" alt="A drive testing itself: the steps, 40% done, and a Stop Test button" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/failing-dark.png"><img src="App/Screenshots/failing-light.png" alt="A failing drive: Copy your data off this drive now, with a button that opens it in Finder" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/stick-dark.png"><img src="App/Screenshots/stick-light.png" alt="A flash drive that hasn't been checked yet, with a button to check it, and below it what else can be done" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/checking-dark.png"><img src="App/Screenshots/checking-light.png" alt="A flash drive being checked: 38% read, and no unreadable areas so far" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/offer-dark.png"><img src="App/Screenshots/offer-light.png" alt="A memory card that macOS hasn't opened, with a Rescue Files button" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/gallery-dark.png"><img src="App/Screenshots/gallery-light.png" alt="A rescue: pictures of the photos that were found, and whether each one is complete, damaged or deleted" width="49%"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="App/Screenshots/folders-dark.png"><img src="App/Screenshots/folders-light.png" alt="The home folder on a Raspberry Pi card, with its folders, files, dates and sizes" width="49%"></picture>

- **It needs your permission twice, the first time.** Reading a drive needs root, so the app comes with a small helper, and macOS asks you to turn it on in System Settings, under Login Items & Extensions. macOS then asks whether macsmart may use files on a removable volume, because that is what it takes a drive in a USB adapter for.
- **The helper has no drive code of its own.** It runs the same `macsmart` command that ships in the app, for exactly five things: a read, a short self-test, an extended one, a read check, and handing out a device's bytes for a rescue or an image. What those bytes mean is worked out in the app, not as root. It only listens to this app, which macOS checks by its signature, and it quits when it has nothing to do.
- **It keeps your reports,** in `~/Library/Application Support/macsmart/Reports` unless you choose another folder in Settings, so it knows a drive again when you plug it back in, in any adapter. (A drive without partitions or a mounted volume has to be read again first.) Each one is a folder that `macsmart show` can read too. macsmart doesn't send them anywhere. Settings (Command-comma) can also clear them, which moves them to the Trash.
- **Attribute names** come from smartmontools here too, if you have it: `brew install smartmontools`. In Settings you can choose another `drivedb.h`, or generic names only.
- **Drives with a mounted volume** can be opened in Finder from the toolbar, the Drive menu, or by right-clicking them in the sidebar.
- **Mount and Unmount** do the same as in Disk Utility. Unmounting takes a device's volumes away from Finder so that you can unplug it, and never by force: if a file on it is still open, everything stays mounted. Mounting is offered for what macOS knows but hasn't mounted. After that, macOS may write to the device, so if it may be failing, rescue its files first. Neither happens unless you click. Unmount isn't offered for RAID sets and docks with several drives, where Mount might not bring everything back.
- **A rescue shows what it found** as pictures or as a list, with a preview when you double-click one, and you choose what to save. It keeps its copy until you throw it away: when you close the rescue it asks, and Settings lists the copies. **File > Rescue Files from a Disk Image…** opens a copy, or any other raw image of a disk. You can also drop one on the window. Several rescues can be open at once, but only one of them reads a device at a time. **Start Over…** on a card's page begins a new one, and keeps or closes the one that is open.
- **It tells you when a check, self-test or rescue is over,** with a notification, if you're in another app by then. macOS asks for your permission the first time. Settings can turn it off.
- **The command has no settings.** Under `sudo` it would find root's instead of yours. Its flags do the same: `--drivedb`, `--no-drivedb` and `--dump`.
- **To remove it,** use `brew uninstall --cask macsmart-app`, which also turns the helper off. Without Homebrew, turn the helper off in Settings, or run `/Applications/macsmart.app/Contents/MacOS/macsmartApp --remove-helper` before you throw the app away.

## Rescue files from a card that won't open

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
- **A Linux file system** is shown as folders instead, see [below](#linux-cards).
- **Afterwards, don't trust the device.** If it dropped out or had places that couldn't be read, stop using it.
- **When to stop and call a recovery service:** the device doesn't show up at all, a hard drive clicks or grinds, or you couldn't bear to lose what's on it. That takes hardware and hands we don't have, and every further attempt can make it worse.

## Linux cards

macOS shows only the small `boot` part of a Raspberry Pi card, and nothing at all of many other Linux disks. macsmart reads ext2, ext3 and ext4, the usual Linux file systems. In the app, click **Linux Files…** on the card's page. It opens at the home folder and reads each folder as you open it, straight from the card, so you don't need a copy first. What macOS has mounted stays mounted.

```sh
sudo macsmart rescue disk4 --folder /                          # the top
sudo macsmart rescue disk4 --folder home/pi                    # one folder
sudo macsmart rescue disk4 --folder home/pi --to ~/Rescued     # everything in it
```

- **It only reads.** A card that was pulled out without a shutdown has its last changes in a journal. macsmart reads them from there and doesn't touch the card, where Linux would repair it first.
- **Saving a folder** takes everything in it, hidden files too. Links are left out, because they only point to other files, and macsmart says how many there were. Owners and permissions don't come along.
- **Upper and lower case:** Linux can have `Notes` and `notes` side by side, and most Mac disks can't. The second one gets a number.
- **Deleted files** aren't in the folders. **Search All of It**, or `--by-content`, looks for photos, videos and documents in the space that is free.
- **What it can't do:** Btrfs, XFS, LVM, Linux RAID, and anything encrypted.
- **How far we've tried it:** on a card from a Raspberry Pi with about a million files, and on images that Linux's own tools made, file by file. That isn't every way that people format a disk.

## Make an image while it works

Cards and sticks often fail all at once. An image is one file with every byte of such a device, which programs like Raspberry Pi Imager can write to a new one. macsmart itself never writes one back. In the app it's **Create Image…** on the device's page and in the Drive menu.

```sh
sudo macsmart image disk4 pi-card.img
```

- **Its volumes are unmounted meanwhile,** if macOS could write to them, and mounted again when it's over. Otherwise the image could mix older and newer data. If a file on it is open, nothing happens and macsmart says so.
- **It says plainly if something is missing.** Then a second file, ending in `.macsmart`, stays beside the image and says which parts couldn't be read. An image without that file has every byte.
- **It needs up to as much room as the device is big,** also if the device is almost empty. Parts that hold only zeros take none.
- **Stopping it** usually means starting over: once macOS has mounted the device again, the rest may not fit to the first part. In the app you can go on for as long as its page stays open.
- **For a failing device, use `rescue --copy`** instead. It goes on after a dropout.
- **It isn't offered** for the drives of a RAID set, or in the app for docks with several drives.

## Flash drives and memory cards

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

## Drive health

SATA drives keep notes on their own condition, called SMART data. On its own, `smartctl`, the usual tool for reading them, can't reach a drive in a USB adapter on a Mac. macsmart can, by borrowing the adapter from macOS for a few seconds. [How it works](docs/how-it-works.md) has the details.

The app and the command give the same verdict:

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

A healthy verdict means that the drive reports no trouble. Drives also fail without warning, so it's no reason to skip a backup.

## The command

It does what the app does, except for mounting and unmounting, which macOS has `diskutil` for.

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
sudo macsmart rescue disk4 --folder home/pi                 # look into a folder on a Linux card
sudo macsmart image disk4 card.img                          # one file with every byte of it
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

**Exit codes:** 0 healthy, 3 watch, 4 failing, 5 unknown, 1 error, 2 usage, 77 when macOS's privacy settings deny access to the drive. After `check`: 0 when all of it could be read, 4 when some of it couldn't, 5 when it didn't finish, 130 when you stopped it. After `rescue`: 0 when all that was found is fine, 4 when something is damaged or unreadable, 5 when it didn't finish, 1 when a file couldn't be written, 130 when you stopped it. After `image`: 0 when every byte is in it, 4 when some of it couldn't be read, 5 when it didn't finish, 130 when you stopped it.

## Other tools

Good people have worked on these problems before us. This is what we know about their tools from what they publish (December 2026); we haven't tested them side by side.

**Drive health over USB on a Mac:**
- [USBSmart](https://github.com/JoeMatt/usbsmart) is free and open source. It installs a driver extension that you approve once. After that the drive stays mounted, reading needs no `sudo`, and it can watch your drives from the menu bar. If drive health is all you want, look at it first: it does several things there that we don't. It needs macOS 14 and an adapter on its list.
- [smartdisk](https://github.com/hostatlas-app/smartdisk), [mac-smartctl](https://github.com/jamescarruthers/mac-smartctl) and [SiliconSMART](https://github.com/Delitants/SiliconSMART) are other free takes on it.
- [smartmontools](https://www.smartmontools.org), with its `smartctl`, is the reference for all of this. On a Mac it needs a kernel extension to reach USB drives. macsmart uses its drive database for attribute names, if you have it.

**Getting files back:**
- [GNU ddrescue](https://www.gnu.org/software/ddrescue/) copies failing drives, with far more years and options behind it than ours. macsmart can open the image it makes.
- [PhotoRec and TestDisk](https://www.cgsecurity.org) know many more kinds of files and file systems than macsmart does. If macsmart doesn't find your files, try them next. They're free too.

What we wanted, and why we wrote our own: nothing to install into the system beyond a small helper, and one simple window for the whole job, from a careful copy to seeing which photos are intact.

## Hardware results

This is everything we have tried it on. It's a short list, so take it as what works for us, not as a promise for your adapter.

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

Not yet tested: other bridge chips (ASMedia, VIA, Realtek SATA, other JMicron models), the USB 2 UAS path (adapter behind a USB 2 hub), spinning drives, and any real drive on a macOS older than the maintainer's (27).

## Known gaps

- Flash drives and memory cards: no health data, and no test for fake capacity (see [above](#flash-drives-and-memory-cards)).
- Rescue: FAT, exFAT, ext2, ext3, ext4 and one camera format. NTFS, APFS and HFS+ are only named, and searched by content. No encrypted volumes, no Btrfs or XFS.
- Self-tests: only the short and extended ones, and the volumes stay unmounted while they run.
- Standard SAT only. Bridges that need vendor commands, or only support ATA PASS-THROUGH (12), report that IDENTIFY failed.
- No UAS task-management recovery. A timeout ends the session.
- AppleRAID sets: holding every member brings the set back without a replug (verified on a two-drive span). If a member is on something other than a USB adapter, `read` refuses.

## Roadmap

Ideas, roughly in order, without dates or promises: we're a game studio first. macsmart writing to a drive isn't among them; that stays a hard rule.

- **Error log.** A read-only log page, so it fits the rules.
- **More bridges.** ASMedia, JMicron and Realtek SATA bridges, and the USB 2 (Bulk-Only) path, need testing on real hardware. Results go in the table above.
- **More Linux file systems.** Maybe Btrfs and XFS.
- **NVMe in USB enclosures.** Realtek RTL9210 and JMicron JMS583 bridges pass NVMe health data through vendor commands. It's a bigger piece of work.
- **Watching.** A `launchd` job that checks drives on a schedule and notifies when a verdict gets worse.

## Who makes this

[Freddicus Game Studios, LLC](https://freddicusgames.com). We make games, and now and then a tool we need ourselves. macsmart isn't a business: there's nothing to buy, and nothing we want in return. If it helped, or didn't, [tell us how it went](https://github.com/Freddicus/mac-usb-smart/issues/new?template=hardware-report.yml). Leave out serial numbers.

## License

MIT. See [LICENSE](LICENSE). Copyright Freddicus Game Studios, LLC. The studio's name and logo aren't part of that license.
