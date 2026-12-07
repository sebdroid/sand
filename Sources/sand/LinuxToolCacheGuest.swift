import Foundation

// The Linux blocks of the job guest step. A Linux guest mounts each clone itself, with sudo, by the UUID sand gave its
// ext4 volume, and GitHub's Linux Python and Ruby builds run only from GitHub's own tool folder, where they were built.
extension ToolCacheGuest {
    static func linuxMountPoint(for name: String) -> String {
        "/mnt/sand-tool-cache/\(name)"
    }

    // The shared libraries GitHub's Linux Ruby builds load differ from build to build. grep reads their names out of
    // the files, so nothing of the build runs. The builder and the job guest share this text.
    static let rubySonames = #"""
\#(rubyNames)
RUBY_SONAMES='lib[A-Za-z0-9_+-]*\.so\.[0-9][0-9.]*'
# The shared libraries the Ruby build in $1 names, or with a second argument those that neither the build's own lib
# nor the system's library folders under $R hold. A name that is only text in a file counts as needed all the same.
ruby_sonames() {
  ruby_names "$1" "$RUBY_SONAMES" '.so*' .so 2> /dev/null | sort -u | while IFS= read -r lib; do
    if [ -n "${2:-}" ]; then
      for d in "$1/lib" "$R/lib/aarch64-linux-gnu" "$R/usr/lib/aarch64-linux-gnu" "$R/lib" "$R/usr/lib" "$R/usr/local/lib"; do
        [ -e "$d/$lib" ] && continue 2
      done
    fi
    printf '%s\n' "$lib"
  done | tr '\n' ' ' | sed 's/ $//'
}
\#(listing)
"""#

    static let linuxBlocks = Blocks(
        setup: #"""
MOUNT=${SAND_TC_MOUNT:-mount}
BLKID=${SAND_TC_BLKID:-blkid}
VOLS=$R/mnt/sand-tool-cache/
GUARDED='hostedtoolcache actionarchivecache'
PIP_INTO='a cached Python'
\#(rubySonames)
"""#,
        mount: #"""
uuid_of() { values "$1" uuid | head -n 1; }
# udev names a disk by its volume's UUID once the kernel has read it.
all_ready() {
  for a in $caches; do
    arrived "$a" && continue
    u=$(uuid_of "$a")
    [ -n "$u" ] && [ -e "$R/dev/disk/by-uuid/$u" ] || return 1
  done
  return 0
}
mount_cache() {
  how=already
  out=
  mounted=
  u=$(uuid_of "$1")
  if ! arrived "$1" && [ -n "$u" ]; then
    how=uuid
    "$SUDO" -n mkdir -p "$V" > /dev/null 2>&1
    out=$("$SUDO" -n "$MOUNT" -t ext4 -o nosuid,nodev "UUID=$u" "$V" 2>&1) && mounted=1
    # Without udev's name for it, each virtio disk is asked for its volume's UUID.
    if [ -z "$mounted" ] && [ ! -e "$R/dev/disk/by-uuid/$u" ]; then
      for d in "$R"/dev/vd*; do
        [ -e "$d" ] || continue
        [ "$("$SUDO" -n "$BLKID" -p -s UUID -o value "$d" 2> /dev/null)" = "$u" ] || continue
        how=blkid
        out=$("$SUDO" -n "$MOUNT" -t ext4 -o nosuid,nodev "$d" "$V" 2>&1) && mounted=1
        break
      done
    fi
  fi
  { [ -n "$mounted" ] || arrived "$1"; } && return 0
  if [ -z "$u" ]; then
    why="sand gave no UUID to mount it by"
  elif [ "$how" = blkid ] || [ -e "$R/dev/disk/by-uuid/$u" ]; then
    why="the disk with the UUID $u did not mount at ${V#"$R"}"
  else
    why="no disk with the UUID $u appeared within ${WAIT}s"
  fi
  last=$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | tr -d '\r')
  say "mount=$1 failed: ${last:-$why}"
  say "cache $1 unavailable not-mounted $why"
  return 1
}
"""#,
        folders: #"""
base=$R/opt
"""#,
        minimums: #"""
runs_here() { return 0; }
"""#,
        python: #"""
pytc=$R\#(ToolCachePlatform.linuxToolFolder)
python_checked=
link_python() {
  pythons=$(entries_of "$c" | sed -n 's|^Python/\([^/]*\)/.*|\1|p' | sort -u)
  [ -n "$pythons" ] || return 0
  if [ -z "$python_checked" ]; then
    python_checked=yes
    if ! made "$pytc/Python"; then
      python_checked=no
      note "tool cache: python skipped: ${pytc#"$R"}/Python cannot be made or written to, and GitHub's Linux Python builds run only from there"
    fi
  fi
  [ "$python_checked" = yes ] || return 0
  for version in $pythons; do
    verdir=$V/hostedtoolcache/Python/$version
    [ -d "$verdir" ] || continue
    if present "$pytc/Python/$version"; then
      taken "$pytc/Python/$version"
      continue
    fi
    link "$verdir" "$pytc/Python/$version" && python=$((python + 1))
  done
}
"""#,
        ruby: #"""
rtc=$R\#(ToolCachePlatform.linuxToolFolder)/Ruby
ruby_lacks() { m=$(ruby_sonames "$1" missing); [ -z "$m" ] || listed "$m"; }
"""#,
        finish: ""
    )
}
