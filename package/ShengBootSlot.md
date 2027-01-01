# Manual slot success on sheng

Use this maintenance build only for a verified single-system macOS installation that has already reached a working desktop from its installed boot partition. A temporary boot alone does not prove the installed image works. The active bit cannot identify dual boot, the current OS, or how the kernel was loaded. If the installation or boot source is uncertain, stop. An already successful slot needs no write.

The slot lab builds a kernel for this fork's installed 12 GB, 16 KiB profile. Only the lab opts in to the board interface and the pinned ShengUfs extension. The kernel and paired root policy must be packaged with the owner's matching firmware, Data seed, runtime and volume identity. Do not distribute private boot images, device reports or snapshots.

## Read-only review

1. Keep an independent trusted `SHGPT001` export from this tablet and a recovery path for damaged GPT metadata. A saved snapshot is not a recovery transport. Preserve the original boot image. Ensure stable power. Never use `set_active` as a check: it clears the success bit.
2. Before temporary boot, collect the tablet's Fastboot state on the computer with `python scripts/sheng-ufs-slot.py collect SERIAL fastboot.json`. The helper issues only `getvar` queries to that serial. Stop if the slot is unbootable or not the known installation slot.
3. Temporarily boot the matching lab image. Select **Boot**, never Data initialization. Run locally on the tablet:

   ```sh
   umask 077
   sudo sysctl -b kern.unixnu_boot_gpt > current.bin
   sudo sysctl -w kern.unixnu_boot_slot=check
   sudo sysctl -n kern.unixnu_boot_slot
   ```

4. Save the export on the computer outside the repository. Run `python scripts/sheng-ufs-slot.py review SERIAL fastboot.json current.bin "STATUS"`, replacing `STATUS` with the complete final line. This compares the boot pair, retries, active slot and table CRC with the current evidence. **Stage 2 means already successful. Stop there.** Stage 1 means eligible for separate confirmation, not a write. Stage 0 is idle. Stages 10–16 stop before writing.

## Separate approval

For stage 1 only, review the independent backup, current export and recovery plan with the owner. To request a confirmation string, repeat the offline review with `--reference trusted.bin --single-system SLOT`, naming the verified installation slot (`a` or `b`). The backup must be independently obtained and trusted, not a copy of the current export. Only the target retry bits and corresponding CRCs may differ. The helper checks actual bytes and never executes a write. The kernel cannot authenticate the backup's provenance or detect a false single-system declaration.

Only after explicit approval, the administrator may submit that string once as the value of `kern.unixnu_boot_slot` using `sudo sysctl -w`. The string is bound to the current check, selected slot, LUN, protected MBR, headers, entries and live table CRC. It is a guard against mistakes, not an authentication mechanism. A new check replaces the previous review. A commit attempt consumes the opportunity before any I/O. No automatic retry or rollback is attempted.

Read the status and export a new snapshot under a different name. Stage 3 indicates synchronized readback. Compare the two snapshots: only bit 54 of the selected boot entry in both arrays and their table/header CRC fields may differ. If completion is uncertain or stages 20–33 fail, keep power connected, do not reboot or retry, and preserve the evidence for recovery. After a verified change, check the bootloader's successful and unbootable flags and compare the retry count across a normal installed boot.

## Scope

The driver requires a common non-userdata LUN, 4 KiB blocks, 92-byte GPT headers, up to 512 entries of 128 bytes, and a recognized 192 MiB sheng boot partition pair. It checks the physical last LBA independently. It uses the two headers' own table addresses, not an adjacency assumption. It resolves exactly one active, bootable entry; the inactive slot may itself be unbootable. The selected entry's containing block and source data offset are calculated together, following [Isekaijojoooo's B-slot correction](https://github.com/Isekaijojoooo/UniXNU-sheng/commit/44f7334392dd355c0c1ef26386bf2b0bb179332a). Only the backup is changed until its full readback succeeds. Updates are not atomic across power loss.
