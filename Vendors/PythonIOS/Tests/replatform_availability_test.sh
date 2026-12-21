#!/bin/bash
set -euo pipefail
tool="$(cd "$(dirname "$0")/.." && pwd)/replatform_macho_for_catalyst.py"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/availability-test.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT
cd "$work_dir"
sdk=$(xcrun --sdk macosx --show-sdk-path)
version=$(xcrun --sdk macosx --show-sdk-version)

# Compare each guard to the code Clang emits for the same source on Catalyst.
cat > checks.c <<'C'
#define CHECK(mac, ios) \
  int check_##mac(void) { \
    if (__builtin_available(macOS mac, iOS ios, *)) return 1; \
    return 0; \
  }
CHECK(15, 18)
CHECK(26, 26)
CHECK(27, 27)

// The same arguments passed to another symbol must remain unchanged.
extern int unrelated(int, int, int, int);
int control(void) {
  return unrelated(1, 15, 0, 0) != 0;
}
C
xcrun clang -Os -isysroot "$sdk" -target arm64-apple-macos13.5 -c checks.c -o mac.o
xcrun clang -Os -isysroot "$sdk" -target arm64-apple-ios16.3-macabi -c checks.c -o catalyst.o
/usr/bin/python3 "$tool" mac.o converted.o macos 16.3 "$version"
for name in catalyst converted; do
  xcrun otool -s __TEXT __text "$name.o" | tail -n +3 > "$name.txt"
done
test -s catalyst.txt
cmp catalyst.txt converted.txt

# Fail the build if a vendor update introduces an unreviewed availability pair.
echo 'CHECK(99, 99)' >> checks.c
xcrun clang -Os -isysroot "$sdk" -target arm64-apple-macos13.5 -c checks.c -o unknown.o
if /usr/bin/python3 "$tool" unknown.o out.o macos 16.3 "$version" 2>error.txt; then
  echo "Unexpectedly accepted an unknown macOS version" >&2
  exit 1
fi
grep -q 'unrecognized macOS availability check' error.txt
test ! -e out.o
