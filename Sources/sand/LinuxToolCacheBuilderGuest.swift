import Foundation

// The Linux blocks of the builder. The builder formats the attached disk itself, as ext4 with the UUID sand chose, so
// before it writes anything it proves that the disk is the empty file sand made for this build: the one disk besides
// the one / is on, in use by nothing, of the file's exact size, with no partition table or file system signature, and
// holding the random mark sand wrote at its start and zeros around it. A pick-up and a sealing builder format nothing,
// and mount the disk only once it is that one disk, in use by nothing, of that size and holding ext4 with the build's
// UUID. Every mount needs root, so sudo -n runs each one.
extension ToolCacheBuilderGuest {
    // At byte 0 of the empty Linux image, followed by the build's own random value in hex.
    static let diskMarkPrefix = "SAND-TOOL-CACHE-EMPTY "

    static let linuxBlocks = Blocks(
        setup: #"""
LSBLK=${SAND_TCB_LSBLK:-lsblk}
FINDMNT=${SAND_TCB_FINDMNT:-findmnt}
BLKID=${SAND_TCB_BLKID:-blkid}
MKFS=${SAND_TCB_MKFS:-mkfs.ext4}
E2FSCK=${SAND_TCB_E2FSCK:-e2fsck}
UMOUNT=${SAND_TCB_UMOUNT:-umount}
IP=${SAND_TCB_IP:-ip}
DISK_BYTES=${SAND_TCB_DISK_BYTES:-}
DISK_MARK=${SAND_TCB_DISK_MARK:-}
UUID=${SAND_TCB_UUID:-}
SHARED=$HOME/.sand-tcb/share
SHARE_AT=$SHARED
V=$R/mnt/sand-tool-cache/$NAME
TMP=$R/tmp
INSTALL_TC=$R\#(ToolCachePlatform.linuxToolFolder)
MIB=1048576
"""#,
        helpers: #"""
mounted() { "$FINDMNT" -n -M "$V" > /dev/null 2>&1; }
# The share and the volume's lists were written with shasum's form, which sha256sum reads and prints too.
shasum() { [ "$1" = -a ] && shift 2; sha256sum "$@"; }
\#(ToolCacheGuest.rubySonames)

refuse() { stop 22 "$*"; }
words() { printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | tr '\n' ' ' | sed 's/ $//'; }

# The one disk besides those / is on, in use by nothing and of the size of the file sand made. Sets DEV, its name in
# the guest, and d, the path the commands are given. Nothing is written before every check passed, and a check that
# cannot be made refuses. Tart attaches a disk as virtio, so only vd disks are candidates; a disk of another kind is
# never sand's, and among vd disks the mark sand wrote proves which one is this build's file.
prove_disk() {
  case $DISK_BYTES in '' | *[!0-9]*) refuse "sand gave no size for the disk it made" ;; esac
  # Through a partition, LVM or a crypt layer, up to the whole disks.
  root=$("$FINDMNT" -n -v -o SOURCE -M / 2> /dev/null | head -n 1)
  roots=
  [ -n "$root" ] && roots=$("$LSBLK" -n -r -s -p -o NAME,TYPE "$root" 2> /dev/null | awk '$2 == "disk" { print $1 }')
  [ -n "$roots" ] || refuse "cannot tell which disk holds /"
  found=
  n=0
  for c in $("$LSBLK" -d -n -r -p -o NAME,TYPE 2> /dev/null | awk '$2 == "disk" { print $1 }'); do
    case $c in /dev/vd[a-z] | /dev/vd[a-z][a-z]) ;; *) continue ;; esac
    printf '%s\n' "$roots" | grep -qxF "$c" && continue
    found="$found $c"
    n=$((n + 1))
  done
  [ "$n" -eq 1 ] || refuse "found $n disks besides the one that holds /:${found:- none}; the builder takes one only when exactly one is attached"
  DEV=${found# }
  d=$R$DEV
  sys=$R/sys/class/block/${DEV##*/}
  listed=$("$LSBLK" -n -r -p -o NAME "$d" 2> /dev/null) || refuse "lsblk cannot list $DEV"
  [ "$(printf '%s\n' "$listed" | head -n 1)" = "$DEV" ] || refuse "lsblk cannot list $DEV"
  kids=$(printf '%s\n' "$listed" | grep -vxF "$DEV")
  [ -z "$kids" ] || refuse "$DEV holds partitions or is in use by $(words "$kids")"
  [ -d "$sys/holders" ] || refuse "cannot read $DEV in /sys/class/block"
  held=$(ls "$sys/holders")
  [ -z "$held" ] || refuse "$DEV is in use by $(words "$held")"
  at=$("$FINDMNT" -n -r -o TARGET -S "$d" 2> /dev/null | head -n 1)
  [ -z "$at" ] || refuse "$DEV is mounted at $at"
  grep -q "^$DEV[[:space:]]" "$R/proc/swaps" 2> /dev/null && refuse "$DEV is used for swap"
  size=$("$LSBLK" -b -d -n -o SIZE "$d" 2> /dev/null | tr -d ' ')
  [ "$size" = "$DISK_BYTES" ] || refuse "$DEV is ${size:-an unknown number of} bytes, and the image sand made is $DISK_BYTES"
  sectors=$(cat "$sys/size" 2> /dev/null)
  case $sectors in '' | *[!0-9]*) refuse "cannot read the size of $DEV in /sys/class/block" ;; esac
  [ "$((sectors * 512))" = "$DISK_BYTES" ] || refuse "$DEV is $((sectors * 512)) bytes, and the image sand made is $DISK_BYTES"
}

