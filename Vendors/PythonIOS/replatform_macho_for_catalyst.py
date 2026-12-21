#!/usr/bin/python3

import struct
import sys
from pathlib import Path


LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
LC_BUILD_VERSION = 0x32
MH_MAGIC_64 = 0xFEEDFACF
PLATFORM_MACOS = 1
PLATFORM_IOS = 2
PLATFORM_MACCATALYST = 6

SOURCE_PLATFORMS = {
  "ios": PLATFORM_IOS,
  "macos": PLATFORM_MACOS,
}


def encoded_version(value: str) -> int:
  components = value.split(".")
  if not 1 <= len(components) <= 3:
    raise ValueError(f"invalid version: {value}")
  parsed_components = tuple(int(component) for component in components)
  major, minor, patch = parsed_components + (0,) * (3 - len(parsed_components))
  if not 0 <= major <= 0xFFFF or not 0 <= minor <= 0xFF or not 0 <= patch <= 0xFF:
    raise ValueError(f"version component is out of range: {value}")
  return (major << 16) | (minor << 8) | patch


def availability_call(platform: int, major: int) -> bytes:
  # ARM64 movz w0, #platform / movz w1, #major / movz w2, #0 / movz w3, #0 / bl
  return struct.pack(
    "<5I", 0x52800000 | (platform << 5), 0x52800001 | (major << 5),
    0x52800002, 0x52800003, 0x94000000,
  )


# These are the macOS/iOS availability pairs used by the bundled curl and MLX.
# Check new pairs against the source when updating either archive. In particular
# the macOS and iOS major versions did not always match.
CATALYST_CALLS = {
  availability_call(PLATFORM_MACOS, mac): availability_call(PLATFORM_IOS, ios)
  for mac, ios in ((15, 18), (26, 26), (27, 27))
}


def replatform_availability(contents: bytearray, sections, symtab) -> None:
  # The linker uses LC_BUILD_VERSION, but Clang also hardcodes the platform in
  # the arguments to __isPlatformVersionAtLeast. Catalyst evaluates iOS checks.
  # Use only relocations naming the helper, never search text for instructions.
  if symtab is None:
    raise SystemExit("missing LC_SYMTAB in macOS object")
  symoff, nsyms, stroff, strsize = symtab
  if symoff + nsyms * 16 > len(contents) or stroff + strsize > len(contents):
    raise SystemExit("invalid macOS object symbol table")
  symbols = set()
  for index in range(nsyms):
    entry = symoff + index * 16
    if contents[entry + 4] != 1:  # N_UNDF | N_EXT
      continue
    start = stroff + struct.unpack_from("<I", contents, entry)[0]
    end = contents.find(b"\0", start, stroff + strsize)
    if end < 0:
      raise SystemExit("invalid imported symbol name")
    name = contents[start:end]
    if name == b"___isPlatformVersionAtLeast":
      symbols.add(index)
    elif name in (
      b"___isPlatformOrVariantPlatformVersionAtLeast", b"__availability_version_check",
    ):
      raise SystemExit(f"unsupported availability helper {name!r}")
  if not symbols:
    return

  seen = set()
  for section in sections:
    name, segment, _, size, offset, _, reloff, nreloc = struct.unpack_from(
      "<16s16sQQIIII", contents, section
    )
    if reloff + 8 * nreloc > len(contents):
      raise SystemExit("invalid section relocation table")
    relocs = memoryview(contents)[reloff : reloff + 8 * nreloc]
    for address, info in struct.iter_unpack("<iI", relocs):
      index = info & 0xFFFFFF
      if not (info & (1 << 27)) or index not in symbols:  # r_extern
        continue
      # External, PC-relative, four-byte ARM64_RELOC_BRANCH26 to the helper.
      if (
        info >> 24 != 0x2D or segment.rstrip(b"\0") != b"__TEXT"
        or name.rstrip(b"\0") != b"__text" or address % 4
        or not 16 <= address <= size - 4 or offset + size > symoff
      ):
        raise SystemExit(f"unsupported availability relocation at {address:#x}")
      site = offset + address - 16
      replacement = CATALYST_CALLS.get(bytes(contents[site : site + 20]))
      if replacement is None:
        raise SystemExit(f"unrecognized macOS availability check at {address:#x}")
      # Replace all four argument loads, preserving the branch and its relocation.
      contents[site : site + 16] = replacement[:16]
      seen.add(index)
  if seen != symbols:
    raise SystemExit("missing branch relocation for macOS availability helper")


