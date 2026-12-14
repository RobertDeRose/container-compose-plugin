# Architecture

This document explains how `container compose` is put together and why it
makes the choices it does. Read it before changing machine handling, the
forwarders, or the guest image. The [README](../README.md) covers usage, and
[testing.md](testing.md) covers how changes are verified.

## Overview

The plugin runs Docker Compose unmodified inside one Linux VM that Apple's
`container` host manages. Three processes are involved:

| Process | Lifetime | Role |
| --- | --- | --- |
| `compose` CLI | One per `container compose` invocation | Prepares the machine, then runs `docker compose` inside it and relays its I/O. |
| Forwarder service | One per user, in the background | Serves the host Docker socket and mirrors published ports onto `localhost`. Started on demand by the CLI or by `--socket-path`. |
| `compose` machine | Persistent, booted on demand | A Debian guest running Docker Engine, Compose, and an idle-shutdown watcher. Owned by the host's machine service. |

Everything the plugin does goes through the host's public client libraries:
the machine API for create, inspect, boot, and stop; the process routes for
running programs in the guest; and the host's configuration loader for its
own settings. It never edits the daemon's state files, never replaces a host
service, and never deletes a machine.

## Source layout

| Path | Contents |
| --- | --- |
| `Sources/ComposePlugin` | The executable's entry point. Handles `--help` and `--version` itself, then runs `ComposeCommand`. |
| `Sources/ContainerCompose` | The plugin library. Everything below lives here unless noted. |
| `Sources/ContainerCompose/Compatibility` | The guest process client built on the host's process routes. |
| `Sources/ComposeSupport` | Portable code with no Apple dependencies: `OwnershipRecord` and `AsyncReply`. Builds and tests on Linux. |
| `machine-image` | The guest `Containerfile`, the idle-shutdown script, and its systemd unit. |
| `scripts` | Staging, installation, packaging, releases and [shell tests](testing.md#shell-tests). |
| `Tests` | `ComposePluginTests` (macOS) and `ComposeSupportTests` (portable). |

## A command, start to finish

1. The host's plugin loader finds `compose` under
   `<install-root>/libexec/container-plugins/compose` and executes it with
   the remaining arguments. `config.toml` next to the binary is the plugin
   manifest.
2. `ComposeCommand` parses the plugin's own options (`--completions`,
   `--install-path`, `--socket-path`, and the hidden `--serve-socket`).
   Everything after the first positional argument is captured for Compose and
   never reinterpreted, so a guest program's `--help` or `--socket-path` is
   passed straight through.
3. `ComposeEnvironment` settles the guest working directory and environment
   once, before the machine is touched. The current directory must be under
   the home directory, which the machine mounts at the same path; anything
   else fails without booting. Host variables are forwarded for Compose
   interpolation, but Docker connection settings, credential helpers, and SSH
   agent variables are dropped so the guest daemon is always the target.
4. `ComposeSocketLauncher` makes sure a forwarder is running, so published
   ports reach `localhost` even for users who never export `DOCKER_HOST`.
   A failure here is logged and the command continues.
5. `ComposeMachineManager.ensureReady` takes the initialization lock,
   creates or verifies the machine, boots it if needed, waits for its address
   and for Docker, applies the idle timeout, and releases the lock. See the
   next section.
6. `ComposeProcessRunner` runs `docker compose` as a guest process through
   the compatibility client, relaying stdin, stdout, stderr, terminal size,
   and signals, and returns its exit code. For exact help requests
   (`help`, `help <sub>`, `<sub> --help|-h`), `ComposeHelpOutput` rewrites
   `docker compose` to `container compose` on standard output as it streams.

The lock covers initialization only, so independent projects run
concurrently once the machine is ready. Native `container machine` commands
do not take part in it.

## Machine lifecycle and ownership

### Creation and boot

On first use the plugin creates a machine named `compose` from the guest
image pinned by digest in `ComposeConfiguration.defaultImage`, which the
host pulls from GHCR. CPU and memory come from `[plugin.compose]` in the
host's [TOML configuration](../README.md#configuration). Each preparation
reads the idle policy. Only when both the machine and its ownership record
are absent does the plugin validate CPU, memory and image settings and load
the system creation defaults. Use `container machine set` for later changes.

Boot goes through the existing machine API. One-time user initialization
runs only for a machine this invocation created. The readiness probe runs in
the plugin's own guest context, at the root of the guest filesystem with the
daemon environment only, so readiness never depends on the working directory
of whichever process happens to boot the machine.

### Initialization lock

