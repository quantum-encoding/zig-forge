#!/usr/bin/env bash
# Sourced by the build scripts: move the archives a build is about to write out of the
# way, so that whatever is there afterwards is what the build wrote.
#
# A build step can succeed without writing its archive (a `lib` step that installs
# nothing, a renamed library). An archive from an earlier build would then be stamped
# with today's source-id and its own matching sha256, and check-archive-stamp.sh would
# accept it.
#
#   archives_aside <archive>...   rename each one that exists to <archive>.previous
#   archives_restore              after a failure: put them back, over anything the failed
#                                 build left; their old stamps still describe them
#   archives_settle               after success: delete the .previous of each archive that
#                                 was written again; one that was not stays aside, named on
#                                 stderr, so a consumer finds it missing, not stale
#
# Stamps are not moved: beside a missing or a different archive they fail the check.
# Works in bash 3.2 under `set -eu`.

ARCHIVES_ASIDE=()

archives_aside() {
  local a
  ARCHIVES_ASIDE=()
  for a in "$@"; do
    [ -e "$a" ] || continue
    mv -f "$a" "$a.previous" || return 1
    ARCHIVES_ASIDE+=("$a")
  done
}

archives_restore() {
  local a
  for a in ${ARCHIVES_ASIDE[@]+"${ARCHIVES_ASIDE[@]}"}; do
    if [ -e "$a.previous" ]; then mv -f "$a.previous" "$a"; fi
  done
  ARCHIVES_ASIDE=()
}

archives_settle() {
  local a
  for a in ${ARCHIVES_ASIDE[@]+"${ARCHIVES_ASIDE[@]}"}; do
    if [ -e "$a" ]; then
      rm -f "$a.previous"
    else
      echo "warning: this build did not write $a; the earlier one is now $a.previous" >&2
    fi
  done
  ARCHIVES_ASIDE=()
}
