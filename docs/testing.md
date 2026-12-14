# Testing

How changes to the plugin are verified, from unit tests to the manual checks
on a real host. Contribution rules are in [CONTRIBUTING.md](../CONTRIBUTING.md).

## Test tiers

| Tier | Runs where | Proves |
| --- | --- | --- |
| Portable tests | macOS and Linux | `ComposeSupport` logic, the real idle-shutdown script against fake commands, and isolated shell fixtures. |
| macOS unit tests | macOS | The plugin library, including the forwarders and process lifecycle, against fakes for the host services. |
| Host checklist | A real `container` host, by hand | Machine creation, boot, forwarding, idle shutdown, and upgrades. |

The host checklist verifies the installed plugin against live services,
including XPC, VM boot and Docker in the guest.

## Running the tests

```bash
make test       # Swift tests followed by all four shell fixtures
make lint       # strict Swift lint and shell syntax checks
make stage      # build and stage the plugin
```

Or directly:

```bash
swift test
swift test --filter ComposeSocketForwarderTests
```

On Linux `swift test` builds only `ComposeSupport` and its tests. The
executable and the Apple client libraries require macOS. On macOS put
`socat` on `PATH` before testing. Two relay tests run the real shell bridge
and skip if `socat` is missing. The macOS CI job installs it.

To check that a failed wait or timeout ends capture with both output
writers still open, run the macOS regression with one Swift worker.

```bash
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --filter captureEndsWithBothWritersOpen
```

## What the targets cover

`Tests/ComposePluginTests` (macOS):

- Argument forwarding and plugin option validation.
- Environment and working-directory policy.
- Idle policy validation on reuse and separate CPU, memory and image checks on creation.
- Ownership verification and machine configuration checks.
- Both relays wait for startup confirmation. Tests cover abandoned starts,
  failed confirmation writes and preservation of binary payloads.
- Docker socket forwarding covers locking, replacement, probes, half-closes,
  delayed exit after output EOF, blocked pipe cleanup and draining.
- Port forwarding covers discovery, backoff, failure counting, binding rules,
  conflict detection, server-first replies, half-closed streams and watcher
  shutdown during creation, startup and reporting.
- Help rewriting, Bash command completion and shared Bash, Zsh and Fish suggestions.
- Process lifecycle tests cover startup failures, signal delivery during
  startup and stalled resizes, failed waits, withheld replies and bounded
  termination. I/O checks cover blocked stdin, shared flags, early pipe
  closure, failed host writes with idle guests and cancelled output drains.

`Tests/ComposeSupportTests` (portable):

- Ownership record encoding and storage.
- Cancellable reply waits.
- The real idle-shutdown script with a fake clock and activity probes.
  A clean control establishes the shutdown time. Activity, probe failures
  and last-moment changes must delay shutdown by a fresh idle interval.

## Shell tests

After Swift tests pass, `make test` runs these fixtures in order. Each uses
temporary files and can also be run directly.

| Script | Coverage |
| --- | --- |
| `scripts/test-install.sh` | Staged installation, paths with spaces, upgrades including `--replace`, foreign plugins, prefix checks and modes. |
| `scripts/test-mise.sh` | Wrapper registration and updates in a simulated mise installation. |
| `scripts/test-homebrew.sh` | Formula publication and archive checksum against a local Git tap. |
| `scripts/test-release.sh` | Version stamping and interrupted release recovery with local repositories and fake tools. |

Timing-sensitive tests inject fixtures and use short, bounded waits. Do not
add tests that depend on wall-clock sleeps to pass.

## Host checklist

Run this on an unmodified host with no existing `compose` machine, ideally
with an isolated `container` app root. Record the host's
`container system status --format json` output, including the server
commit, with the results. Run the parts that touch what you changed before
opening a pull request, and the whole list before a release.

Installation and discovery:

- Install under the reported external plugin directory. Confirm root help
  lists `compose`, `container compose --help` works, and `--completions`
  works, all without creating a machine.

Machine creation and Compose:

- From a project under the home directory, run the first `compose up -d`
  with the guest image absent from the local image store, so it is pulled.
  Inspect the native machine, the guest Docker version, and readiness
  diagnostics. Check machine-IP access for a wildcard publish. A guest
  loopback-only publish should answer only through the forwarder on the Mac.
- Run a second invocation concurrently with the first. Confirm exactly one
  machine and one ownership record.
- Exercise `exec api python --help`, `run db psql -h db`, `exec -T`,
  stdin-fed `-f - config`, large output, terminal resizing, Ctrl-C, SIGTERM,
  and pipeline exit codes. Diagnostic timeouts must not apply to forwarded
  user commands.
- Write data to a named volume, stop the machine, run Compose again, and
  confirm the data and both ownership markers persist.

Docker socket:

- With the machine stopped, run `container compose --socket-path`. It must
  print the endpoint quickly without booting the machine. Run it again
  against the running forwarder and confirm the machine stays stopped.
  Check exit status as well as the printed URL. In an isolated account,
  verify that a launch failure returns a nonzero status.
- Through that socket run `docker version` (which boots the machine),
  `docker run`, `docker exec` without `-i`, `docker exec -i` with piped
  input, a TTY exec, and `docker build`.
- Kill a `docker logs -f` client and confirm its guest `dial-stdio` relay
  exits.
- Restart the native services and confirm the next Docker command succeeds.

Published ports:

- Publish ports on `127.0.0.1` and on all interfaces, including one below
  1024. Check `127.0.0.1` and, where IPv6 is available, `::1`. An IPv6
  address conflict must release the matching IPv4 listener.
- Publish a port another program of the same user already holds, such as
  AirPlay's `5000`. It must be skipped, logged once, and left to the other
  program.
- Stop the container and confirm the host listener closes. Confirm the guest
  runs exactly one port watcher.
- Against a published port whose server stays silent, close a client and
  confirm its relay exits within about two minutes. Half-close a client
  instead and confirm the relay stays open. Confirm a server that replies
  and closes ends the client's read while the client's write side stays
  open, including for a port published only on `::1`.

Upgrade and replacement:

- Reinstall the plugin and run `--socket-path` while a `logs -f` stream is
  open. The new forwarder must take over the socket and ports, and the stream
  must continue until the old forwarder exits.
- Upgrade only the plugin and confirm the machine's contents are unchanged.
  Remove only the plugin files and confirm no machine or data is deleted.

Ownership and refusal:

- Restart the native services with no in-flight work and confirm ownership
  still verifies.
- Confirm that a machine without a record, a missing or corrupt record, and a
  missing token, a lost initialization marker, a changed home mount and a
  wrong guest token each produce a refusal instead of adoption,
  reconfiguration, or deletion.
- Confirm a pre-existing default machine stays the default. On an empty host,
  confirm and note that the host may select `compose` as default.

Idle shutdown:

- Follow the [configuration procedure](../README.md#configuration) with a
  short `idle-shutdown-seconds`. Restart the host services when safe and
  run a forwarded command. Confirm shutdown requires a full idle interval. Running containers,
  builds, pulls, pushes, Docker errors, and unreadable probes must all prevent
  shutdown. Repeat the procedure with `0` and confirm the policy is disabled.

## CI

The `CI` workflow runs `make test` on macOS and Linux and stages the macOS
plugin. The `Machine image` workflow builds and publishes the guest image.
Neither runs the host checklist, and a green run must not be presented as
having done so.

## Before a release

- `Package.resolved` is current for `Package.swift`.
- The digest pinned in `ComposeConfiguration.defaultImage` matches an image
  the `Machine image` workflow published from the same sources.
- The full host checklist has been run, with the host and compiler versions
  noted.
- `make package` produces an archive and checksum for the release
  architecture.
