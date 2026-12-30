// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included at the end of the pinned ShengUfs NativeUfs.cpp in the maintenance build only.
// No startRoot hook, generic write window, caller-supplied disk bytes or caller-selected LBA.
namespace ShengBootA {
constexpr uint8_t kLun = 4;
constexpr uint32_t kBlock = 4096, kLast = 521215, kTable = 2, kMirror = 521209;
constexpr uint32_t kFlags = 13 * 128 + 54; // boot_a is entry 14, Qualcomm attribute byte
constexpr uint8_t kSuccess = 0x40;
struct Copy {
  uint8_t header[kBlock];
  uint8_t entries[3 * kBlock];
};
struct Image {
  uint8_t pmbr[kBlock];
  Copy primary, backup;
};
struct Workspace { Image expected, observed; };
static_assert (kFlags < kBlock && sizeof (Image) == 9 * kBlock, "Unexpected boot metadata layout");

static bool available ()
{
  return gHost.ready && !gHost.poisoned && !gHostPanic && gHost.lock && gStoreGeometry.valid;
}

// Staged DMA only. The readonly READ CAPACITY(10) must independently confirm both
// the physical last block and logical block size, before the fixed LBAs are used.
static bool capacityMatches ()
{
  if (!available ()) return false;
  bool pooled;
  const UfsSlot slot = hostSlotTake (&pooled);
  const uint8_t cdb[10] = { 0x25 };
  uint32_t scsi = 0;
  const bool ok = pooled && available () &&
    hostScsiDir (slot, kLun, cdb, 10, 2, 8, 10000000, &scsi) == kIOReturnSuccess &&
    loadBe32 (slot.data) == kLast && loadBe32 (slot.data + 4) == kBlock;
  hostSlotGive (slot, pooled);
  return ok;
}

static bool readImage (Image &image)
{
  return available () && hostRead4k (kLun, 0, 1, image.pmbr) == kIOReturnSuccess &&
    hostRead4k (kLun, 1, 1, image.primary.header) == kIOReturnSuccess &&
    hostRead4k (kLun, kTable, 3, image.primary.entries) == kIOReturnSuccess &&
    hostRead4k (kLun, kLast, 1, image.backup.header) == kIOReturnSuccess &&
    hostRead4k (kLun, kMirror, 3, image.backup.entries) == kIOReturnSuccess;
}

static void put32le (uint8_t *dst, uint32_t n)
{
  for (unsigned i = 0; i < 4; ++i) dst[i] = uint8_t (n >> (8 * i));
}

// Snapshot fingerprints bind the disk/partition GUIDs, exact geometry, all other
// entries and padding to this device without publishing its GUIDs. CRCs are
// consistency checks, not authentication. Restore every byte before returning.
static bool validCopy (Copy &copy, bool backup)
{
  uint8_t *h = copy.header;
  uint8_t *e = copy.entries;
  const uint32_t hdr = le32 (h + 16), table = le32 (h + 88);
  if (le64 (h) != 0x5452415020494645ULL || le32 (h + 8) != 0x10000 || le32 (h + 12) != 92 ||
      le64 (h + 24) != (backup ? kLast : 1U) || le64 (h + 32) != (backup ? 1U : kLast) ||
      le64 (h + 40) != 6 || le64 (h + 48) != 521208 || le64 (h + 72) != (backup ? kMirror : kTable) ||
      le32 (h + 80) != 96 || le32 (h + 84) != 128 || rootCrc32 (h, 92, true) != hdr ||
      rootCrc32 (e, sizeof copy.entries) != table) return false;
  const uint8_t *a = e + 13 * 128, *b = e + 43 * 128;
  if (le64 (a + 32) != 81542 || le64 (a + 40) != 130693 || le64 (b + 32) != 292115 ||
      le64 (b + 40) != 341266 || le64 (b + 48) != 0x003a000000000000ULL ||
      (le64 (a + 48) & ~0x0078000000000000ULL) != 0x0007000000000000ULL) return false;
  put32le (h + 88, 0);
  const uint32_t headerId = rootCrc32 (h, kBlock, true);
  put32le (h + 88, table);
  const uint8_t saved = e[kFlags];
  e[kFlags] = uint8_t (saved & ~0x78U);
  const uint32_t entriesId = rootCrc32 (e, sizeof copy.entries);
  e[kFlags] = saved;
  return headerId == (backup ? 0xe8d0dfd1U : 0x11560d7dU) && entriesId == 0x6f0411adU;
}

static bool validImage (Image &image)
{
  return rootCrc32 (image.pmbr, sizeof image.pmbr) == 0x8b3c1444U &&
    validCopy (image.primary, false) && validCopy (image.backup, true) &&
    !memcmp (image.primary.header + 40, image.backup.header + 40, 32) &&
    !memcmp (image.primary.entries, image.backup.entries, sizeof image.primary.entries);
}

static void markCopy (Copy &copy)
{
  copy.entries[kFlags] |= kSuccess;
  put32le (copy.header + 88, rootCrc32 (copy.entries, sizeof copy.entries));
  put32le (copy.header + 16, rootCrc32 (copy.header, 92, true));
}

// A write is one 4 KiB block, always followed by a LUN 4 barrier. Never retry
// a failed write or initiate rollback with an uncertain completion state.
static bool syncLun (const UfsSlot &slot)
{
  const uint8_t cdb[10] = { 0x35 };
  uint32_t scsi = 0;
  return available () && hostScsiDir (slot, kLun, cdb, 10, 0, 0, 10000000, &scsi) == kIOReturnSuccess;
}

static bool writeMetadata (const Image &image, bool backup, bool header)
{
  const Copy &copy = backup ? image.backup : image.primary;
  const uint32_t lba = header ? (backup ? kLast : 1U) : (backup ? kMirror : kTable);
  const uint8_t *src = header ? copy.header : copy.entries;
  if (!available ()) return false;
  bool pooled;
  const UfsSlot slot = hostSlotTake (&pooled);
  const uint8_t cdb[10] = { 0x2a, 0, uint8_t (lba >> 24), uint8_t (lba >> 16), uint8_t (lba >> 8), uint8_t (lba), 0, 0, 1, 0 };
  uint32_t scsi = 0;
  bool ok = pooled && available ();
  if (ok) {
    memcpy (slot.data, src, kBlock);
    ok = hostScsiDir (slot, kLun, cdb, 10, 1, kBlock, 15000000, &scsi) == kIOReturnSuccess && syncLun (slot);
  }
  hostSlotGive (slot, pooled);
  return ok;
}

static bool unchanged (Workspace &w)
{
  return readImage (w.observed) && !memcmp (&w.expected, &w.observed, sizeof (Image));
}

static unsigned run (Workspace &w, bool commit, uint32_t *crc, uint32_t *flags)
{
  if (!capacityMatches ()) return 10;
  Image &image = w.expected;
  if (!readImage (image)) return 11;
  if (!validImage (image)) return 12;
  const uint32_t actual = le32 (image.primary.header + 88);
  const uint8_t flag = image.primary.entries[kFlags];
  if (commit && (actual != *crc || flag != *flags)) return 13;
  *crc = actual;
  *flags = flag;
  if (flag & kSuccess) return 2;
  if (((flag >> 3) & 7) < 2) return 14;
  if (!commit) return 1;

  // Confirm barrier support before changing anything. Read all nine blocks again.
  bool pooled;
  const UfsSlot slot = hostSlotTake (&pooled);
  const bool synced = pooled && syncLun (slot);
  hostSlotGive (slot, pooled);
  if (!synced || !unchanged (w)) return 15;
  // Commit backup first. No primary write until the complete backup verifies.
  for (unsigned pass = 0; pass < 2; ++pass) {
    const bool backup = pass == 0;
    const unsigned stage = backup ? 20U : 30U;
    Copy &copy = backup ? image.backup : image.primary;
    markCopy (copy);
    if (!writeMetadata (image, backup, false)) return stage;
    if (!writeMetadata (image, backup, true)) return stage + 1;
    if (!unchanged (w) || !validCopy (w.observed.primary, false) || !validCopy (w.observed.backup, true)) return stage + 2;
  }
  if (!validImage (w.observed) || w.observed.primary.entries[kFlags] != (flag | kSuccess)) return 33;
  *flags = w.observed.primary.entries[kFlags];
  *crc = le32 (w.observed.primary.header + 88);
  return 3;
}
} // namespace ShengBootA

extern "C" unsigned native_ufs_boot_a_action (unsigned commit, uint32_t *crc, uint32_t *flags)
{
  using namespace ShengBootA;
  Workspace *w = static_cast<Workspace *> (IOMallocData (sizeof (Workspace)));
  if (!w) return 16;
  const unsigned result = run (*w, commit != 0, crc, flags);
  IOFreeData (w, sizeof (Workspace));
  return result;
}
