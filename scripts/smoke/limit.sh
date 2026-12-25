# Sourced by run.sh and layout.sh.
# limit <seconds> <command...>: the command is killed (SIGALRM, exit 142) when
# it takes longer, so no step of the rig waits forever on a hung simctl or
# xcodebuild while holding the simulator. macOS has no timeout(1).
limit() {
  local secs="$1"; shift
  perl -e 'alarm shift; exec @ARGV or die "exec: $!\n"' "$secs" "$@" && return 0
  local rc=$?
  [ "$rc" -eq 142 ] && echo "-- TIMED OUT after ${secs}s: $*" >&2
  return "$rc"
}
