# Local infra console: product spec

Jan 1, 2027 · @Felix Orinda

## Summary

A desktop app that draws everything running on your machine, Docker and Kubernetes together, as one live map you can act on. Click any node to see its logs, config and metrics, then start, scale, edit or delete it from the same place.

The map is the product. Container lists, log viewers and YAML editors already exist; a picture that follows a request from a host port, through a cluster, down to the container and its volume is the part worth building.

Four decisions shape the rest of this spec:

- **One graph for both engines.** Docker and Kubernetes feed the same node-and-edge model, so search, filters and actions work the same way on both.
- **Look first, change second.** The Docker map ships read-only before any action does.
- **Every change shows its plan.** The app displays the equivalent command and what will be affected before it runs.
- **Local by default.** Nothing leaves the machine, and remote clusters open read-only.

The Release column in the feature tables points to milestones M1 to M5 under Build order. “Later” means worth building, but not needed to prove the idea.

## Users and scope

The first user is a developer running several projects on one laptop, with Compose stacks beside a local cluster. The second is a teammate learning Kubernetes who needs to see how the pieces connect.

**The app must answer these quickly:**

- What is running, and which project does it belong to?
- What is using port 5432?
- Why is this pod not starting?
- What breaks if I delete this volume, network or ConfigMap?
- What is eating my disk and memory?

**Out of scope:**

- Running containers itself. It controls the engine you already have.
- Production monitoring, alerting or on-call.
- CI/CD pipelines and registry hosting.
- Shared servers, user accounts and team roles.
- Docker Swarm.

## Existing tools and the gap

Every feature here exists somewhere except the joined map: none of the pages checked describes a graph that spans Docker and Kubernetes.

