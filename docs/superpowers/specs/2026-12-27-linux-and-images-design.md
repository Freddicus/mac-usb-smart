# Files from Linux cards, and Create Image

Design for the version after 1.7.0. Status: built on the branch `linux-and-images`, and not released. The maintainer asked for both on 2026-12-27, saw the first outline, asked whether the app couldn't show the Linux file system live, and made a copy of a Raspberry Pi card to test with. Lines marked *(my call)* were settled by Claude while writing.

## Why

- **Linux:** a Raspberry Pi card has a small FAT partition that macOS mounts and a big ext4 one that it ignores. macsmart doesn't offer anything for such a card today, because something on it is mounted. If it did, the files would come without names.
- **Image:** a healthy card is worth a copy before it fails. Rescue makes such copies already, but only of what macOS can't mount, and with a search for files that nobody asked for.

## What the real card taught

About 1,035,000 files, 827,000 of them under `/home`; 55 of 64 GB in use; nothing but regular files, folders, links and a few devices. So a flat list, as Rescue shows it, is useless here, and hiding system files wouldn't change that. All folders and inodes together were read from the copy in 6 seconds.

## Linux files

**Folders, read as they are opened.** The gallery gets a fourth tab, *Folders*, which is there only if the device has an ext2, ext3 or ext4 file system, and then comes first. It opens at the only folder in `/home`, or at `/home`, or at the top. *(my call)* Double-click opens a folder, or a file in Quick Look. Any mix of folders and files can be saved; folders with everything in them, hidden files too. Names that begin with a dot are hidden until the user asks, as in Finder.

**Live or from a copy,** as with any rescue. Read directly, only what is opened is read.

**Something else on the device may be mounted.** The page of such a device says that it has a Linux partition too, and offers *Linux Files…*. Reading directly leaves the mounted volume alone. A copy follows the rule for images below.

**What isn't in the flat lists:** files of a Linux file system aren't checked or listed under Photos, Videos and Other. "Search All of It" looks at the places that the file system calls free, which is where deleted files are, and isn't done by itself, not even with a copy. *(my call)*

**The command:** `macsmart rescue X --folder home/pi` lists one folder, and with `--to DIR` saves everything in it. Without `--folder`, it lists the top of the Linux file system and says how to go on.

**The reader** (`Ext.swift`) is ours, written from the documented format. No GPL code.

- ext2 and ext3 block maps, ext4 extents, holes, preallocated places (zeros), 64-bit, flexible and meta block groups, small files and folders kept in the inode, links.
- If the first superblock or its table of groups is gone, a spare one.
- **The journal** of a card that was pulled out: finished changes in it are applied in memory only. A change that was taken back later (a revoke) isn't.
- An encrypted folder is shown as encrypted. LVM, LUKS and RAID stay closed.
- Everything is limited and checked, like the other readers.

**States** are those of Rescue: a file is "not read yet" until it is saved or opened.

**What gets lost when saving to a Mac:** owners, permissions and links. Links are counted, not saved, because they could point anywhere. *(my call)*

## Create Image

**What it makes:** a plain raw `.img` of the whole device, byte for byte, that other tools can write to a card. macsmart never writes one back.

**Volumes that macOS could write to are unmounted first,** and mounted again when it is over, however it ends. Otherwise old and new data would mix. If one is in use, nothing happens and the page says so. A volume that is mounted read-only, like that of a card with its lock switch on, can stay.

**It is a copy like that of a rescue:** it goes on after a replug and notes what couldn't be read. But once macOS had the device mounted in between, its parts may not fit together, and it is never called ready. The command doesn't go on with such an image at all; the app asks first. *(my call)* When every byte was read, the notes beside it go, and what is left is one file. If something couldn't be read, the notes stay, and the page says plainly that it isn't a complete image.

**In the app:** *Create Image…* in the Drive menu and on the page of a flash drive, memory card or drive. Not for members of a RAID set, or a drive whose volumes Mount can't bring back.

**The command:** `sudo macsmart image diskN FILE.img`.

## Not goals

- Showing Linux volumes in Finder. That is a file system extension, needs a newer macOS than ours, and is a project of its own.
- Writing an image back, compressing it, or making it smaller.
- Btrfs, XFS, LVM.

## What would make this a failure

- A file from an ext volume is called complete and isn't.
- An image that mixes old and new data, or has unread places, passes for a good one.
- A volume stays unmounted without the user knowing.
- The window stalls on a folder with 100,000 files.
