# Rescue: get files off a card or drive that won't mount

Design for macsmart 1.6. Status: approved on 2026-12-23 and built. Tried on a real card and a failing flash drive on 2026-12-24 (see `docs/hardware-results.md`).

Lines marked *(my call)* were settled by Claude while writing. Everything else was agreed in conversation.

## Why

macOS says a card or stick is unreadable and offers to erase it. The files are often still there. Today the choices are a Terminal tool, paid software, or giving up. macsmart should show people what is on it and let them save it, without a Terminal and without jargon.

Two real cases started this, and they need different things:

| | Camera card | Failing flash drive |
|---|---|---|
| What is wrong | Nothing. The camera uses its own format, which macOS doesn't know. | The start of its FAT32 file system is gone, and the drive drops off the bus while it is being read. |
| What is there | An index with the start and end time of each clip | Folders with names, whole files, deleted files, damaged files |
| What it needs | A reader for that format | A copy made in as few reads as possible, then a search of the copy |

## Goals

1. Plug in something that won't mount, and see its photos, videos and other files, with previews, dates and any names that are left.
2. Save selected items, or all of them, as normal files that belong to the user.
3. Spare a failing device: read every place as rarely as possible, and keep what was read.
4. Work without room for a full copy.
5. Say plainly which files are damaged or incomplete.
6. The same rescue from the Terminal, without the previews.

## Not goals for 1.6

- Repairing, formatting or erasing the device
- Opening encrypted volumes. Rescue says that a volume is encrypted, if it can tell, and stops there.
- Deleted files on a device that mounts normally. *(my call: a good later addition)*
- File systems other than FAT, exFAT and the camera format below. Others are named if recognized (NTFS, APFS, HFS+, ext4), and the search by content still runs. *(my call)*
- Recordings from other makes of camera, until there is a card to test with
- Joining the pieces of a fragmented file whose allocation table is lost
- The read-twice check, which moves to a later version

## What would make this a failure

- Anything is ever written to the device.
- A damaged photo is presented as a good one.
- A dying stick is read over and over because of our design.
- A scrambled card can make code run as root.
- Someone erases their card because we said "nothing found" when we meant "not finished".

## What people see

### 1. The device

A device in the list with no mounted volume gets a **Rescue Files…** button, and the line "macOS hasn't opened this memory card. If macOS can't read it, its files may still be there." *(changed while building: the app only knows that nothing is mounted, not why)*

It is not offered for:

- a device with a mounted volume, counting volumes in an APFS container or a RAID set on it;
- a member of an AppleRAID set, which never mounts by itself and is not broken;
- internal disks. As with `check`, only what `storageDevices()` returns counts.

SATA drives in adapters are included. *(my call)*

If macOS shows its "Initialize…" alert, the screen says to choose **Ignore**.

### 2. How to read it

```
This card holds 31.4 GB. How do you want to read it?

(•) Copy it to this Mac first           Recommended
    Reads the card once. Needs up to 31.4 GB.   [Choose where…]
( ) Read it directly
    Needs space only for what you save. If the card is
    failing, it may stop working before you're done.
```

- **Copy** is the default when the chosen disk has room for the whole device plus 5 GB. *(my call: the 5 GB)*
- **Direct** is the default when there isn't. The screen still offers saving the copy to another drive.
- **After a failed read or a disconnect in direct mode,** the app recommends switching to a copy. Everything read so far is kept and used for it.
- The word "risky" appears only once there is a sign of trouble: a read error, a disconnect, or a failed read check in the saved reports.

### 3. Reading

Percent, time left, unreadable areas, and **Stop**. Stopping keeps the copy, and it can be continued later.

If the device disappears: "The stick stopped responding. Unplug it, wait ten seconds and plug it back in. We'll carry on where it stopped." **Work With What We Have** is always there.

After three dropouts in one area, that is the main button, and the screen says where the area is. *(added on 2026-12-24, after a stick dropped out at 91% again and again)*

### 4. The gallery