| Tool | Covers | Missing for this idea |
| --- | --- | --- |
| [Headlamp](https://kubernetes.io/blog/2026/07/13/kubernetes-dashboard-to-headlamp/) | Kubernetes on desktop or in-cluster, with a map view, several clusters, YAML editing and plugins | No mention of managing Docker containers |
| [Podman Desktop](https://developers.redhat.com/articles/2024/05/07/manage-containers-podman-desktop) | Docker, Podman and Kubernetes in one interface, including logs and terminals | Described as lists and detail pages, with no map (2024 article) |
| [Docker Desktop](https://oneuptime.com/blog/post/2026-03-20-portainer-vs-docker-desktop/view) | Local containers and a local cluster | Single user, no multi-cluster support |
| [Portainer](https://oneuptime.com/blog/post/2026-03-20-portainer-vs-docker-desktop/view) | Docker and Kubernetes through a server-side web UI | Aimed at servers and teams, not laptop development |

Headlamp and Podman Desktop are the two to beat. Use both for a week before writing code: if Headlamp’s map is enough on its own, a plugin for it is far less work than a new app.

## The infrastructure map

The map is the home screen: groups on the outside, resources inside, and a line for every relationship the app can prove or reasonably infer.

![Diagram: One map shows why web is down and what it depends on (Example map: a Compose project and a local cluster, joined)](images/chart-325c7b4d92e3befd.png)

+ Compose project: shop
  + api · Container
  + db · Container
  + db-data · Volume
+ kind cluster: dev · runs in container dev-control-plane
  + shop.local · Ingress
  + web · Service
  + web-7d9f · Pod, not starting
  + web · Deployment
  + web-env · ConfigMap, missing
+ :8080 · Host port
+ :80 · Host port
+ :8080 → api (Declared link)
+ api → db (Declared link)
+ db → db-data (Declared link)
+ :80 → shop.local (Declared link)
+ shop.local → web · Service (Declared link)
+ web · Service → web-7d9f (Declared link)
+ web · Deployment → web-7d9f (Declared link)
+ web-7d9f → web-env (Broken or missing)
+ web-7d9f → db: DATABASE\_URL names db (Inferred link)

In this example the pod fails because its ConfigMap is missing, and the dashed line warns that it also relies on a database outside the cluster.

### Where each link comes from

| Link | Source | Type |
| --- | --- | --- |
| Host port to container | Published ports | Declared |
| Container to network, volume, bind mount or image | Container inspect data | Declared |
| Container to its Compose project and the services it depends on | Compose labels | Declared |
| Workload to pod | Owner references | Declared |
| Service to pod | EndpointSlices | Declared |
| Ingress or Gateway route to service | Backend references | Declared |
| Pod to ConfigMap, Secret, PVC or node | Pod spec | Declared |
| Cluster node to Docker container | kind, k3d or minikube labels and names | Declared |
| App to app, by hostname | Environment variables and config that name another service | Inferred |
| App to app, by traffic | Observed connections, Linux first | Later |

Clicking a link shows the evidence for it. Inferred links are always dashed and can be dismissed, because a wrong line drawn with confidence is worse than none.

### Map features

| ID | Feature | What it does | Release |
| --- | --- | --- | --- |
| V1 | Live graph | Nodes appear, change colour and disappear as the engines report changes | M1 |
| V2 | Grouping | By Compose project, cluster, namespace, node or custom label; groups collapse into one node with a health summary | M1 |
| V3 | Side panel | Overview, logs, metrics, config, events and actions for the selected node | M1 |
| V4 | Search and filter | By name, type, status, label, image or port; non-matches fade | M1 |
| V5 | Problems only | Hides healthy resources and keeps what connects to each failure | M1 |
| V6 | Trace | Highlights everything upstream and downstream of a node | M1 |
| V7 | Saved views | Remembers layout, filters and pinned nodes per project | M1 |
| V8 | Table view | The same data as a sortable table, for large sets and for screen readers | M1 |
| V9 | Joined map | Docker and Kubernetes on one canvas, including cluster nodes that are containers | M3 |
| V10 | Resource overlay | Sizes or shades nodes by CPU, memory or disk | M5 |
| V11 | Export | PNG, SVG or Mermaid, with secret values always left out | M5 |
| V12 | Timeline replay | Scrubs back through recent changes to see what happened first | Later |

Replicas collapse into one node with a count once there are more than five. Layout stays put when a pod is replaced, because position belongs to the workload, not the pod.

## Docker features

Docker comes first because it needs no cluster, and it proves the map, log viewer and action flow that Kubernetes reuses.

| ID | Feature | What it does | Release |
| --- | --- | --- | --- |
| D1 | Engine connection | Finds Docker contexts automatically; shows engine version, API version and health; switches between engines | M1 |
| D2 | Containers | Status, health check, uptime, restart count, exit code, ports, environment, mounts and raw inspect JSON | M1 |
| D3 | Logs | Live tail, search, stdout/stderr filter, time range, download; merges all services of a Compose project | M1 |
| D4 | Live stats | CPU, memory against limit, network and disk I/O per container, and totals per project | M1 |
| D5 | Port finder | Every published port, its owner, and clashes with non-Docker processes | M1 |
| D6 | Lifecycle | Start, stop, restart, pause, kill, rename and remove; multi-select for bulk actions | M2 |
| D7 | Terminal | Shell into a container, with a choice of shell and user | M2 |
| D8 | Compose projects | Groups services; up, down, restart, pull and rebuild; shows dependency order; edits and validates the file | M2 |
| D9 | Images | Tags, size, layers, which containers use each one; pull with progress, tag, push and remove | M2 |
| D10 | Volumes | Size, which containers use each one, create and remove; unused volumes flagged | M2 |
| D11 | Networks | Members, IP addresses and aliases; create, remove, attach and detach | M2 |
| D12 | Disk cleanup | Space used by images, containers, volumes and build cache; previews exactly what a prune removes | M2 |
| D13 | Run a container | Form for image, ports, environment, mounts and limits, with the matching `docker run` and Compose output | M2 |
| D14 | Volume backup | Export a volume to an archive and restore it | M5 |
| D15 | File browser | Browse, download and upload files in containers and volumes | Later |
| D16 | Builds | Build from a Dockerfile, with step timing and cache hits | Later |
| D17 | Image scanning | Vulnerability results from a scanner installed locally, such as Trivy | Later |
| D18 | Remote engines | Connect over SSH using existing Docker contexts | Later |

**Behaviour that is easy to get wrong:**

- Removing a container never removes its volumes unless that is ticked separately.
- Compose actions need the original file. If its path no longer exists, the app offers only container-level actions and says why.
- A container in a restart loop shows its last exit code and last log lines, rather than flickering between states.

## Kubernetes features

The cluster view centres on workloads and why they are failing; less common resources get a generic view, so nothing is missing.

| ID | Feature | What it does | Release |
| --- | --- | --- | --- |
| K1 | Cluster connection | Reads kubeconfig, lists contexts with health and version, pins several at once | M3 |
| K2 | Workloads | Deployments, StatefulSets, DaemonSets, Jobs, CronJobs and pods, with ready counts and rollout state | M3 |
| K3 | Networking | Services, Ingresses, Gateway API routes and NetworkPolicies, with the pods each one reaches | M3 |
| K4 | Config and storage | ConfigMaps, Secrets (masked), PVCs, PVs and StorageClasses, with what uses them | M3 |
| K5 | Any resource | Generic list, detail and YAML for every type the cluster offers, including custom resources | M3 |
| K6 | Why is it broken? | Turns pod status, events and last logs into one plain explanation and a next step | M3 |
| K7 | Logs | Tail one pod or a whole workload; previous-container logs; follows pods as they are replaced | M3 |
| K8 | Events | Cluster timeline, filtered by namespace, object and severity | M3 |
| K9 | Scale and restart | Change replicas, rolling restart, pause and resume a rollout | M4 |
| K10 | Rollback | Revision history with a diff, and rollback to a chosen revision | M4 |
| K11 | YAML editor | Schema validation, diff against live, server-side dry run, then apply | M4 |
| K12 | Port forward | One click from a service or pod; reconnects when a pod is replaced; lists all active forwards | M4 |
| K13 | Terminal | Shell into a pod, and an ephemeral debug container when the image has no shell | M4 |
| K14 | Local clusters | Create, start, stop and delete kind, k3d and minikube clusters; load a local image into one | M4 |
| K15 | Nodes | Capacity, requests against allocatable, conditions; cordon and drain | M4 |
| K16 | Metrics | CPU and memory for pods and nodes when metrics-server is installed, with an offer to install it locally | M4 |
| K17 | Helm | Releases, values, history and rollback; install and upgrade from a chart | M5 |
| K18 | Access check | What the current user can and cannot do in each namespace | M5 |
| K19 | Autoscaling | HPA targets, current values and scaling history | Later |
| K20 | GitOps status | Argo CD and Flux sync state shown on the map | Later |

**Failures K6 must explain at launch:** ImagePullBackOff, CrashLoopBackOff, OOMKilled, unschedulable pod, failed readiness probe, missing ConfigMap or Secret, unbound PVC, and a Service with no ready endpoints.

Actions the user lacks permission for are shown disabled, with the missing permission named.

## Features across both engines

These connect the two halves, and they are where the app earns its place over two separate tools.

| ID | Feature | What it does | Release |
| --- | --- | --- | --- |
| X1 | Command palette | Jump to any resource or run any action from the keyboard | M1 |
| X2 | Show the command | Every action displays its `docker` or `kubectl` equivalent, ready to copy | M2 |
| X3 | Activity log | Local record of every change made through the app, with its result | M2 |
| X4 | Combined logs | Containers and pods side by side on one timeline | M3 |
| X5 | Notifications | Desktop alert when something you pinned crashes, runs out of memory or turns unhealthy | M5 |
| X6 | Compose to Kubernetes | Drafts manifests from a Compose project, listing what did not translate | M5 |
| X7 | Project profiles | Start or stop everything one project needs, across both engines | M5 |
| X8 | Cleanup assistant | Finds unused images, orphaned volumes, idle clusters and stale port forwards | M5 |
| X9 | Ask about this | Optional AI explanation of a failure, off by default; shows exactly what would be sent and removes secrets first | Later |
| X10 | Plugins | Third-party panels, node types and actions | Later |
| X11 | Terraform view | Planned and deployed resources from Terraform state, beside what is running | Later |

## Safety rules

The worst thing this app could do is delete the wrong data or change the wrong cluster, so friction rises with the damage an action can cause.

| Level | Examples | What the user sees |
| --- | --- | --- |
| Read | Logs, inspect, metrics | Nothing extra |
| Reversible | Stop, restart, scale | Runs on click; the result offers the reverse action |
| Change | Apply YAML, upgrade a chart, edit a Compose file | Diff and affected resources, then confirm |
| Destructive | Delete a volume, PVC, namespace or cluster; prune | List of what is lost, then type the resource name |

### Cluster protection

- Each context is marked **local**, **remote** or **protected** the first time it is opened. The app suggests a value and the user confirms it.
- The address alone is never trusted. A production cluster reached through a tunnel also looks like `127.0.0.1`.
- Remote contexts open read-only. Writing needs an unlock that lasts for the session.
- Protected contexts cannot be written to at all until the mark is changed in settings.
- The active cluster’s name and colour stay visible on every screen and in every confirmation.

### Security

- Access to the Docker daemon amounts to [root access on the host](https://docs.docker.com/engine/security/protect-access/), so the app’s own API is treated as equally sensitive.
- That API listens only on loopback, requires a random token per launch, and checks the Host and Origin headers. Without this, any website open in a browser could try to reach it.
- Secret values are masked until revealed one at a time. They never enter logs, exports or the activity log.
- Kubeconfig files can run external commands to sign in. The app shows that command and asks before the first run.
- There is no telemetry unless the user turns it on.

## Architecture

A small Go service talks to Docker and Kubernetes, and a TypeScript interface talks only to that service.

![Diagram: All engine access goes through one local core service (Architecture: interface, core service, and what it talks to)](images/chart-8abca04d3f4e897d.png)

+ User interface · React and TypeScript: map, side panel, logs, editor, command palette
+ Loopback HTTP and WebSocket, token required
+ Core service: one Go binary
  + Graph engine · Joins both engines into one set of nodes and links
  + Action planner · Builds the diff and applies safety rules before running
  + Local store · SQLite: layouts, settings, activity log, recent metrics
  + Docker adapter · Engine API, events, stats and log streams
  + Kubernetes adapter · List and watch for each resource type
  + Tool runner · Fixed commands only, never a raw shell string
+ Docker engines · Docker Desktop, WSL2, Linux
+ Clusters · Any kubeconfig context
+ Installed CLIs · compose, kind, k3d, minikube
+ User interface ↔ Core service: one Go binary
+ Docker adapter ↔ Docker engines
+ Kubernetes adapter ↔ Clusters
+ Tool runner ↔ Installed CLIs

The interface never touches the Docker socket or a kubeconfig, so every change passes through the same safety checks.

### Technology choices

| Part | Choice | Why |
| --- | --- | --- |
| Core | Go | Docker’s [official SDKs](https://docs.docker.com/engine/api/) are Go and Python, and Kubernetes’ Go client already handles watch recovery. One binary also runs inside WSL2. |
| Interface | React and TypeScript | Mature graph, terminal and code editor components |
| Graph | React Flow with ELK layout | Suits nested groups; swap to a canvas renderer only if the size target is missed |
| Storage | SQLite | One file and no server |
| Packaging | Opens in the browser for M1, desktop wrapper (Wails) from M2 | The map can be tested before spending time on installers |

The alternative is TypeScript throughout, using community Docker and Kubernetes clients in Electron. It is faster to start if Go is new to you, at the cost of a larger app and writing more of the watch recovery yourself.

### Data model

```typescript
type Node = {
  id: string;            // engine's own ID, changes when a resource is replaced
  layoutKey: string;     // stable: context/namespace/owner kind/owner name
  engine: 'docker' | 'kubernetes' | 'host';
  context: string;
  kind: string;          // container, volume, Pod, Service, port...
  name: string;
  group?: string;        // parent group ID
  status: 'ok' | 'pending' | 'warning' | 'failed' | 'stopped' | 'missing' | 'unknown';
  reason?: string;       // plain explanation when not ok
  labels: Record<string, string>;
};

type Edge = {
  from: string;
  to: string;
  type: 'exposes' | 'routes' | 'owns' | 'mounts' | 'uses' | 'joins' | 'runs-on' | 'calls';
  confidence: 'declared' | 'inferred' | 'observed';
  evidence: string;      // e.g. "env DATABASE_URL"
};
```

### Keeping the map live

1. On connect, the core lists everything and sends the interface a numbered snapshot.
2. It then follows Docker events and Kubernetes watches, sending only what changed, each with the next number.
3. If the interface sees a gap in the numbers, it asks for a fresh snapshot.
4. If a Kubernetes watch returns [`410 Gone`](https://kubernetes.io/docs/reference/using-api/api-concepts/), the core clears its cache, lists again and resumes.
5. If the Docker event stream drops, the core reconnects and lists everything again, since events may have been missed.

The engines are the only source of truth. Live state is never restored from disk, so the app cannot show a container that no longer exists.

### How an action runs

1. The interface asks for a plan. The core returns the equivalent command, the diff, the affected resources and the safety level.
2. For Kubernetes changes, the diff comes from a [server-side dry run](https://kubernetes.io/docs/reference/using-api/api-concepts/), which runs the cluster’s own validation without saving.
3. The user confirms, and the interface sends back the plan’s ID.
4. If the resource changed in the meantime, the core rejects the plan and builds a new one.
5. The core runs it, streams progress and records the result in the activity log.

### Compatibility

- **Docker:** negotiate the API version. Docker 29.10 offers [1.57 and accepts down to 1.40](https://docs.docker.com/engine/api/).
- **Kubernetes:** discover available types at connect time instead of hard-coding them.
- **Windows:** support Docker Desktop, and engines running only inside WSL2 by starting the core there. Translate file paths between the two for Compose projects.
- **Missing tools:** if kind, Helm or another CLI is absent, hide its actions and say what to install.

## Quality targets

These numbers are proposed starting points, to be adjusted once M1 is measured on a real machine.

| Area | Target |
| --- | --- |
| First useful map | Under 3 seconds with 50 containers |
| Change shown on the map | Under 1 second after the engine reports it |
| Map size | 500 visible nodes with smooth pan and zoom; larger sets open grouped |
| Core memory when idle | Under 200 MB with one cluster connected |
| Logs | 5,000 lines a second without freezing; older lines drop from memory, with a notice |
| Metrics history | 1 hour in detail, 24 hours summarised |
| Engine unavailable | Clear message and automatic retry; the rest of the app keeps working |
| Accessibility | Everything reachable by keyboard; status never shown by colour alone |

### Testing

- **Graph rules:** recorded Docker and Kubernetes responses checked against the expected nodes and links.
- **Real engines:** automated runs against Docker and a throwaway kind cluster, on the oldest and newest supported versions.
- **Failure lab:** a set of deliberately broken manifests, one for each failure that K6 must explain.
- **Recovery:** stop the engine, drop the network and sleep the laptop, then confirm the map matches reality.
- **Safety:** attempts to write to a protected cluster must fail in the core, not just in the interface.

## Build order

Five milestones, each usable on its own; do not start the next until the current one passes its test.

| Milestone | What you can do | Done when |
| --- | --- | --- |
| M1: See Docker | Live read-only map, logs, stats, port finder | You use it daily for two weeks instead of `docker ps` |
| M2: Manage Docker | Lifecycle, terminal, Compose, images, volumes, cleanup | A full project can be started, debugged and cleaned up without the command line |
| M3: See Kubernetes | Joined map, workloads, events, logs, failure explanations | All eight launch failures in the failure lab are explained correctly |
| M4: Manage Kubernetes | Scale, rollback, YAML, port forward, local clusters, metrics | A bad deploy can be found and rolled back from the map, and no write reaches a protected cluster |
| M5: Connect the two | Helm, project profiles, Compose to Kubernetes, notifications, export | One click starts everything a project needs across both engines |

**If M1 fails its test, stop or rethink.** The whole idea rests on the map being more useful than a list, and M1 is the cheapest way to find out.

### First slice of M1

1. Connect to the local engine and list containers, networks, volumes and published ports.
2. Turn that into nodes and links, and serve it as one snapshot.
3. Draw it, grouped by Compose project.
4. Add live updates from Docker events.
5. Add the side panel with logs and inspect data.

## Risks and open questions

The biggest risk is scope: this spec lists far more than one person should build before getting feedback.

| Risk | Response |
| --- | --- |
| Too many features, none finished | Hold to the milestone tests; “Later” items need a user asking for them |
| The map turns into a tangle | Group by default, offer problems-only and trace, cap visible nodes |
| Inferred links are wrong | Dashed style, visible evidence, one-click dismiss |
| Existing tools add a joined map | Recheck Headlamp and Podman Desktop before M3 |
| Windows and WSL2 differences | Test there from the first slice, not at the end |

### Decisions for you

1. **Go or TypeScript for the core?** This spec assumes Go.
2. **Standalone app or Headlamp plugin?** It assumes standalone, because a Kubernetes-only tool would lose the Docker half.
3. **Personal tool, open source or paid?** This changes how much installer, signing and support work is needed.
4. **Windows first?** It assumes Windows with WSL2, then Linux, then macOS.
5. **What is it called?** “Local infra console” is a placeholder.
