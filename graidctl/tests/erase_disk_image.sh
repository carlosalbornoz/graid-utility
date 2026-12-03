#!/bin/sh
# End-to-end check of the app's volume-creation runner on a throwaway UDIF disk image.
# Never uses sudo and never touches any disk other than the one returned by its own hdiutil attach.
set -u
cd "$(dirname "$0")/.."

fails=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
has() { case "$3" in *"$2"*) pass "$1" ;; *) fail "$1 (no \"$2\" in the output)" ;; esac; }

dir=$(mktemp -d -t graid-erase-test)
img="$dir/scratch.dmg"
bin="$dir/erase_check"
disk=""

cleanup() {
  if [ -n "$disk" ] && printf '%s\n' "$disk" | grep -Eq '^disk[0-9]+$'; then
    hdiutil detach "/dev/$disk" >/dev/null 2>&1 || hdiutil detach -force "/dev/$disk" >/dev/null 2>&1 || true
  fi
  rm -rf "$dir"
}
trap cleanup EXIT INT TERM

# 1. Create a 64 MB throwaway image.
if hdiutil create -size 64m -fs HFS+ -volname scratch -type UDIF -ov "$img" >/dev/null 2>&1; then
  pass "create 64 MB throwaway disk image"
else
  fail "create 64 MB throwaway disk image"
  exit 1
fi

# 2. Attach without mounting and strictly validate the whole-disk name.
# Keep stderr separate: newer macOS prints deprecation warnings on stderr.
attach_out=$(hdiutil attach -nomount "$img" 2>"$dir/attach.err") || {
  fail "hdiutil attach -nomount ($(cat "$dir/attach.err"))"
  exit 1
}
raw_dev=$(printf '%s\n' "$attach_out" | awk '$1 ~ /^\/dev\/disk[0-9]+$/ {print $1; exit}')
case "$raw_dev" in
  /dev/disk[0-9]*)
    candidate=${raw_dev#/dev/}
    if printf '%s\n' "$candidate" | grep -Eq '^disk[0-9]+$'; then
      disk="$candidate"
      pass "attach throwaway image as $disk"
    else
      fail "attach returned unexpected disk name: $raw_dev"
      exit 1
    fi
    ;;
  *)
    fail "attach returned unexpected device: $raw_dev"
    exit 1
    ;;
esac

# 3. Compile the harness against Core + App (same source list as tests/render_previews.sh,
#    without AppMain.swift so EraseImageCheck is the entry point).
if swiftc -swift-version 5 \
  Sources/Core/*.swift \
  Sources/App/Model.swift \
  Sources/App/GRAIDApp.swift \
  Sources/App/Services.swift \
  Sources/App/MonitorViews.swift \
  Sources/App/Phase2.swift \
  Sources/App/MainUI.swift \
  Sources/App/ReplaceDrive.swift \
  Sources/App/UpdateChecker.swift \
  Sources/App/Setup.swift \
  Sources/App/VolumeCreate.swift \
  tests/erase_image_check.swift \
  -o "$bin" 2>&1 | grep -v '^ld: warning'; then
  :
fi
if [ -x "$bin" ]; then
  pass "build erase_image_check harness"
else
  fail "build erase_image_check harness"
  exit 1
fi

# Pure guard checks (no disk touched).
if "$bin" --check-guards; then
  pass "guard checks"
else
  fail "guard checks"
fi

# 4a. Pass 1: APFS via volumeJobs + runPartitionJob.
apfs_name="GRAID-APFS-T"
if apfs_out=$("$bin" "$disk" apfs "$apfs_name" 2>&1); then
  pass "apfs: runPartitionJob succeeded on $disk"
  apfs_url=$(printf '%s\n' "$apfs_out" | sed -n 's/^MOUNT_URL=//p')
  if [ -n "$apfs_url" ]; then
    pass "apfs: findCreatedVolumeURLs found $apfs_url"
    info_out=$(diskutil info "$apfs_url" 2>&1)
    has "apfs: diskutil info volume name" "$apfs_name" "$info_out"
    has "apfs: diskutil info filesystem" "APFS" "$info_out"
    mount_out=$(mount 2>&1)
    has "apfs: mounted volume present" " on $apfs_url " "$mount_out"
  else
    fail "apfs: missing MOUNT_URL ($apfs_out)"
  fi
else
  fail "apfs: runPartitionJob ($apfs_out)"
fi

# 4b. Pass 2: Mac OS Extended (JHFS+) via volumeJobs + runPartitionJob.
hfs_name="GRAID-HFS-T"
if hfs_out=$("$bin" "$disk" macosExtended "$hfs_name" 2>&1); then
  pass "jhfs+: runPartitionJob succeeded on $disk"
  hfs_url=$(printf '%s\n' "$hfs_out" | sed -n 's/^MOUNT_URL=//p')
  if [ -n "$hfs_url" ]; then
    pass "jhfs+: findCreatedVolumeURLs found $hfs_url"
    info_out=$(diskutil info "$hfs_url" 2>&1)
    has "jhfs+: diskutil info volume name" "$hfs_name" "$info_out"
    has "jhfs+: diskutil info filesystem" "Journaled HFS+" "$info_out"
    mount_out=$(mount 2>&1)
    has "jhfs+: mounted volume present" " on $hfs_url " "$mount_out"
  else
    fail "jhfs+: missing MOUNT_URL ($hfs_out)"
  fi
else
  fail "jhfs+: runPartitionJob ($hfs_out)"
fi

# 4c. Pass 3: exFAT (11-character name) via volumeJobs + runPartitionJob.
exfat_name="GRAID-EXF-T"
if exfat_out=$("$bin" "$disk" exfat "$exfat_name" 2>&1); then
  pass "exfat: runPartitionJob succeeded on $disk"
  exfat_url=$(printf '%s\n' "$exfat_out" | sed -n 's/^MOUNT_URL=//p')
  if [ -n "$exfat_url" ]; then
    pass "exfat: findCreatedVolumeURLs found $exfat_url"
    info_out=$(diskutil info "$exfat_url" 2>&1)
    has "exfat: diskutil info volume name" "$exfat_name" "$info_out"
    has "exfat: diskutil info filesystem" "ExFAT" "$info_out"
    mount_out=$(mount 2>&1)
    has "exfat: mounted volume present" " on $exfat_url " "$mount_out"
  else
    fail "exfat: missing MOUNT_URL ($exfat_out)"
  fi
else
  fail "exfat: runPartitionJob ($exfat_out)"
fi

# 5. Detach cleanly before trap removes the temporary directory.
if hdiutil detach "/dev/$disk" >/dev/null 2>&1; then
  pass "detach $disk"
  disk=""
else
  fail "detach $disk"
fi

if [ "$fails" -eq 0 ]; then echo "PASS end-to-end"; else echo "FAIL end-to-end: $fails failed"; exit 1; fi
