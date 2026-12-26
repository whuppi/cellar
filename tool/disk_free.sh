#!/usr/bin/env bash
# Prints one line: the free megabytes of the volumes that hold the temp folder
# and the home folder, and on macOS the swap in use. A run that fills the disk
# of its machine leaves no other trace of it. It names and never judges: a
# number it cannot read is "unknown", and it exits 0.
# Usage: disk_free.sh <when>
set -euo pipefail

# The free megabytes of the volume of $1, with its mount point. The available
# blocks stand before the one field that is a percentage: a file system's name
# can hold a space, as Git's folder on Windows does.
free_of() {
  df -Pk "$1" 2>/dev/null | awk '
    NR > 1 {
      for (i = 2; i < NF && !found; i++) if ($i ~ /^[0-9]+%$/) {
        printf "%d MB free on %s", $(i - 1) / 1024, $(i + 1)
        found = 1
      }
    }
    END { if (!found) printf "unknown" }' || true
}

line="disk ${1:-now}: temp $(free_of "${TMPDIR:-/tmp}"), home $(free_of "$HOME")"
if [ "$(uname -s)" = Darwin ]; then
  used="$(sysctl -n vm.swapusage 2>/dev/null | sed -n 's/.*used = \([0-9.]*M\).*/\1/p' || true)"
  line="$line, swap used ${used:-unknown}"
fi
echo "$line"