- Tabs: **Photos**, **Videos**, **Other Files**. A list view shows folders where the names survived.
- Each item: preview, name or a made-up one, date if known, size, and a state (below).
- Deleted files are included and labelled **Deleted**. Filters: Deleted, Damaged.
- **Save Selected…** and **Save All…**, with the size and the free space.
- Saving is possible once the search has ended or was stopped. *(changed while building: until then, a file can still turn out to be a copy of another)*
- Damaged items can be saved too. They go in a folder named `Damaged`.
- Items appear as they are found, so the first photos show before the search ends.
- If anything is still unread or unsearched, a line at the top says so.

| State | Means |
|---|---|
| Complete | Every byte was read, and the file decodes or its structure checks out from start to end |
| Damaged | It was read, but it does not check out |
| Incomplete | Part of it is in an area that was not or could not be read |
| Not checked | Every byte was read, but macsmart has no test for this kind of file |

Only "Complete" gets a check mark. *(my call)*

### 5. Afterwards

After a save, the app asks whether to keep the copy or move it to the Trash. It never does either by itself. Settings lists the copies and their sizes.

## The Terminal

```sh
sudo macsmart rescue disk4 --copy card.img --to ~/Rescued   # copy, then save everything
sudo macsmart rescue disk4 --to ~/Rescued                   # direct
macsmart rescue card.img                                    # list what is on a copy; no root
macsmart rescue card.img --to ~/Rescued [--json]
```

- Running the same `--copy` again continues an unfinished copy. After a disconnect the command ends and says so, instead of waiting. *(changed while building: a replugged device can have another number, and only the user can name it)*
- `--low-resolution` includes the small copies that cameras keep of each recording.
- Recordings that the camera's index lists but whose place is empty, or that stop early, are reported and count as damaged.
- Without `--copy` or `--to`, it lists what it finds.
- Existing files are never replaced; a number is added to the name.
- A copy or a folder on the device itself is refused. *(from the code review)*
- Exit codes *(my call, in line with the existing ones)*: 0 everything found was saved and nothing was unreadable; 4 something is damaged or unreadable; 5 not finished; 1 a file could not be written; 2 wrong use; 77 denied by macOS; 130 stopped.

## Approaches

1. **Only the reading runs as root (chosen).** A small part running as root fetches bytes. Everything that interprets them, and everything that writes files, runs as the user. A copy and a live device look the same to the rest of the code, so direct mode costs little extra. Saved files belong to the user.
2. **The command does it all as root.** Less plumbing. But root would then parse data from a scrambled or hostile card, and saved files would start out owned by root.
3. **Bundle PhotoRec.** Ruled out: it is GPL, and the camera format and the gallery would still have to be written.

For the result, a gallery was chosen over a folder that just fills up (you can't see what is there until it ends) and over a disk in Finder (the most work, and it probably needs a newer macOS than the app's macOS 13).

## How it works

```
device ──> macsmart serve (root) ──socket──> ByteSource ──> finders ──> items ──> gallery / Terminal
                                                 ^
copy (.img + map) ───────────────────────────────┘             (all of this runs as the user)
```

### The root part: `macsmart serve diskN`

A new, undocumented subcommand *(my call: the shape of it)*.

- Finds the disk through the same code as `check`, refuses the same things and also refuses RAID members, then opens `/dev/rdiskN` with `O_RDONLY`.
- Answers one kind of request: offset (8 bytes) and length (4 bytes, at most 1 MiB, whole sectors). The answer is a status byte (data, unreadable, gone, refused) and the data.
- Checks every request against the size of the device. It has no other request, no path argument and no output file.
- Ends when the other end closes.

**In the app:** the helper gets a new `HelperRequest` operation, `serve`, that carries only a disk number, with a test that pins its exact arguments. The app makes a socket pair and passes one end to the helper over XPC as a file handle. The helper gives it to the command as standard input and output. It stays a thin launcher. It still runs one job at a time.

