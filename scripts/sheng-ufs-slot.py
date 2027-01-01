#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Collect read-only Fastboot evidence and review sheng SHGPT001 exports offline."""
import argparse
import json
from pathlib import Path
import re
import struct
import subprocess
from zlib import crc32

BLOCK = 4096
ENTRY = struct.Struct('<16s16sQQQ72s')
PREFIX = struct.Struct('<8sII')
HEADER = struct.Struct('<8s4I4Q16sQ3I')


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def collect(args):
    def get(key):
        run = subprocess.run(['fastboot', '-s', args.serial, 'getvar', key], timeout=15,
                             text=True, capture_output=True, check=True)
        values = re.findall(r'^(?:\(bootloader\) )?' + re.escape(key) + r':\s*(\S+)\s*$',
                            run.stdout + '\n' + run.stderr, re.M)
        require(len(values) == 1, f'Missing or ambiguous Fastboot result: {key}')
        return values[0]

    require(get('product') == 'sheng' and get('unlocked') == 'yes', 'Expected unlocked sheng')
    evidence = dict(serial=args.serial, product='sheng', slot=get('current-slot'))
    for slot in 'ab':
        evidence[slot] = dict(successful=get('slot-successful:' + slot),
                              unbootable=get('slot-unbootable:' + slot),
                              retries=int(get('slot-retry-count:' + slot)),
                              size=int(get('partition-size:boot_' + slot), 0))
    require(evidence['slot'] in ('a', 'b') and get('current-slot') == evidence['slot'],
            'Unstable or unsupported current slot')
    with args.output.open('x', encoding='utf-8') as f:
        json.dump(evidence, f, indent=2)
        f.write('\n')
    print('Saved Fastboot state for sheng slot', evidence['slot'])


