# Mount: a plain Mount button for what isn't mounted

Design for the version after 1.6.0. Status: approved and built on 2026-12-27. The maintainer tried Mount on a real flash drive the same day, and it works. Unmount was asked for after that (see the end); it was tried on disk images, also with two partitions and one of them in use, and by the maintainer on a real flash drive, where it works.

Lines marked *(my call)* were settled by Claude while writing. The rest was agreed in conversation.

## Why

The app treats everything that isn't mounted as if macOS couldn't read it, and offers a rescue first. But a stick may only have been unmounted. Then the right answer is to mount it, and nobody should need Disk Utility for that.

## Goals

1. A **Mount** button that does what people expect: a normal mount, the same as in Disk Utility.
2. Lead with Mount when macOS knows the file system, and with Rescue when it doesn't.
3. If macOS refuses, say so plainly and make Rescue the next step.

## Not goals

- Repairing, unlocking or formatting anything ourselves. An encrypted volume is unlocked in Finder or Disk Utility.
- A read-only mount. See "What macOS really does" for why it wouldn't help. *(my call)*
- A `macsmart mount` command: `diskutil mount` exists. *(my call)*
- A device where one volume is mounted and another isn't. The page stays as it is today. *(my call)*

## What would make this a failure

- Someone clicks Mount on a failing device without knowing that macOS may write to it.
- A device that only needed mounting is still presented as damaged.
- Mount runs while a check or a rescue is reading the same device.

## Approaches

| | For | Against |
|---|---|---|
| **A normal mount (chosen)** | What people expect; the drive is fully usable; also mounts a volume that wasn't ejected properly | macOS may write to the device |
| Always read-only | Keeps "only reads" without an exception | A stick nobody can save to; fails where a normal mount works |
| Send people to Disk Utility | Nothing to build | Leaves the app at the moment they need it |

## What macOS really does

Tried on 2026-12-27 on macOS 27 with small images made for this, as a normal user:

| Image | What macOS knows beforehand | Normal mount | Read-only mount |
|---|---|---|---|
| Healthy FAT16 and exFAT | kind, name, "mountable" | works, no root needed; the image had changed afterwards | not tried |
| exFAT, not ejected properly | kind, name, "mountable" | works; the image had changed afterwards | refused |
| exFAT with its tables overwritten | kind, "mountable" | refused (0xD001) | refused (0xD001) |
| ext4 header only | nothing, not "mountable" | refused (0xF8DA000C, unsupported) | not tried |
| Blank | nothing, not "mountable" | refused (0xF8DA000C, unsupported) | not tried |
| Linux partition in a GPT, empty | nothing, but the partition type says Linux | refused (0xF8DA000C) | not tried |
| Encrypted APFS, locked | kind, name, "mountable", encrypted | refused at once (0xC04D) | not tried |
| EFI partition | FAT, "mountable", so it has to be left out by its partition type | not tried | not tried |

So:

- **macOS says before any click whether it knows the file system.** That decides which button leads.
- **macOS never says why it refused.** "Damaged" is our reading of "known, but refused", so the text has to be careful.
- **macOS can't tell a Linux drive from a blank one.** Rescue can, but only by reading, which needs the helper. So the page names no foreign format unless the partition table does.

## What people see

**macOS knows the file system:**

```
This flash drive isn't mounted
macOS recognizes it (exFAT), but its files aren't available right now.

[ Mount ]   Rescue Files…

Mounting lets macOS write to it. If it may be failing, or holds the
only copy of something, choose Rescue Files first.
```

**While it waits:** "macOS is mounting it. It may check it first, and that can take minutes on a big drive." There is no Cancel, because macOS can't take a mount back. *(my call)*

**It worked:** the normal page appears, with **Open in Finder**.

**macOS refused:**

```
macOS couldn't mount this flash drive
It recognizes exFAT on it, but couldn't open it. It may be damaged,
and its files may still be there.

[ Rescue Files… ]   Try Again
```

**macOS doesn't know the file system:** today's page, with **Rescue Files…** and no Mount, because it can only fail. If the partition table names a format, such as Linux, the page says that nothing has to be wrong with the drive. *(my call)*

**After a failed read check,** Rescue leads even if macOS knows the file system, and Mount stays beside it. *(my call)*

## How it works

- **The app mounts as the user,** through Disk Arbitration. It needs no root, so the helper and `macsmart serve` don't change.
- `DriveInfo` gets the volumes that macOS could mount, each with its kind, its name and whether it is encrypted. The lookup is in the app's `Devices.swift`, beside the mounted ones.
- **Mount** mounts every mountable volume on the device except EFI partitions. If only some of them work, the page shows the mounted ones and a note names the others.
- It is off while a job or a rescue is reading that device, and for a member of a RAID set.
- If a copy of the device isn't finished, Mount asks first: whatever macOS writes would end up in the rest of the copy.
- For the same reason, a rescue doesn't go on by itself once macOS mounted its device, or tried to. It says so beside every way to go on.
- The outcome is a value in `AppCore`, made from the status code and what was known beforehand, so it can be tested without a device.
- `CLAUDE.md`, under "Read-only, always", gets a second exception: the app may ask macOS for a normal mount, only when the user clicks Mount. macsmart itself still writes nothing.
- The README says the same where it promises that macsmart only reads.

## To find out while building

- What macOS reports while it is still checking a volume, and whether a mount waits for that. Checking 30,000 files on an image took 0.2 s, so it takes a big, slow device to see it.
- What it reports for BitLocker. Locked APFS is in the table: it gets "unlock it in Disk Utility", also before the click.
- Whether the status codes are the same on older versions of macOS. If one is unknown, the page uses the general text.

## Tests

- Each row of the table above as values: what is known, the answer, and the page that follows
- Mount is off during a check and a rescue of the same device, and asks if there is an unfinished copy
- Several volumes, one of them EFI, one refused
- By hand: a stick that was unmounted in Disk Utility, then Mount

## Unmount

Asked for on 2026-12-27, after Mount worked: "there should probably be an unmount button too".

- **Where:** in the toolbar beside Open in Finder, in the Drive menu, and by right-clicking a device in the sidebar.
- **What it does:** a normal unmount of every volume on the device, one after the other, as in Disk Utility. It is never forced. Afterwards the page says "isn't mounted", that it can be unplugged, and offers Mount. *(my call)*
- **When macOS refuses,** it is all or nothing: the volumes that did go are mounted again, as they were before the click. The page names those that are in use, and says not to unplug the device yet. The note goes when they are unmounted some other way. A file that was open on a test image gave 0xC010 (EBUSY).
- **Where it isn't offered:** RAID sets, docks with several drives, the disk the Mac started from, and a device with a mounted EFI partition or a volume that only other software can mount, because Mount can't bring all of that back. Nor while macsmart reads the device. *(my call)*
- **Unfinished copies remember it.** Mounting or unmounting a device marks its unfinished copies (`Preferences.changedCopies`), also those that no rescue has open. Before one of them goes on, the user is told that macOS may have changed the device.