def main() -> None:
  if len(sys.argv) != 6:
    raise SystemExit(
      f"usage: {sys.argv[0]} INPUT OUTPUT SOURCE_PLATFORM MINIMUM_OS SDK_VERSION"
    )

  input_path, output_path = (Path(path) for path in sys.argv[1:3])
  source_platform_name = sys.argv[3]
  try:
    source_platform = SOURCE_PLATFORMS[source_platform_name]
  except KeyError:
    supported = ", ".join(sorted(SOURCE_PLATFORMS))
    raise SystemExit(
      f"unsupported source platform {source_platform_name!r}; expected one of: {supported}"
    )
  minimum_os = encoded_version(sys.argv[4])
  sdk_version = encoded_version(sys.argv[5])
  contents = bytearray(input_path.read_bytes())
  if len(contents) < 32 or struct.unpack_from("<I", contents)[0] != MH_MAGIC_64:
    raise SystemExit(f"{input_path} is not a little-endian 64-bit Mach-O file")

  _, cpu, _, file_type, command_count, command_size, _, _ = struct.unpack_from(
    "<IIIIIIII", contents
  )
  if cpu != 0x0100000C or file_type != 1:  # CPU_TYPE_ARM64, MH_OBJECT
    raise SystemExit(f"{input_path} is not an arm64 object")
  sections = []
  symtab = None
  command_offset = 32
  command_end = command_offset + command_size
  if command_end > len(contents):
    raise SystemExit(f"{input_path} has invalid Mach-O load commands")

  replaced = 0
  for _ in range(command_count):
    if command_offset + 8 > command_end:
      raise SystemExit(f"{input_path} has a truncated Mach-O load command")
    command, size = struct.unpack_from("<II", contents, command_offset)
    if size < 8 or command_offset + size > command_end:
      raise SystemExit(f"{input_path} has an invalid Mach-O load command size")
    if command == LC_SEGMENT_64:
      if size < 72:
        raise SystemExit(f"{input_path} has a truncated LC_SEGMENT_64")
      count = struct.unpack_from("<I", contents, command_offset + 64)[0]
      if size != 72 + count * 80:
        raise SystemExit(f"{input_path} has an invalid section count")
      sections.extend(range(command_offset + 72, command_offset + size, 80))
    elif command == LC_SYMTAB:
      if size != 24 or symtab is not None:
        raise SystemExit(f"{input_path} has an invalid LC_SYMTAB")
      symtab = struct.unpack_from("<4I", contents, command_offset + 8)
    elif command == LC_BUILD_VERSION:
      if size < 24:
        raise SystemExit(f"{input_path} has an invalid LC_BUILD_VERSION command")
      platform = struct.unpack_from("<I", contents, command_offset + 8)[0]
      if platform == source_platform:
        struct.pack_into(
          "<III",
          contents,
          command_offset + 8,
          PLATFORM_MACCATALYST,
          minimum_os,
          sdk_version,
        )
        replaced += 1
    command_offset += size

  if replaced != 1:
    raise SystemExit(
      f"expected one {source_platform_name} LC_BUILD_VERSION command in "
      f"{input_path}, found {replaced}"
    )
  if source_platform == PLATFORM_MACOS:
    replatform_availability(contents, sections, symtab)
  output_path.write_bytes(contents)


if __name__ == "__main__":
  main()