`ComposeMachineInitializationLock` holds a file lock in the plugin's state
directory for the duration of create, verify, boot, and readiness. Two shells
running their first command at the same time therefore produce one machine.
Do not remove the lock file while an invocation is active: another
invocation could lock a different inode and bypass the serialization.

### Ownership record and guest token

The plugin needs to know that the `compose` machine is one it created,
without duplicating the machine service's state. `OwnershipRecord` stores
only identity: the machine ID, image digest, the user who created it, and a
random UUID. It deliberately omits running state, addresses, process lists,
timestamps, and default selection, all of which the native service owns. The
record lives at `<app-root>/plugin-state/compose/machine.json`.

The same UUID is written inside the guest at
`/etc/container/compose-plugin-owner`. `ComposeMachineOwnership` checks the
machine's immutable configuration against the record before boot, and the
guest token before anything that forwards a command or changes idle
settings. Matching configuration alone never grants adoption; the token must
match too. Reading the token from a stopped machine requires booting it, but
no workload or policy change happens first.

Creation timestamps are not used for identity because the host reports the
creation time differently before and after a daemon restart. The token is
collision protection against look-alike machines, not a security boundary
against the same user or guest root.

Anything ambiguous is an error rather than a repair: a machine with no
record, a record with no machine, a corrupt record, a mismatched token, or a
crash between creation and writing both markers. The plugin never adopts,
reconfigures, or deletes a machine on its own. [operations.md](operations.md)
describes what an operator does in each case.

### Default machine

The host has no option to create a machine without making it the default
when none exists. On an empty host the `compose` machine may therefore
become the default. The plugin accepts and reports that rather than editing
daemon state afterwards.

## Running programs in the guest

`ComposeProcessClient` uses the host's create, start, wait, kill and resize
routes. It transfers each guest handle to XPC and closes the local originals,
including on partial failure. `AsyncReply` ignores late replies. Cancelling
a wait ends the local request without undoing the remote operation.

The caller chooses the process lifetime.

- **Forwarded commands** have no execution deadline. `ComposeProcessIO`
  buffers signals during startup and forwards them once startup succeeds.
  A failed start releases the signal sources and preserves the startup error.
  Terminal resizing runs separately so a pending resize cannot delay
  signal forwarding or the guest exit wait. The CLI ignores SIGPIPE locally and
  treats a downstream reader closing early as a normal end of that stream.
  Other host write errors close the affected stream and trigger termination
  if the guest is still running. The first write error is preserved even if
  the guest exits successfully or the other stream stalls.

  Guest exit or the first write failure starts a three-second drain deadline.
  Success requires a confirmed exit and completion of every output stream.
  Cancellation during the drain fails the command.

  A dedicated thread copies stdin with the same interruptible poll loop as
  the relays. Cleanup wakes and joins it even if the guest input pipe is
  full. Only then does the CLI undo nonblocking mode if it enabled it,
  preserving other flags shared with the launcher.
  Cancellation or a failed start or wait triggers
  `ProcessCancellationController`. The caller waits
  for SIGTERM, a two-second grace period and SIGKILL unless exit is confirmed.
  Each signal request has a five-second reply deadline. Only a successful
  process wait confirms exit.
- **Captured diagnostics** allow 1 MiB per output stream. Process creation
  has its own 60-second XPC deadline. The capture timer then covers startup,
  exit and draining both streams. It defaults to five seconds. Each Docker
  readiness probe gets 500 ms, shell scripts default to ten seconds and user
  initialization gets 120 seconds. Dedicated threads drain stdout and
  stderr so blocking reads leave Swift workers free to run the process
  wait and timer. A failed wait ends capture even if the streams remain
  open. On failure or cancellation the runner closes the readers and
  requests SIGKILL once without waiting for delivery.
- **Relays and the port watcher** share `ComposePipedProcess`. Each gets a
  fresh client and two pipes. The socket and port relays wait for a `GO` line
  on stdin before connecting. The host sends it after the runtime confirms
  startup and before copying any client bytes. The guest shell consumes
  that line, so a server can speak first and the payload stays intact.
  The watcher needs no startup message.

  If startup or confirmation fails, the plugin closes both local pipe ends
  before attempting bounded termination. Even if both signals arrive too
  early, a late relay sees EOF and exits without opening its target.

If a host service stops responding entirely, the plugin can stop waiting but
cannot prove the guest process is gone. Inspect or stop the machine after
such a failure.

## The forwarder service

`ComposeForwarderService` is the background process behind `--socket-path`.
It runs `ComposeSocketForwarder` and `ComposePortForwarder` as peers and owns
what they share: a `ComposeMachineSession` that caches the machine's backing
container and serializes preparation, a connection count, and the
drain-and-exit sequence.

