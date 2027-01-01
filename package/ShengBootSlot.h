// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// Private ABI between the board sysctl and the pinned sheng UFS driver.
// No caller-controlled LUN, LBA, partition or data is passed to the writer.
struct ShengSlotReview {
  uint32_t lun, slot, flags, table;
  uint32_t pmbr, primary, backup, entries;
  uint32_t ticket;
};

#ifdef __cplusplus
extern "C" {
#endif
unsigned native_ufs_boot_slot_action(unsigned commit, struct ShengSlotReview *review);
#ifdef __cplusplus
}
#endif
