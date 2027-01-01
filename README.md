# melocal

**Everything running on this machine, Docker and Kubernetes together, as one live map you can act on.**

Container lists, log viewers and YAML editors already exist. A picture that follows a request from a host
port, through a cluster, down to the container and its volume is the part worth building.

> **Status: nothing built yet.** This repository holds the product spec and the work planned from it.
> See the [issues](https://github.com/forinda/melocal/issues): epics are areas of work, stories are the
> buildable pieces.

Built on [zui](https://github.com/forinda/z-ui), a desktop UI framework written from scratch in Zig.
One Zig binary, no browser engine, no separate service. **Linux and Wayland only**, because that is where
zui runs today.

## Where to start reading

- [`docs/spec.md`](docs/spec.md) — the original product spec, written before zui was chosen. Its
  Architecture and Technology sections are superseded; everything about the map, the links and the safety
  rules still holds.
- `docs/architecture.md` — the Zig and zui architecture that replaces them. Not written yet.

## The four decisions that shape it

- **One graph for both engines.** Docker and Kubernetes feed the same node-and-edge model, so search,
  filters and actions work the same way on both.
- **Look first, change second.** The map is read-only before any action exists.
- **Every change shows its plan.** The equivalent command and what will be affected, before it runs.
- **Local by default.** Nothing leaves the machine, and remote clusters open read-only.

## License

MIT.