# blkid's low-level probe bypasses its cache and reports partition tables too: exit 0 found something, exit 2 with
# nothing on stderr found nothing, exit 2 with a message could not read the disk, and exit 8 found more than one. Only
# blkid's own stderr is judged, not what sudo says of itself, such as a host name it cannot resolve.
probe() {
  probed=$("$SUDO" -n sh -c '"$1" -p -o export "$2" 2> "$3"' sh "$BLKID" "$d" "$STATE/blkid.err")
  probe_rc=$?
  probe_err=$(grep -v '^[[:space:]]*$' "$STATE/blkid.err" | head -n 1)
}

signatures() { words "$(printf '%s\n' "$probed" | grep -E '^(PT)?TYPE=')"; }

# The disk as sand made it: no signature, the build's mark at byte 0, and zeros to the end of the first MiB and in the
# last, where a GPT keeps its backup header.
proven_empty() {
  probe
  if [ "$probe_rc" -ne 2 ] || [ -n "$probed" ] || [ -n "$probe_err" ]; then
    [ "$probe_rc" -eq 0 ] && refuse "$DEV holds a signature blkid knows ($(signatures))"
    [ "$probe_rc" -eq 8 ] && refuse "$DEV holds more than one signature (blkid exit 8)"
    refuse "$DEV cannot be probed (blkid exit $probe_rc${probe_err:+: $probe_err})"
  fi
  case $DISK_MARK in '' | *[!0-9a-f]*) refuse "sand gave no mark for the disk it made" ;; esac
  mark="SAND-TOOL-CACHE-EMPTY $DISK_MARK"
  "$SUDO" -n dd if="$d" bs=$MIB count=1 2> /dev/null > "$STATE/first"
  [ "$(wc -c < "$STATE/first" | tr -d ' ')" = $MIB ] && [ "$(head -c ${#mark} "$STATE/first")" = "$mark" ] \
    || refuse "$DEV does not start with the mark sand wrote for this build"
  [ "$(tail -c +$((${#mark} + 1)) "$STATE/first" | tr -d '\000' | wc -c | tr -d ' ')" = 0 ] || refuse "$DEV holds data after the mark"
  "$SUDO" -n dd if="$d" bs=$MIB skip=$((DISK_BYTES / MIB - 1)) count=1 2> /dev/null > "$STATE/last"
  [ "$(wc -c < "$STATE/last" | tr -d ' ')" = $MIB ] && [ "$(tr -d '\000' < "$STATE/last" | wc -c | tr -d ' ')" = 0 ] \
    || refuse "$DEV is not empty at its end"
  rm -f "$STATE/first" "$STATE/last"
}

