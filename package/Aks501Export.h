// SPDX-License-Identifier: BSD-2-Clause-Patent
// Temporary administrator interface, based on the per-user API in UniXNU-sheng #295.
// No creating/removing entries, changing other users, confirming a pending change,
// resetting the bag, or taking a passcode from a boot argument.
#ifndef SHENG_AKS_501_EXPORT_H
#define SHENG_AKS_501_EXPORT_H

extern int native_aks_501_state(uint64_t *, uint32_t *, uint32_t *, uint32_t *, uint32_t *, uint32_t *)
    __attribute__((weak_import));
extern int32_t native_aks_user_passcode_kernel(uint32_t, uint32_t, const uint8_t *, size_t,
                                               uint32_t, const uint8_t *, size_t) __attribute__((weak_import));

enum { AKS501_UID = 501, AKS501_SET = 1, AKS501_MAGIC = 0x31534b41, AKS501_MAX = 256 };
struct aks501_request {
    uint64_t generation;
    uint32_t magic, currentLength, nextLength, reserved;
    uint8_t current[AKS501_MAX], next[AKS501_MAX];
};
_Static_assert(sizeof(struct aks501_request) == 536, "AKS501 request ABI");

static unsigned aks501_busy, aks501_consumed;
static uint32_t aks501_result;

static int aks501_handle(struct sysctl_req *req) {
    uint64_t gen = 0;
    uint32_t locked = 0, deviceLocked = 0, pending = 0, failures = 0, wait = 0;
    if (!native_aks_501_state(&gen, &locked, &deviceLocked, &pending, &failures, &wait)) return ENXIO;
    if (!req->newptr) {
        static const char fmt[] BDE_DC = "uid=501 generation=%llu locked=%u device_locked=%u pending=%u failures=%u wait_seconds=%u consumed=%u result=0x%08x";
        char text[224];
        int n = snprintf(text, sizeof text, fmt, (unsigned long long)gen, locked, deviceLocked,
                         pending, failures, wait, aks501_consumed, aks501_result);
        if (n < 0 || (size_t)n >= sizeof text) return EIO;
        return SYSCTL_OUT(req, text, (size_t)n + 1);
    }
    if (aks501_consumed) return EALREADY;
    if (pending || !locked) return EBUSY;
    if (wait) return EAGAIN;
    if (req->newlen != sizeof(struct aks501_request)) return EINVAL;
    struct aks501_request *r = IOMallocData(sizeof *r);
    if (!r) return ENOMEM;
    int err = SYSCTL_IN(req, r, sizeof *r);
    if (!err && (r->magic != AKS501_MAGIC || r->reserved || !r->currentLength || !r->nextLength ||
                 r->currentLength > AKS501_MAX || r->nextLength > AKS501_MAX)) err = EINVAL;
    if (!err && r->generation != gen) err = EBUSY;
    if (!err) {
        // One authenticated attempt per maintenance boot. The existing driver
        // enforces backoff, verifies the old credential and stages the new one.
        // Only the user's subsequent login should confirm the pending entry.
        aks501_consumed = 1;
        aks501_result = (uint32_t)native_aks_user_passcode_kernel(AKS501_SET, AKS501_UID,
                            r->current, r->currentLength, AKS501_UID, r->next, r->nextLength);
        switch (aks501_result) {
        case 0: break;
        case 0xe00002ceu: err = EAUTH; break;
        case 0xe007c008u: err = EAGAIN; break;
        case 0xe00002d8u: err = EBUSY; break;
        default: err = EIO; break;
        }
    }
    volatile uint8_t *wipe = (volatile uint8_t *)r;
    for (size_t i = 0; i < sizeof *r; ++i) wipe[i] = 0;
    IOFreeData(r, sizeof *r);
    return err;
}

static int unixnu_aks_501 SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    if (kauth_cred_getuid(kauth_cred_get()) != 0) return EPERM;
    if (!&native_aks_501_state || !&native_aks_user_passcode_kernel) return ENOTSUP;
    if (__atomic_exchange_n(&aks501_busy, 1U, __ATOMIC_ACQUIRE)) return EBUSY;
    int err = aks501_handle(req);
    __atomic_store_n(&aks501_busy, 0U, __ATOMIC_RELEASE);
    return err;
}
#endif