**In the Terminal:** under `sudo`, `rescue` starts `serve` as a child process, then permanently drops to the user in `SUDO_UID` and `SUDO_GID`, groups included, before it parses or writes anything. Run by root without `sudo`, it refuses to parse a device and explains why.

**To prove first:** that a file handle reaches the app this way, and that macOS's removable-volumes prompt appears as it does for `check`. If the handle can't be passed, the fallback is to send the same requests as XPC messages.

### Reading and copying

A copy is a plain `.img` plus a small map file beside it, `<name>.img.macsmart`, in JSON.

- **The image** is sparse, so empty areas needn't take up space. Any other tool can use it.
- **The map** holds the size, which areas are read, failed or not tried, and enough to recognize the device: kind, name, size, and the USB or card serial number. It stays beside the copy, with mode 600, and is never part of a report that can be shared.
- **Order:**
  1. Front to back, 1 MiB at a time. After a failed read, note it and skip ahead 1 MiB, doubling up to 64 MiB while reads keep failing.
  2. The skipped areas, from the back to the front.
  3. What failed, in 64 KiB pieces, and never in the direction that leads away from a dropout into the bad area.
  4. A place where the user stopped a read that took too long. That is no dropout.
  5. Only when the user asks for it: what was left alone between dropouts, then the places where the device disappeared, once each.
- **After a disconnect,** the same device is waited for and reading goes on past that spot. *(changed on 2026-12-24)* A single dropout skips 1 MiB. If there were others with less than 64 MiB read between them, the step doubles, from 2 up to 64 MiB. After seven, the rest is read from the end. What was jumped over is read from the back; if that makes the device drop out too, the remainder is left alone, unless it is more than an eighth of the device: then it is probed from its middle, because it may be fine. A bad area then costs at most about fifteen replugs, and not one for each MiB (`whateverIsBrokenTheCopyKeepsItsPromises` tries 300 random patterns).
- **How it knows:** from the places in the map alone, so copies made before this work too.
- **Is it the same device?** Size, name and serial number must match. Without a serial number, the user is asked. Contents aren't compared, because a failing stick can return different data each time. That was seen on the failing drive above.
- **Nothing is read twice** unless it failed, or no longer fits. In direct mode, what was read is kept in the same kind of sparse file, up to 2 GB or half of the free space, whichever is less *(my call)*. When that is full, what is read next isn't kept. The folder lists come first, so they stay. It is thrown away at the end unless the user switches to a copy.
- **A copy can come from elsewhere.** An `.img` with no map is treated as fully read. Packed images (compressed or encrypted ones from macOS, EnCase, common archives, virtual machines) are refused with advice: searched as they are, they would look like an empty card. *(added on 2026-12-24)*
- `ReadCheck` stays as it is. The new reader is separate, because it has another goal.

### Finding files

A new library target, `MacSmartRescue`: pure like `MacSmartCore`, with bytes in and values out, and usable on macOS 12. `ByteSource` is its only way to get data. A read that fails is an answer it must handle, not an error that ends the search.

The finders run in this order, and each reads as little as it can:

1. **What is it?** Partition table, then the known markers for file systems and encryption.
2. **The camera format,** from its index.
3. **FAT12, FAT16, FAT32 and exFAT.**
   - *Table intact:* follow it. If the first copy of the table is bad, use the second.
   - *Start of the volume lost:* look for folder blocks. Each one's `.` entry holds its own cluster number, so two of them in known places give the cluster size and where the clusters begin. That worked on the failing drive.
   - *A file with no usable chain:* assume that it is in one piece, then check it. It is "Complete" only if it passes.
   - *Deleted files:* the name without its first letter, unless the long name survived. "Complete" only if it passes its check.
4. **By content,** in the areas that no complete file covers: JPEG, PNG, GIF, HEIC, common TIFF-based raw photos, MP4 and MOV, AVI, MP3, PDF, ZIP and Office files. *(my call: the list)* These get made-up names and any date found inside. Copies of files that were already found are dropped.

In direct mode, steps 1 to 3 run first. Step 4 has to read almost everything, so the app asks before it starts, and the Terminal does it only with `--by-content`. With a copy, the search starts once the copying has ended or was stopped. *(my call)*

