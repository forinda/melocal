#!/bin/sh
# A throwaway rootless dockerd, so the stop-and-start path can be checked
# without touching the engine the machine actually uses.
#
#   dir=$(tools/throwaway-engine.sh start)   # prints the directory it made
#   tools/throwaway-engine.sh host "$dir"    # prints its DOCKER_HOST
#   tools/throwaway-engine.sh stop "$dir"
#
# `start` makes its own directory and prints it, rather than taking a path:
# a predictable path under a world-writable /tmp is something another user
# can pre-create, as a symlink or with modes of their choosing, and this
# writes a daemon log, a data-root and a socket into it, then `rm -rf`s the
# lot. It is made 0700 and never reused.
#
# Needs dockerd-rootless.sh, rootlesskit, and a subuid/subgid range
# (dockerd-rootless-setuptool.sh install sets those up).
set -e
umask 077

usage() {
  echo "usage: $0 start | host <dir> | stop <dir>" >&2
  exit 2
}

# Refuses anything that is not a directory this script made: `stop` removes
# it, so following a symlink or a path someone else owns is not on.
check_dir() {
  d="$1"
  [ -n "$d" ] || usage
  [ -L "$d" ] && { echo "$0: $d is a symlink, refusing" >&2; exit 1; }
  [ -d "$d" ] || { echo "$0: $d is not a directory" >&2; exit 1; }
  [ -O "$d" ] || { echo "$0: $d is not owned by this user, refusing" >&2; exit 1; }
  [ -f "$d/.melocal-throwaway" ] || {
    echo "$0: $d was not made by $0, refusing" >&2; exit 1; }
}

case "$1" in
start)
  [ $# -eq 1 ] || usage
  # Under the runtime directory where possible: it is already 0700 and
  # per-user. mktemp -d makes the leaf unpredictable either way.
  parent="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}"
  dir=$(mktemp -d "$parent/melocal-throwaway.XXXXXXXX")
  chmod 700 "$dir"
  : > "$dir/.melocal-throwaway"
  mkdir -m 700 "$dir/data" "$dir/run" "$dir/exec"

  XDG_RUNTIME_DIR="$dir/run" setsid dockerd-rootless.sh \
    --host="unix://$dir/run/docker.sock" \
    --data-root="$dir/data" \
    --exec-root="$dir/exec" \
    --pidfile="$dir/run/docker.pid" \
    --iptables=false \
    --bridge=none \
    --storage-driver=vfs \
    > "$dir/daemon.log" 2>&1 &

  i=0
  while [ "$i" -lt 40 ]; do
    if [ -S "$dir/run/docker.sock" ] &&
       curl -sf --unix-socket "$dir/run/docker.sock" http://localhost/_ping >/dev/null 2>&1; then
      echo "$dir"
      exit 0
    fi
    i=$((i + 1)); sleep 1
  done
  echo "$0: the engine did not come up; see $dir/daemon.log" >&2
  exit 1
  ;;
host)
  check_dir "$2"
  echo "unix://$2/run/docker.sock"
  ;;
stop)
  check_dir "$2"
  # rootlesskit holds the daemon inside its namespaces, so the whole
  # process group goes, not just dockerd.
  pkill -f "dockerd.*$2/run/docker.sock" 2>/dev/null || true
  pkill -f "rootlesskit.*$2" 2>/dev/null || true
  sleep 1
  rm -rf "$2"
  ;;
*)
  usage
  ;;
esac