### Launch and replacement

Host discovery contacts the API server. `ComposeSocketLauncher` then probes
`~/.local/run/docker.socket`. It starts `compose --serve-socket` if needed,
replacing a different build only when the lock identifies its owner. A
listener without a recognized owner is left alone. The forwarder holds an
exclusive `flock` and removes only stale sockets. The background watcher
checks machine state without booting a stopped guest.

`--socket-path` prints the endpoint even when startup fails and returns a
nonzero status in that case. Plugin help, version, completion and installation
queries bypass the launcher. A forwarded command logs a launcher failure and
continues.

On SIGTERM the service stops accepting on both forwarders and releases the
lock. Accepted connections register synchronously before their callbacks
return. Only once both accept queues have stopped can a zero count trigger
exit. Existing streams can finish while a replacement starts. A second
signal forces immediate exit.

### Docker socket

After startup confirmation the guest shell replaces itself with
`docker system dial-stdio`, which talks to `/etc/docker/docker.sock`.
Each guest process uses a fresh XPC connection so an API server restart
does not break later connections. `ComposeGuestBridge` copies between the
client socket and the guest process's stdin and stdout pipes.

Pipes, not the socket itself, are passed as the guest's stdio because of
half-closes. The runtime turns a closed stdin pipe into EOF in the guest, but
not a half-closed socket, and Docker clients half-close hijacked streams:
`exec` without `-i` does so immediately and then waits for the stream to end,
which would hang. With pipes, client EOF closes the guest's stdin, and guest
output EOF shuts down the client's read side.

The machine boots on the first request, not when the forwarder starts, and
preparation waits for the client's first byte. A connection that closes
without sending anything, such as the `--socket-path` liveness check, is a
probe and never boots the machine. The first real connection, or a retry
after process creation fails because the machine stopped, runs the normal
initialization path once for all waiting connections.

The bridge polls for disconnects on quiet streams such as `events`.
A lost client, failed response or failed process wait starts bounded
termination. A guest that closes stdin may still send a response. When
guest output ends first, the bridge stops probing before closing the socket's
write side. It allows two seconds for the exit reply before starting termination.

After exit or escalation, the bridge allows up to three seconds for output
to drain. Both copy workers use nonblocking I/O and poll a shared wake pipe.
Closing the pipe wakes either worker even when guest stdin is full or a guest
writer remains open. The bridge joins both workers before releasing the socket.

### Published ports

The forwarder mirrors published TCP ports onto macOS loopback. Guest
loopback publishes work through the relay. Direct machine-IP access requires
a publish on that interface or a wildcard address.

Discovery (`ComposeGuestPortSource`) runs one long-lived watcher process in
the guest per machine boot. It reads the `-host-ip` and `-host-port` of each
`docker-proxy` command line every two seconds and prints the list at start,
on each change, and every 30 seconds. Reading processes rather than the
Docker API matters twice over: a Docker API connection counts as activity
for idle shutdown, and the runtime keeps a record of every exec process until
the machine stops, so one watcher per boot is far cheaper than one exec per
poll. Neither the ownership check nor the watcher boots a stopped machine.

While the machine is stopped the forwarder rechecks it at intervals that
double from 2 to 30 seconds, and immediately when the CLI or a Docker
connection nudges it. A watcher that cannot start, exits without reporting,
goes silent for 75 seconds, or whose wait fails counts as a failed check.
Listeners stay open until three checks in a row fail or the machine is known
to be stopped, so a transient error never drops working forwards. Shutdown
wakes the watcher even while it is reporting normally. The forwarder closes
the watcher's stdin before requesting SIGKILL so EOF can stop the watcher
if the signal fails. If shutdown arrives during process creation, the
forwarder closes both pipes and skips startup. If the start request is
already in flight, the forwarder closes both pipes when it returns and
requests termination without accepting any reports.

Binding rules:

- The listener binds `127.0.0.1` and tries `::1`. It keeps IPv4 alone when
  IPv6 is unavailable. A conflict on either address skips the entire port.
  When a loopback bind below 1024 is refused, it binds the wildcard address
  and closes connections from non-loopback peers.
- Listeners use `SO_REUSEADDR` so a restarted forwarder can rebind ports with
  connections still in TIME_WAIT. On macOS that option also lets a
  loopback bind overlap another socket's wildcard bind, silently splitting
  `localhost` traffic. The kernel refuses the overlap for other users, so the
  forwarder checks only this user's sockets, listing them with `libproc`
  (`proc_listpids`, `proc_pidfdinfo`) and skipping any port already held at
  a loopback-covering address. It never probes by connecting, which the
  other program would see. `netstat` is not usable: without Apple's private
  network-statistics entitlement the kernel returns an empty table.