All parsers must survive any input: every length and offset is checked, folder loops are detected, and counts and depth have limits.

### The camera format

Worked out by us from one card. No outside code or documents were used.

- MBR partition type `0x20`. Four-letter tags are stored backwards.
- **Sector 1,** `boot`.
- **Sector 2,** `stor`. Big-endian: slot size at byte 20 (128 MiB on this card), number of slots at 24, total bytes at 28 (8 bytes). The total equals the partition's size.
- **From sector 3,** one `cinf` entry of 512 bytes per slot, until the tag stops. Byte 19 is the kind: 1 main, 2 low resolution, `0xFF` unused. Start and end times are at bytes 36 and 42: 6 bytes each, big-endian, milliseconds since 1970, UTC.
- **Data:** entry *n* is slot *n* + 2, so entry 0 starts at 2 × the slot size. The slot count includes the first two, which hold the index.
- **In a slot,** chunks of `h264` or `aac `: tag, length at 4 (4 bytes, big-endian), time at 8 (6 bytes), flags at 16, data from 20. `segm` is skipped as 512 bytes, and before each one the video is filled up to a whole sector. After junk, go on at the next known tag.
- Video is H.264 with 4-byte lengths before each unit. Audio is AAC.
- A gap of more than 2 seconds starts a new clip, so a slot can hold several.
- An entry in use without times still gets searched. *(my call: two such entries exist, probably being written when the card came out)*

Low-resolution clips are hidden by default, and a switch shows them. *(my call)*

Clips are saved as MP4 without re-encoding. macsmart writes the file itself: Apple's writer waits forever for sound in a clip that has none. *(changed while building)*

### Previews

Made from a temporary copy by QuickLook's thumbnail service, which works in a separate process. *(my call)* Temporary files go in a private folder that is emptied at the end and at the next start.

## Rules it must keep

- **Read-only, always.** `O_RDONLY`, no USB command, no capture, no unmount. No request in the protocol could write.
- **The helper stays a thin launcher,** and nothing from the app is passed on as a string.
- **Never call a flash drive or a card healthy.** "Everything was copied" is about the files, not the device. After a disconnect or read errors, say to stop using it.
- **No code from GPL tools.** Swift only.
- **Nobody's files in the repo.** Tests build their own small images. No real serial numbers, names, pictures or clip times.
- **macOS 12 for the command, 13 for the app.**

`CLAUDE.md` and the README get a section on all this.

## Testing

- **Pure tests** with images made in the test: healthy, start lost, one table bad, deleted, fragmented, looping folders, cut short, random noise. The same for the camera format.
- **A pretend device** that fails at chosen places, disappears and comes back, or returns different data the second time. The tests count reads, to prove that nothing is read twice without a reason.
- **`serve`:** refuses out-of-range and partial-sector requests, internal disks and RAID members. After `rescue` has dropped its rights, a test shows that it can't get them back or open the device itself.
- **On the maintainer's copies, by hand, never in CI:**
  - *Camera card:* the same clips as the earlier extraction with other tools: 56 main and 16 low resolution, with matching times and length.
  - *Failing drive:* at least as many intact photos, with their names, as the earlier hand-made recovery (almost 1,000).
- **On real devices:** the locked camera card, copied and direct, through both the app and the Terminal. The failing stick is not needed: its good copy is enough.

## Order of work

Each step works by itself and gets its own tests.

1. Prove the socket and the permission prompt, with a throwaway.
2. `serve`, `ByteSource`, and copying with the map.
3. The camera format and saving as MP4.
4. FAT and exFAT.
5. The search by content.
6. `rescue` in the Terminal.
7. The app: choosing, reading, gallery, saving.
8. README, pictures from the demo mode, code review, dry run.

If it gets too long for one release, steps 1 to 6 could be a release without the app part.

## Left to the builder

Layout details of the gallery, wording beyond what is quoted here, file and type names, and how the search by content is scheduled.
