"""Recover the unchanged FAT payload of the verified 12 GB diagnostic boot."""
import hashlib
from pathlib import Path
import struct
import sys
import zlib

from uefi_firmware import efi_compressor

# Recorded by the previously imported run 52667481603, not supplied by the new build.
BOOT = '4eb31412d052c7579ba7d39e68cf47b241dfa7b822566b8a02aa0f570b368854'
FAT = 'f80c68461ad626e942ed35c9c7f1086525958a5f4d2b7ff4d711dd524ccc0f37'


def recover(directory):
    image = (directory / 'boot-12gb-menu5-gpt-ro.img').read_bytes()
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
