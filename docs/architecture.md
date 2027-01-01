# Architecture

melocal is **one Zig binary** built on [zui](https://github.com/forinda/z-ui). There is no separate
service, no browser and no HTTP API of its own.

The [spec](spec.md) says otherwise: it was written before zui was chosen and assumes a Go core, a React
and TypeScript interface, React Flow with an ELK layout, SQLite and a Wails wrapper, with the two halves
talking over loopback HTTP with a per-launch token. Its Architecture and Technology sections are
superseded by this file. Everything it says about the map, where links come from, and the safety rules
still holds.

## What one process changes

| Spec | Here | Why it matters |
| --- | --- | --- |
| Go core + React UI over loopback HTTP, per-launch token, Host and Origin checks | One Zig process | The app's own API disappears, and with it the attack surface the spec's security section is mostly about. Nothing listens on a port, so no page in a browser can reach it. The Docker socket is still root-equivalent, but it is never exposed. |
| React Flow with ELK layout | Our own canvas, layout and nodes on zui | The largest piece of new work. No component to fall back on. |
| Docker's official Go SDK | Our own client over the unix socket | HTTP/1.1 and JSON. Manageable. |
| Kubernetes `client-go` | Our own client, authentication included | The real risk: `std.crypto.tls` has no client-certificate auth. |
| SQLite | Files under the XDG paths | No libc in a zui binary, and none of this data needs a query planner. |
| Wails wrapper, browser first | A native binary from the first commit | Nothing to package around. |
| Windows with WSL2 first | Linux and Wayland only | zui has no Win32 or Cocoa backend yet. |

## Folders

Laid out by subsystem, as [swala](https://github.com/forinda/swala) is. A folder appears when there is
code to put in it, not before; the epic in brackets is the work that fills it.

```
src/
  main.zig        the entry point, and nothing else
  root.zig        the modules gathered, so tests/ can reach them
  view/           the window: the map, the side panel, the table  [E4 E5 E6]
    App.zig       app state, messages and the screen
  docker/         the Engine API client over the unix socket      [E2]
  kube/           kubeconfig, authentication, discovery, watches  [E8]
  graph/          nodes, links, and keeping them live             [E3]
  actions/        the planner, the diff and the safety rules      [E7]
  store/          settings, saved views, the activity log         [E1]
  commands/       the command palette's registry                  [E1]
tests/
  all.zig         every test file, in one root
  docker/         mirrors src/docker/, one file per source file
    testdata/     recorded engine replies
  graph/  store/  view/
docs/
  spec.md         the original product spec, pre-zui
  architecture.md this file
```

Three rules about that tree:

- **Not every folder exists today.** The rest are named so that code lands in an obvious place,
  not so that empty files exist. `zig build test` runs every test in what is there.
- **Tests live in `tests/`, mirroring `src/`.** `tests/graph/Graph.zig` covers `src/graph/Graph.zig`,
  and recorded engine replies sit under `tests/docker/testdata/`. A test reaches its subject as
  `melocal.graph.Graph`, through `src/root.zig`, so it sees only what is `pub` — which is the cost of
  this layout and also a useful check, since a test that needs a private function is usually testing
  the wrong thing. A handful of declarations are `pub` for no other reason, each saying so.
- **`view/` never talks to an engine.** It reads the graph and sends messages; `docker/` and `kube/` are
  reached through `actions/`, so there is one place where the safety rules are enforced and one place
  that knows the equivalent command. This is the one piece of the spec's two-process design worth keeping
  now that the process boundary is gone, because the boundary was what used to enforce it.

## Reading a running melocal

`ZUI_DEBUG=1` starts zui's debug server: JSON-RPC over
`$XDG_RUNTIME_DIR/zui/melocal-<pid>.sock`, needing no code here. It is how the
event stream was checked end to end — `tree` before and after a container
started, rather than log lines added and taken out again. Prefer it to
temporary logging.

## How the map stays live

The engines are the only source of truth. Live state is never written to disk, so the app cannot draw a
container that no longer exists.

1. On connect, list everything and produce a numbered snapshot.
2. Then follow Docker events and Kubernetes watches, emitting only what changed, each with the next number.
3. A gap in the numbers triggers a fresh snapshot.
4. A Kubernetes watch returning `410 Gone` clears the cache, lists again and resumes.
5. A dropped Docker event stream relists, because events were missed while it was gone.

With no process boundary, steps 1 to 3 are an internal sequence rather than a wire protocol. The numbering
stays anyway: it is what makes a missed update detectable instead of invisible.

## Where things are kept

The spec said SQLite. A zui binary links no libc, so SQLite means taking
libc on, and zglobe's database layer is a plan rather than code. None of
this data has a query in it: no joins, no ad-hoc filters, one writer, and
the largest thing in it is an hour of numbers.

So: **files, under the XDG directories**, split by what the data is.

| what | where | how |
| --- | --- | --- |
| settings, saved views | `$XDG_CONFIG_HOME/io.github.forinda.melocal` | `zui.Persisted`, versioned JSON |
| activity log | `$XDG_STATE_HOME/io.github.forinda.melocal` | append-only lines |
| recent metrics | memory only | ring buffer, never written |

`config` and `state` are different directories on purpose, and
`zui.paths` already tells them apart: settings are what somebody would
carry to another machine, the activity log is history of this one.

Settings are `zui.Persisted` rather than a format of our own, which was
the laziest thing that was also the most correct. It already does
versioned JSON with an upgrade chain, writes through a temporary file
that is synced and renamed so a crash leaves the old file or the new one,
renames a file that does not read to `.broken` and carries on from the
defaults, refuses to write over a file from a newer version, and batches
saves onto the frame clock and a worker so frames never wait for the
disk. Writing that again would have been worse, and writing less than
that would have been a config file people lose.

The app id is `io.github.forinda.melocal`, because `zui.paths` requires
reverse DNS of a name it turns into a directory. The window's title is
still `melocal`.

**Live state is never written here.** Delete this and melocal forgets how
the window was arranged and what it has done, never what is running. That
is what makes the store safe to delete, and it is why the engine's own
data has no home in it.

## The shell

`view/App.zig` builds the window's furniture with zui's own widgets, not
with anything written here:

| what | zui gives it |
| --- | --- |
| resizable side panel | `split`, whose divider is a WAI-ARIA window splitter |
| command palette | `palette`, a combobox over a listbox with fuzzy matching |
| status bar | `statusBar`, with the `status` role |
| commands | `Action` plus `action.dispatch` |

The story for this said to take zui-studio's dock and swala's palette.
Both are now in zui itself, so neither was ported.

`view/commands.zig` is the one table. A `zui.Action` declares a name, a
label, a shortcut and whether it can run; `dispatch` collects the
shortcuts pressed, the palette rows chosen and the desktop's activations,
and hands each trigger back once. A command added to that table reaches
all three without being wired to any of them.

Two things about it that are easy to get wrong:

- `dispatch` runs **after** the screen is built. A shortcut pressed this
  frame has not been collected until the widgets have had their chance at
  the keys, so dispatching first means nothing ever fires.
- A disabled action is **left out** of the palette, not greyed in it. So
  `enabled` decides whether a command can be found, not only whether it
  can be run.

## Checking the stop-and-start path

Killing the engine the machine actually uses would stop whatever is running on
it, so `tools/throwaway-engine.sh` starts a rootless dockerd with its own
socket, data-root and exec-root, to be killed freely:

```sh
dir=$(tools/throwaway-engine.sh start)
DOCKER_HOST=$(tools/throwaway-engine.sh host "$dir") ZUI_DEBUG=1 zig build run
# kill it, watch melocal say it is resyncing, start it again, watch it recover
tools/throwaway-engine.sh stop "$dir"
```

It makes its own 0700 directory and prints it rather than taking a path: a
predictable one under a world-writable `/tmp` can be pre-created by another
user, and this writes a socket, a data-root and a log into it and later
`rm -rf`s it.

This is what found the reconnect deadlock: two timers sharing one field, one
removing what the other armed. Unit tests did not, and could not — both halves
were right on their own.

## How an action runs

1. Ask the planner for a plan: the equivalent command, the diff, the affected resources, the safety level.
2. For Kubernetes, the diff comes from a server-side dry run, so the cluster does its own validation.
3. The user confirms; the plan's ID goes back.
4. If the resource changed in the meantime, the plan is rejected and a new one built.
5. It runs, streams progress, and the result is appended to the activity log.

Step 4 is not optional. Without it a confirmation left open for thirty seconds applies to a resource that
is already gone.

## Platform

Linux and Wayland. zui speaks the Wayland wire protocol over its own socket and its Win32 and Cocoa
backends are still to come, so this is not a preference. The Docker client's transport sits behind a small
interface, with the unix socket as its only implementation, so `DOCKER_HOST` over TCP or SSH is an
addition rather than a rewrite.
