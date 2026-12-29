#!/usr/bin/env python3
"""Fail unless every arm64e slice of a Mach-O file carries the iOS 14+ ABI."""
import struct
import sys

data = open(sys.argv[1], "rb").read()
if data[:4] == b"\xca\xfe\xba\xbe":
    slices = [struct.unpack(">II", data[8 + i * 20:16 + i * 20]) for i in range(struct.unpack(">I", data[4:8])[0])]
else:
    slices = [struct.unpack("<II", data[4:12])]
arm64e = [sub for cpu, sub in slices if cpu == 0x0100000C and sub & 0xFFFFFF == 2]
print(sys.argv[1].split("/")[-1], [hex(s) for s in arm64e])
if not arm64e or any(not s & 0x80000000 for s in arm64e):
    sys.exit("not a new-ABI arm64e binary")