# A single -F: mke2fs asks for two before it formats a disk that looks mounted, so its own check stays.
format() {
  "$SUDO" -n dd if=/dev/zero of="$d" bs=$MIB count=1 conv=notrunc > /dev/null 2>&1 || stop 23 "cannot clear the mark on $DEV"
  out=$("$SUDO" -n "$MKFS" -F -U "$UUID" -L sandtc -i 65536 -E lazy_itable_init=0,lazy_journal_init=0,nodiscard "$d" 2>&1) \
    || stop 23 "mkfs.ext4 on $DEV failed: $(last_line "$out")"
  probe
  { [ "$probe_rc" -eq 0 ] && printf '%s\n' "$probed" | grep -qx 'TYPE=ext4' && printf '%s\n' "$probed" | grep -qx "UUID=$UUID"; } \
    || stop 23 "$DEV does not hold ext4 with the UUID $UUID after mkfs.ext4"
}

# What a builder before this one formatted: ext4 with the build's UUID and nothing else.
holds_volume() {
  probe
  [ "$probe_rc" -eq 0 ] || refuse "$DEV holds no file system sand made (blkid exit $probe_rc${probe_err:+: $probe_err})"
  printf '%s\n' "$probed" | grep -q '^PTTYPE=' && refuse "$DEV holds a partition table ($(signatures))"
  printf '%s\n' "$probed" | grep -qx 'TYPE=ext4' || refuse "$DEV holds no ext4 file system ($(signatures))"
  printf '%s\n' "$probed" | grep -qx "UUID=$UUID" || refuse "$DEV holds ext4 with another UUID than the $UUID sand gave it"
}

check_volume() {
  out=$("$SUDO" -n "$E2FSCK" -fn "$1" 2>&1) || stop 15 "${1#"$R"} did not pass e2fsck -fn: $(last_line "$out")"
}

# A builder that ended without a shutdown left the journal to replay, which e2fsck -n skips, so a mount and an unmount
# replay it before the check. A half-built volume that does not mount is not picked up.
check_pickup() {
  "$SUDO" -n mkdir -p "$V" > /dev/null 2>&1
  out=$("$SUDO" -n "$MOUNT" -t ext4 -o nosuid,nodev "$d" "$V" 2>&1) || stop 15 "$DEV did not mount to replay its journal: $(last_line "$out")"
  "$SUDO" -n "$UMOUNT" "$V" > /dev/null 2>&1
  mounted && stop 12 "${V#"$R"} would not unmount"
  check_volume "$d"
}
"""#,
        share: #"""
  if [ ! -f "$SHARED/sand-tool-cache-build/files.sha256" ]; then
    mkdir -p "$SHARED" || stop 7 "cannot make $SHARED"
    "$SUDO" -n "$MOUNT" -t virtiofs -o ro com.apple.virtio-fs.automount "$SHARED" > /dev/null 2>&1
  fi
"""#,
        prepare: #"""