def decode(path):
    with path.open('rb') as f:
        raw = f.read(PREFIX.size + 35 * BLOCK + 1)
    require(len(raw) >= PREFIX.size, 'Truncated snapshot')
    magic, lun, span = PREFIX.unpack_from(raw)
    require(magic == b'SHGPT001' and 1 <= lun <= 5 and 1 <= span <= 16 and
            len(raw) == PREFIX.size + (3 + 2 * span) * BLOCK, 'Invalid SHGPT001 export')
    data = raw[PREFIX.size:]
    pmbr, primary, backup = (data[i:i + BLOCK] for i in range(0, 3 * BLOCK, BLOCK))
    require(pmbr[510:512] == b'\x55\xaa' and pmbr[450:499:16] == b'\xee\0\0\0', 'Unexpected PMBR')
    tables = data[3 * BLOCK:]
    entries = tables[:span * BLOCK]
    require(entries == tables[span * BLOCK:], 'Primary and backup arrays differ')
    last = struct.unpack_from('<Q', primary, 32)[0]
    require(4 < last < 0xffffffff, 'Unsupported last LBA')
    headers = []
    for h, own, alt in ((primary, 1, last), (backup, last, 1)):
        sig, rev, size, crc, reserved, here, other, lo, hi, disk, lba, count, width, table = HEADER.unpack_from(h)
        require((sig, rev, size, reserved, here, other, width) ==
                (b'EFI PART', 0x10000, HEADER.size, 0, own, alt, ENTRY.size), 'Bad GPT header')
        require(any(disk) and lo <= hi < last and 0 < count <= 512 and
                (count * width + BLOCK - 1) // BLOCK == span, 'Invalid GPT geometry')
        require((2 <= lba and lba + span <= lo) if own == 1 else (hi < lba and lba + span <= last),
                'Entry array outside metadata area')
        zeroed = h[:16] + bytes(4) + h[20:]
        require(crc32(zeroed[:size]) == crc and crc32(entries[:count * width]) == table, 'Invalid GPT CRC')
        headers.append(zeroed[:88] + bytes(4) + h[92:])
    require(primary[40:72] == backup[40:72] and primary[80:92] == backup[80:92], 'GPT headers disagree')
    slots, ranges, ids = {}, [], set()
    for i, (kind, guid, start, end, attr, label) in enumerate(ENTRY.iter_unpack(entries[:count * width])):
        if not any(kind):
            continue
        require(any(guid) and guid not in ids and lo <= start <= end <= hi and
                all(end < a or start > b for a, b in ranges), f'Invalid partition {i + 1}')
        ids.add(guid)
        ranges.append((start, end))
        name = label.decode('utf-16-le').partition('\0')[0]
        if name in ('boot_a', 'boot_b'):
            slot = name[-1]
            require(slot not in slots and (end - start + 1) * BLOCK == 192 * 1024**2, 'Unexpected boot pair')
            slots[slot] = (i * width + 54, (attr >> 48) & 255)
    require(set(slots) == {'a', 'b'}, 'Missing boot slot')
    active = [s for s in slots if slots[s][1] & 4]
    require(len(active) == 1, 'Missing or ambiguous active slot')
    slot = active[0]
    offset, flags = slots[slot]
    require(not flags & 128, 'Active slot is unbootable')
    normalized = bytearray(entries)
    normalized[offset] &= ~0x38
    identity = (pmbr, *headers, bytes(normalized))
    return lun, slot, slots, table, identity


def review(args):
    evidence = json.loads(args.fastboot.read_text(encoding='utf-8'))
    lun, slot, slots, table, identity = decode(args.snapshot)
    require(evidence['product'] == 'sheng' and evidence['serial'] == args.serial and evidence['slot'] == slot,
            'Wrong device or Fastboot slot')
    for s, (_, flags) in slots.items():
        expected = dict(successful='yes' if flags & 64 else 'no', unbootable='yes' if flags & 128 else 'no',
                        retries=(flags >> 3) & 7, size=192 * 1024**2)
        require(evidence[s] == expected, f'Fastboot and GPT disagree for slot {s}; stop and investigate')
    flags = slots[slot][1]
    stage = 2 if flags & 64 else 1
    match = re.fullmatch(fr'stage={stage} slot={slot} lun={lun} flags=0x{flags:02x} table={table:08x} '
                         r'ticket=([0-9a-f]{8}) consumed=0', args.status.strip())
    require(match, 'Expected an unused check from this device and boot')
    print(f'boot_{slot}: flags=0x{flags:02x} table={table:08x} retries={(flags >> 3) & 7}')
    if stage == 2:
        print('Already successful. No write needed.')
        return
    require(((flags >> 3) & 7) >= 2, 'Too few retries')
    if args.single_system is None:
        print('Read-only review complete. No confirmation requested.')
        return
    require(args.single_system == slot, 'Declared installed slot differs from the active slot')
    require(args.reference and not args.reference.samefile(args.snapshot), 'Provide an independent trusted GPT backup')
    old_lun, old_slot, _, _, old_identity = decode(args.reference)
    require((old_lun, old_slot, old_identity) == (lun, slot, identity),
            'Backup differs beyond the target retry bits. Do not proceed.')
    ids = '-'.join(f'{crc32(part):08x}' for part in old_identity)
    print('For separate manual approval only. This tool does not write to the device.')
    print(f'confirm-single-{slot}-{lun}-{ids}-{table:08x}-{match[1]}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cmds = parser.add_subparsers(dest='action', required=True)
    capture = cmds.add_parser('collect', help='Save read-only Fastboot evidence before temporary boot')
    capture.add_argument('serial')
    capture.add_argument('output', type=Path)
    check = cmds.add_parser('review', help='Compare the current SHGPT001 export to Fastboot and the kernel check')
    check.add_argument('serial')
    check.add_argument('fastboot', type=Path)
    check.add_argument('snapshot', type=Path)
    check.add_argument('status', help='Exact output of sysctl -n kern.unixnu_boot_slot')
    check.add_argument('--reference', type=Path, help='Independent known-good pre-repair SHGPT001 backup')
    check.add_argument('--single-system', choices=['a', 'b'], help='Attest to a verified single-system macOS install on this slot')
    args = parser.parse_args()
    (collect if args.action == 'collect' else review)(args)


if __name__ == '__main__':
    main()
