"""Recover the unchanged FAT payload of the verified 12 GB slot maintenance boot."""
import hashlib
from pathlib import Path
import struct
import sys
import zlib

from uefi_firmware import efi_compressor

# Recorded by the previously imported run 52733180315, not supplied by the new build.
BOOT = '3c7896eff373f94a9dc52e05561b7d38ca9f6fb751ffa6d31d3498ff6afc4a49'
FAT = 'd2b74665c55e89860065c6ca7638990c9825e83399868a6ca6daa9726c4fcffc'


def recover(directory):
    image = (directory / 'boot-12gb-menu5-slot-a.img').read_bytes()
    if hashlib.sha256(image).hexdigest() != BOOT:
        raise ValueError('Source boot image differs from the recorded build')
    kernel_size, = struct.unpack_from('<I', image, 8)
    arm = zlib.decompress(image[4096:4096 + kernel_size], 31)
    base = arm.index(struct.pack('<8sQII', b'UNXNFAT1', 268435456, 1048576, 256))
    digest = hashlib.sha256()
    with (directory / 'installed.fat').open('xb') as out:
        for i in range(256):
            offset, size = struct.unpack_from('<II', arm, base + 24 + i * 8)
            packed = arm[base + offset:base + offset + size]
            block = efi_compressor.EfiDecompress(packed, size)
            if len(block) != 1048576:
                raise ValueError(f'Unexpected FAT chunk length at index {i}')
            digest.update(block)
            out.write(block)
    if digest.hexdigest() != FAT:
        raise ValueError('Decoded payload differs from the installed FAT image')


if __name__ == '__main__':
    recover(Path(sys.argv[1]))
