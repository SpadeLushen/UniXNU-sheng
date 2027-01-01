// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included only in macOS slot maintenance builds of the pinned NativeUfs.cpp.
// Block and buffer offsets follow Isekaijojoooo/UniXNU-sheng@44f7334.
#include "ShengBootSlot.h"

namespace ShengBootSlot {
constexpr uint32_t kBlock = 4096, kEntry = 128, kMaxEntries = 512;
constexpr uint8_t kActive = 4, kSuccess = 0x40, kUnbootable = 0x80;
struct Copy {
  uint8_t header[kBlock];
  uint8_t entries[kMaxEntries * kEntry];
};
struct Image { uint8_t pmbr[kBlock]; Copy primary, backup; };
struct Workspace { Image expected, observed; };
struct Layout {
  uint32_t lun, last, count, span, offset, slot;
  uint64_t first[2], blocks[2];
};
static_assert (kBlock % kEntry == 0, "A GPT entry must fit in one block");

static bool available ()
{
  return gHost.ready && !gHost.poisoned && !gHostPanic && gHost.lock && gStoreGeometry.valid;
}

static bool locate (Layout &d)
{
  uint32_t other = 0;
  if (!available () || !native_ufs_part_find ("boot_a", &d.lun, &d.first[0], &d.blocks[0]) ||
      !native_ufs_part_find ("boot_b", &other, &d.first[1], &d.blocks[1]) ||
      !d.lun || d.lun > 5 || other != d.lun) return false;
  // Never infer the physical end of the LUN from a GPT header. READ CAPACITY(10)
  // must return a representable last LBA and the driver's native transfer size.
  bool pooled;
  const UfsSlot slot = hostSlotTake (&pooled);
  const uint8_t cdb[10] = { 0x25 };
  uint32_t scsi = 0;
  const bool ok = pooled && available () &&
    hostScsiDir (slot, d.lun, cdb, 10, 2, 8, 10000000, &scsi) == kIOReturnSuccess &&
    loadBe32 (slot.data + 4) == kBlock;
  if (ok) d.last = loadBe32 (slot.data);
  hostSlotGive (slot, pooled);
  return ok && d.last > 4 && d.last < 0xffffffffU;
}

static bool headerValid (const uint8_t *h, const Layout &d, bool backup)
{
  const uint64_t first = le64 (h + 40), end = le64 (h + 48), table = le64 (h + 72);
  if (le64 (h) != 0x5452415020494645ULL || le32 (h + 8) != 0x10000 || le32 (h + 12) != 92 ||
      le32 (h + 20) || le64 (h + 24) != (backup ? d.last : 1U) ||
      le64 (h + 32) != (backup ? 1U : d.last) || first > end || end >= d.last ||
      !rootEntryUsed (h + 56) || le32 (h + 80) != d.count || le32 (h + 84) != kEntry ||
      rootCrc32 (h, 92, true) != le32 (h + 16)) return false;
  return backup ? table > end && table < d.last && d.span <= d.last - table
                : table >= 2 && table < first && d.span <= first - table;
}

static bool readImage (Image &image, Layout &d)
{
  uint8_t *a = image.primary.header, *b = image.backup.header;
  if (!available () || hostRead4k (d.lun, 0, 1, image.pmbr) != kIOReturnSuccess ||
      hostRead4k (d.lun, 1, 1, a) != kIOReturnSuccess ||
      hostRead4k (d.lun, d.last, 1, b) != kIOReturnSuccess) return false;
  const uint32_t count = le32 (a + 80);
  if (!count || count > kMaxEntries || (d.count && d.count != count)) return false;
  d.count = count;
  d.span = (count * kEntry + kBlock - 1) / kBlock;
  if (!headerValid (a, d, false) || !headerValid (b, d, true) || memcmp (a + 40, b + 40, 32)) return false;
  for (unsigned i = 0; i < 2; ++i) {
    Copy &c = i ? image.backup : image.primary;
    if (hostRead4k (d.lun, le64 (c.header + 72), d.span, c.entries) != kIOReturnSuccess ||
        rootCrc32 (c.entries, d.count * kEntry) != le32 (c.header + 88)) return false;
  }
  return true;
}

static bool bootTypePair (const uint8_t *a, const uint8_t *b)
{
  // Qualcomm swaps type GUIDs on some slot changes. They identify the pair,
  // not which slot is active. Do not constrain per-device partition GUIDs.
  const uint8_t x[16] = {0x86,0x7f,0x11,0x20,0x85,0xe9,0x57,0x43,0xb9,0xee,0x37,0x4b,0xc1,0xd8,0x48,0x7d};
  const uint8_t y[16] = {0xd4,0x6c,0x03,0x77,0xd5,0x03,0xbb,0x42,0x8e,0xd1,0x37,0xe5,0xa8,0x8b,0xaa,0x34};
  return (!memcmp (a, x, 16) && !memcmp (b, y, 16)) || (!memcmp (a, y, 16) && !memcmp (b, x, 16));
}

static bool selectBoot (const Image &image, Layout &d)
{
  const uint8_t *m = image.pmbr, *entries = image.primary.entries;
  if (m[510] != 0x55 || m[511] != 0xaa || m[450] != 0xee || le32 (m + 454) != 1 ||
      (le32 (m + 458) != d.last && le32 (m + 458) != 0xffffffffU) || m[466] || m[482] || m[498] ||
      memcmp (entries, image.backup.entries, d.span * kBlock)) return false;
  const uint8_t *boot[2] = { nullptr, nullptr };
  const uint8_t prefix[] = {'b',0,'o',0,'o',0,'t',0,'_',0};
  for (uint32_t i = 0; i < d.count; ++i) {
    const uint8_t *p = entries + i * kEntry;
    if (!rootEntryUsed (p)) continue;
    const uint64_t lo = le64 (p + 32), hi = le64 (p + 40);
    if (!rootEntryUsed (p + 16) || lo > hi || lo < le64 (image.primary.header + 40) ||
        hi > le64 (image.primary.header + 48)) return false;
    for (uint32_t j = 0; j < i; ++j) {
      const uint8_t *q = entries + j * kEntry;
      if (rootEntryUsed (q) && (!memcmp (p + 16, q + 16, 16) ||
          (lo <= le64 (q + 40) && hi >= le64 (q + 32)))) return false;
    }
    if (memcmp (p + 56, prefix, sizeof prefix) || (p[66] != 'a' && p[66] != 'b') ||
        p[67] || p[68] || p[69]) continue;
    const unsigned index = p[66] - 'a';
    if (boot[index] || lo != d.first[index] || hi - lo + 1 != d.blocks[index] ||
        d.blocks[index] != 192U * 1024 * 1024 / kBlock) return false;
    boot[index] = p;
  }
  if (!boot[0] || !boot[1] || !bootTypePair (boot[0], boot[1]) ||
      !((boot[0][54] ^ boot[1][54]) & kActive)) return false;
  d.slot = (boot[1][54] & kActive) ? 1U : 0U;
  d.offset = uint32_t (boot[d.slot] - entries) + 54;
  return d.offset < d.count * kEntry && !(boot[d.slot][54] & kUnbootable);
}

static void put32le (uint8_t *dst, uint32_t n)
{
  for (unsigned i = 0; i < 4; ++i) dst[i] = uint8_t (n >> (8 * i));
}

static uint32_t headerId (uint8_t *h)
{
  const uint32_t table = le32 (h + 88);
  put32le (h + 88, 0);
  const uint32_t id = rootCrc32 (h, kBlock, true);
  put32le (h + 88, table);
  return id;
}

// The operator must supply the independent backup's normalized fingerprints.
// Only the target's retry bits can drift between backup and preview. The live
// table CRC separately binds those bits. These checks prevent mistakes, not forgery.
static ShengSlotReview describe (Image &image, const Layout &d, uint32_t ticket)
{
  uint8_t *e = image.primary.entries;
  const uint8_t flags = e[d.offset];
  e[d.offset] &= ~0x38U;
  const uint32_t entries = rootCrc32 (e, d.span * kBlock);
  e[d.offset] = flags;
  return {d.lun, d.slot, flags, le32 (image.primary.header + 88), rootCrc32 (image.pmbr, kBlock),
          headerId (image.primary.header), headerId (image.backup.header), entries, ticket};
}

static bool syncLun (const UfsSlot &slot, uint8_t lun)
{
  const uint8_t cdb[10] = { 0x35 };
  uint32_t scsi = 0;
  return available () && hostScsiDir (slot, lun, cdb, 10, 0, 0, 10000000, &scsi) == kIOReturnSuccess;
}

// No generic LBA or write buffer interface. Each write is one metadata block.
static bool writeMetadata (const Layout &d, const Copy &copy, bool header)
{
  const uint32_t block = d.offset / kBlock;
  if (block >= d.span || !available ()) return false;
  const uint32_t lba = header ? le32 (copy.header + 24) : le32 (copy.header + 72) + block;
  const uint8_t *src = header ? copy.header : copy.entries + block * kBlock;
  bool pooled;
  const UfsSlot slot = hostSlotTake (&pooled);
  const uint8_t cdb[10] = { 0x2a, 0, uint8_t (lba >> 24), uint8_t (lba >> 16), uint8_t (lba >> 8), uint8_t (lba), 0, 0, 1, 0 };
  uint32_t scsi = 0;
  bool ok = pooled && available ();
  if (ok) {
    memcpy (slot.data, src, kBlock);
    ok = hostScsiDir (slot, d.lun, cdb, 10, 1, kBlock, 15000000, &scsi) == kIOReturnSuccess && syncLun (slot, d.lun);
  }
  hostSlotGive (slot, pooled);
  return ok;
}

static bool unchanged (Workspace &w, Layout &d)
{
  // The two arrays differ intentionally between the backup and primary passes.
  // readImage checks each copy's own CRC; compare every byte to the staged state.
  if (!readImage (w.observed, d) || memcmp (w.expected.pmbr, w.observed.pmbr, kBlock)) return false;
  const size_t bytes = (1 + d.span) * kBlock;
  return !memcmp (&w.expected.primary, &w.observed.primary, bytes) &&
         !memcmp (&w.expected.backup, &w.observed.backup, bytes);
}

static unsigned run (Workspace &w, bool commit, ShengSlotReview &review)
{
  Layout d = {};
  if (!locate (d)) return 10;
  Image &image = w.expected;
  if (!readImage (image, d)) return 11;
  if (!selectBoot (image, d)) return 12;
  const ShengSlotReview current = describe (image, d, commit ? review.ticket : uint32_t (mach_absolute_time ()));
  if (commit && memcmp (&current, &review, sizeof current)) return 13;
  review = current;
  if (current.flags & kSuccess) return 2;
  if (((current.flags >> 3) & 7) < 2) return 14;
  if (!commit) return 1;

  bool pooled;
  const UfsSlot slot = hostSlotTake (&pooled);
  const bool synced = pooled && syncLun (slot, d.lun);
  hostSlotGive (slot, pooled);
  if (!synced || !unchanged (w, d)) return 15;
  for (unsigned pass = 0; pass < 2; ++pass) {
    Copy &copy = pass ? image.primary : image.backup;
    const unsigned stage = pass ? 30 : 20;
    copy.entries[d.offset] |= kSuccess;
    put32le (copy.header + 88, rootCrc32 (copy.entries, d.count * kEntry));
    put32le (copy.header + 16, rootCrc32 (copy.header, 92, true));
    if (!writeMetadata (d, copy, false)) return stage;
    if (!writeMetadata (d, copy, true)) return stage + 1;
    if (!unchanged (w, d)) return stage + 2;
  }
  if (!selectBoot (w.observed, d) || d.slot != current.slot ||
      w.observed.primary.entries[d.offset] != (current.flags | kSuccess)) return 33;
  review = describe (w.observed, d, current.ticket);
  return 3;
}
} // namespace ShengBootSlot

extern "C" unsigned native_ufs_boot_slot_action (unsigned commit, ShengSlotReview *review)
{
  using namespace ShengBootSlot;
  Workspace *w = static_cast<Workspace *> (IOMallocData (sizeof (Workspace)));
  if (!w) return 16;
  const unsigned result = run (*w, commit != 0, *review);
  IOFreeData (w, sizeof (Workspace));
  return result;
}
