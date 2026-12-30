// SPDX-License-Identifier: BSD-2-Clause-Patent
// Appended only to the pinned NativeKeyStoreEvents.cpp in the maintenance build.
// Report the live state of uid 501, not the board's static aks-sls value.
extern "C" int native_aks_501_state(uint64_t *generation, uint32_t *locked, uint32_t *deviceLocked,
                                    uint32_t *pending, uint32_t *failures, uint32_t *waitSeconds) {
    constexpr uint32_t uid = 501;
    if (!keybagModeEnabled() || !perUserKeybagEnabled()) return 0;
    auto cb = makeKeybagCallbacks();
    KeybagLockGuard guard;
    if (!gKeybag.isInitialized() || gKeybag.isCorrupted() || !gKeybag.hasPasscode() ||
        gKeybag.keepsVersion1() || !gKeybag.hasOwnPasscode(uid)) return 0;
    *generation = gKeybag.generation();
    *locked = gKeybag.isLocked(uid);
    *deviceLocked = gKeybag.isLocked();
    *pending = gKeybag.hasPasscodeEntry(uid, true);
    *failures = gKeybag.failedAttempts(uid);
    *waitSeconds = gKeybag.blockedRemainingSec(cb, uid);
    return 1;
}