prepare() {
  "$SUDO" -n true > /dev/null 2>&1 || stop 13 "sudo -n does not work for $(id -un)"
  mkdir -p "$STATE" || stop 6 "cannot make $STATE"
  copy_share
  case $UUID in [0-9a-f]*-*-*-*-*) ;; *) refuse "sand gave no UUID for the volume" ;; esac
  prove_disk
  if [ "${SAND_TCB_PICKUP:-}" = 1 ] || [ "${SAND_TCB_SEAL:-}" = 1 ]; then
    holds_volume
    [ "${SAND_TCB_PICKUP:-}" = 1 ] && check_pickup
    how=found
  else
    proven_empty
    format
    how=formatted
  fi
  "$SUDO" -n mkdir -p "$V" > /dev/null 2>&1
  out=$("$SUDO" -n "$MOUNT" -t ext4 -o nosuid,nodev "$d" "$V" 2>&1) || stop 3 "$DEV did not mount at ${V#"$R"}: $(last_line "$out")"
  "$SUDO" -n chown "$(id -u):$(id -g)" "$V" > /dev/null 2>&1
  [ "$("$STAT" -c %u "$V")" = "$(id -u)" ] || stop 5 "chown of ${V#"$R"} to $(id -un) did not take"
  # The first builder installs where jobs find the tools, so what a build bakes into them is a job's path. The sealing
  # builder only reads the volume, where a bind would put paths outside it.
  if [ "${SAND_TCB_SEAL:-}" != 1 ]; then
    mkdir -p "$TC" || stop 3 "cannot make ${TC#"$R"}"
    "$SUDO" -n mkdir -p "$INSTALL_TC" > /dev/null 2>&1
    out=$("$SUDO" -n "$MOUNT" --bind "$TC" "$INSTALL_TC" 2>&1) || stop 3 "cannot bind ${TC#"$R"} at ${INSTALL_TC#"$R"}: $(last_line "$out")"
  fi
  free=$(free_kb /)
  [ "${free:-0}" -lt "$MIN_FREE_KB" ] && stop 6 "the builder's own disk has $((${free:-0} / 1024)) MB free, and the build needs $((MIN_FREE_KB / 1024)) MB"
  say "volume mounted=$how disk=$DEV"
  say "user $(id -un) uid=$(id -u) gid=$(id -g)"
  say "os $(sed -n 's/^ID=//p' "$R/etc/os-release" 2> /dev/null | tr -d '"') $(sed -n 's/^VERSION_ID=//p' "$R/etc/os-release" 2> /dev/null | tr -d '"')"
  say "free root_kb=${free:-0} volume_kb=$(free_kb "$V")"
  say "share $SHARE_AT"
  say "interface $("$IP" -o -4 route show default 2> /dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
}
"""#,
        beforeSetup: "",
        ruby: #"""
      # ruby-builder's Linux builds have their Ruby/<version>/arm64 under GitHub's tool folder compiled in, which is
      # where they unpack. The libraries they name are read without running anything of them.
      if [ ! -x "$dest/arm64/bin/ruby" ]; then
        skip_ruby "$file has no arm64/bin/ruby"
        return 0
      fi
      missing=$(ruby_sonames "$dest/arm64" missing)
      skip=
      if [ -n "$missing" ]; then
        skip="needs $(listed "$missing"), which this builder does not have"
      elif ! out=$("$dest/arm64/bin/ruby" -ropenssl -rpsych -rzlib -e 'print RUBY_VERSION' 2>&1); then
        skip="does not load its extensions from ${INSTALL_TC#"$R"}: $out"
      elif [ "$out" != "$version" ]; then
        skip="printed $out as its version"
      elif ! out=$("$dest/arm64/bin/gem" --version 2>&1); then
        skip="gem --version does not run: $out"
      fi
      if [ -n "$skip" ]; then
        skip_ruby "$skip"
        return 0
      fi
      touch "$dest/arm64.complete"
"""#,
        python: #"""
# GitHub's Linux Python builds install into the tool folder whole and run only from there.
python() {
  for entry in "$TC"/Python/*; do
    [ -d "$entry/arm64" ] || continue
    v=${entry##*/}
    p=$INSTALL_TC/Python/$v/arm64/bin/python3
    if ! out=$("$p" -c 'import ssl, sqlite3, ctypes, venv' 2>&1); then
      lib=$(missing_library "$out")
      if [ -n "$lib" ]; then
        left=${entry:?}
        rm -rf "$left" 2> /dev/null || "$SUDO" -n rm -rf "$left" > /dev/null 2>&1
        say "skipped Python $v needs $lib, which this builder does not have"
        continue
      fi
    fi
    check_python "$v" "$p" "${INSTALL_TC#"$R"}"
  done
}
"""#,
        unmount: #"""
  dev=$("$FINDMNT" -n -r -o SOURCE -M "$V" 2> /dev/null | head -n 1)
  [ -n "$dev" ] || stop 12 "cannot tell which disk is mounted at ${V#"$R"}"
  if "$FINDMNT" -n -M "$INSTALL_TC" > /dev/null 2>&1; then
    "$SUDO" -n "$UMOUNT" "$INSTALL_TC" > /dev/null 2>&1 || stop 12 "${INSTALL_TC#"$R"} would not unmount"
  fi
  "$SUDO" -n "$UMOUNT" "$V" > /dev/null 2>&1
  mounted && stop 12 "${V#"$R"} would not unmount"
  check_volume "$dev"
  say "uuid $("$SUDO" -n "$BLKID" -p -s UUID -o value "$dev" 2> /dev/null)"
"""#
    )
}
