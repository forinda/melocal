#!/bin/sh
# A throwaway rootless dockerd, so the stop-and-start path can be checked
# without touching the engine the machine actually uses.
#
#   tools/throwaway-engine.sh start <dir>   # prints its DOCKER_HOST
#   tools/throwaway-engine.sh stop  <dir>
#
# Needs dockerd-rootless.sh, rootlesskit, and a subuid/subgid range
# (dockerd-rootless-setuptool.sh install sets those up). Its socket,
# data-root and exec-root all live under <dir>, and `stop` removes the lot.
set -e

cmd="$1"
dir="$2"
[ -n "$dir" ] || { echo "usage: $0 start|stop <dir>" >&2; exit 2; }

case "$cmd" in
start)
  mkdir -p "$dir/data" "$dir/run" "$dir/exec"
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
      echo "unix://$dir/run/docker.sock"
      exit 0
    fi
    i=$((i + 1)); sleep 1
  done
  echo "the throwaway engine did not come up; see $dir/daemon.log" >&2
  exit 1
  ;;
stop)
  # rootlesskit holds the daemon inside its namespaces, so the whole
  # process group goes, not just dockerd.
  pkill -f "dockerd.*$dir/run/docker.sock" 2>/dev/null || true
  pkill -f "rootlesskit.*$dir" 2>/dev/null || true
  sleep 1
  rm -rf "$dir"
  ;;
*)
  echo "usage: $0 start|stop <dir>" >&2; exit 2
  ;;
esac