- Skipped ports are logged once and retried on every watcher report.

Each accepted connection is relayed by a small `bash` script in the guest,
over process stdio, not over the machine's network address. The host cannot
always reach that address (a firewall can block the vmnet bridge), and a port
published on `127.0.0.1` in the guest is only reachable from inside anyway.
After startup confirmation the script opens the connection with `/dev/tcp`
and starts two `socat -u` processes. One copies stdin to the server and
shuts down its sending side at the client's EOF. The other copies the
server's response to stdout. The script exits when
the server-to-client copy ends, because the runtime closes the host's output
pipe only on process exit. A single `socat` cannot do this: it either waits
for both directions, holding a close-delimited reply open, or exits a timeout
after the first EOF, cutting off a half-closed client's reply. A wildcard
publish is reached on the guest loopback; a port bound to several addresses
tries IPv4 loopback, then `::1`, then the lowest other address.

A TCP client sends the same FIN for a full close and a half-close, so the
zero-length `send` check cannot tell them apart at first. Accepted
connections enable TCP keepalive (10 seconds idle, three probes 5 seconds
apart). A fully closed client's socket expires after FIN_WAIT_2, the next
probe is reset, and the check fails with `EPIPE`, so a silent server does
not keep the relay alive. A half-closed client still answers probes and its
relay stays open.

## Idle shutdown

`machine-image/container-compose-idle-shutdown` runs as a systemd service in
the guest and powers the machine off through systemd after Docker has had no
running containers for the configured period. It treats a connected Docker
API client (a build, pull, or push in progress, visible in `/proc/net/unix`)
as activity, and a failed probe resets the timer rather than risking a
mistaken shutdown. The interval is sampled, so the timeout is a floor, not a
deadline, and a final recheck narrows but does not eliminate the window for
a client arriving at the shutdown boundary.

The timeout lives in `/etc/container/compose-idle-shutdown.env` in the
guest. The image ships with the policy disabled (`0`). After the
[host configuration is refreshed](../README.md#configuration), a forwarded
command checks ownership, updates a changed timeout and restarts the watcher.
A failed restart restores the previous file so a later invocation can retry.
Any running application container counts as activity.

## Guest image

`machine-image/Containerfile` builds a Debian image with pinned versions of
Docker Engine, the Compose and Buildx plugins, systemd, and `socat` for the
relays. It enables `docker.service` and the idle-shutdown service, masks
units that need host-only devices or login sessions, and moves the daemon
socket to `/etc/docker/docker.sock` with a symlink at the usual path. It
declares no `VOLUME` for `/var/lib/docker`: the machine's root filesystem is
persistent across stop and boot. Docker commands can still remove resources.

The `Machine image` workflow builds `linux/arm64` images on branch runs and
publishes them to GHCR with a `sha-` tag using the first 12 commit characters.
The default branch also publishes `edge`. Use the digest from the run summary
to update the plugin pin. A `v*` release applies the version and `latest` to
the pinned digest without building an image or creating a new commit tag.
`CONTAINER_COMPOSE_MACHINE_IMAGE` overrides the pin only for creation.

## Deliberate boundaries

The plugin stays a client of an unmodified host. It does not:

- read or edit the machine service's `state.json`, or change which machine is
  the default;
- adopt, repair, or delete a machine, or reconcile orphans after a daemon
  crash;
- install DNS configuration or per-project aliases; the host's existing
  `machine` DNS domain covers `compose.machine`;
- monitor or stop Apple's native builder;
- reuse the host's Docker configuration, credential helpers, or SSH agent;
- forward UDP or relay connections from non-loopback peers.

## Upstream interfaces

`Package.swift` pins the `apple/container` revision and exact versions of
the other dependencies; `Package.resolved` records the full graph. The plugin
relies on these upstream pieces at that revision:

- `Sources/ContainerPlugin/PluginLoader.swift`: external plugin discovery.
- `Sources/ContainerPlugin/PluginFactory.swift`: manifest and executable layout.
- `Sources/Services/MachineAPIService/Client/MachineClient.swift`: machine operations.
- `Sources/Services/ContainerAPIService/Client/ClientProcess.swift`: process routes.
- `Sources/Services/MachineAPIService/Server/MachinesService.swift`: default-machine policy.

Moving the pin is a compatibility change. Rebuild, run the unit tests, and
repeat the host checklist in [testing.md](testing.md) against a host at the
new revision.
