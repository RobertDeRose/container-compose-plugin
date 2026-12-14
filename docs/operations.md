# Operations and recovery

Where the plugin keeps its state, what its refusals mean, and how to upgrade,
remove, and recover it without losing Docker data. The design behind these
rules is in [architecture.md](architecture.md).

## State locations

| What | Where |
| --- | --- |
| Ownership record | `<app-root>/plugin-state/compose/machine.json` |
| Initialization lock | Same directory as the record |
| Guest ownership token | `/etc/container/compose-plugin-owner` inside the machine |
| Idle timeout | `/etc/container/compose-idle-shutdown.env` inside the machine |
| Host Docker socket | `~/.local/run/docker.socket` |
| Forwarder lock and PID | `~/.local/run/docker.socket.lock` |
| Forwarder log | `~/Library/Logs/container-compose/docker-socket.log` |
| Installed plugin | Printed by `container compose --install-path` |

`container system status --format json` reports the application and installation
roots. Edit the [user configuration](../README.md#configuration), restart the
host services when safe and run a forwarded command to apply the idle policy.
The service refreshes its read-only configuration snapshot at startup.

## Refusals and what they mean

When the plugin cannot establish ownership, check the machine and record
together before taking action.

- **A `compose` machine exists but the plugin has no record of it.** The
  machine was created by something else, or the record was lost. The machine
  is left untouched. Inspect it with `container machine inspect compose` and
  decide whether its data matters before doing anything.
- **A record exists but the machine is gone.** The machine was deleted
  outside the plugin. The plugin will not silently create a new, empty
  Docker instance in its place.
- **The record cannot be read or decoded.** Check permissions and restore a
  known matching backup if available. The plugin treats only a missing file
  as absent.
- **Machine identity or home mount differs.** Compare `container machine inspect compose`
  with the recorded ID, image digest, username, UID and GID. The home mount
  must be read-write. Check that the host is using the expected app root.
- **The initialization marker is missing.** The plugin will not rerun user
  provisioning on an existing machine. Inspect the machine bundle and restore
  a consistent backup before retrying.
- **Guest ownership verification failed.** The guest marker may be missing,
  unreadable or different. Verify the guest is accessible and the original
  machine and record belong together. Do not manufacture a matching token.

In every case, back up the record and any data you need before repairing.
Do not edit the machine service's state file or delete backing containers to
make an error go away.

### After intentional machine deletion

Deletion leaves the plugin's ownership record behind. Once you have confirmed
there is no data to recover and no command is initializing a machine, move
`<app-root>/plugin-state/compose/machine.json` to a backup location. The next
forwarded command creates a fresh machine and record.

If a daemon crash leaves stale resources, use the host's own recovery
procedures. The plugin does not reconcile the machine service's state.

## Upgrading

After upgrading with Homebrew or mise, run `compose --help` through the
wrapper to register the selected version with the host. For manual installs,
rerun the installer from the new archive or rebuild from updated source.

```bash
./compose/install.sh
```

```bash
git pull
make install
```

Then replace the running forwarder:

```bash
container compose --socket-path
```

Replacing the executable leaves the machine, its Docker packages, the guest
token, and the plugin state unchanged. New CPU and memory defaults apply only
to machines created afterwards; change an existing machine with
`container machine set`. A new pinned guest image likewise affects only
machines created afterwards.

The forwarder started by an older build is replaced the next time
`--socket-path` or a Compose command runs. It releases the socket and ports
immediately and exits once its open connections finish.

## Stopping the forwarder

The lock file retains the last PID after exit. A different process can reuse
it. If the file is absent, there is no registered forwarder to stop. Otherwise,
check for an exclusive lock and identify the process with the file open.

```bash
lock="$HOME/.local/run/docker.socket.lock"
/usr/bin/perl -MFcntl=:flock -e '
    open my $file, "<", $ARGV[0] or die "$!\n";
    if (flock($file, LOCK_SH | LOCK_NB)) { print "No active owner\n"; exit }
    die "$!\n" unless $!{EWOULDBLOCK};
    print "Locked. Recorded PID ", scalar <$file>;
' "$lock"
lsof -nP "$lock"
```

Proceed only if the check says `Locked` and `lsof` shows a single process
with the same PID. Substitute that number in `ps -p <pid> -o command=`.
Confirm the executable is this plugin's `bin/compose` with the argument
`--serve-socket`. If any check fails, leave the process alone.

Select that verified process in Activity Monitor and choose **Quit**.
The forwarder releases the socket and ports first, then exits after existing
connections finish. A second termination signal interrupts those connections.

## Removing the plugin

1. Record the path printed by `container compose --install-path` while the
   host is running. Remove shell-profile entries for `DOCKER_HOST` and
   completions, and remove any mise `postinstall` hooks for this plugin.
2. [Stop the forwarder](#stopping-the-forwarder).
3. Remove the registration appropriate to your installation. Check the path
   and ownership before removing anything.

   - **Homebrew** — Run `brew uninstall container-compose-plugin` to remove
     the wrapper. Remove only the registration symlink if it points to the
     plugin's Homebrew `opt` directory. Do not follow it into its target.
   - **mise** — Remove the plugin tool entry from your mise configuration
     and uninstall `github:RobertDeRose/container-compose-plugin` with
     `mise uninstall`. Remove the copied plugin directory under each host
     version where it was registered. Look for `.container-compose-plugin`
     in `Payload/libexec/container-plugins/compose`.
   - **Archive or source** — Remove the recorded plugin directory after
     verifying it contains `.container-compose-plugin`.

The machine, Docker data and ownership record remain available for a later
reinstall. **`container machine delete compose` destroys the machine's Docker
data**, including volumes. If you deliberately delete it, follow the
[retained record procedure](#after-intentional-machine-deletion) before reuse.

## Machine resources

The machine is created with the defaults from `[plugin.compose]`. Afterwards
the native settings win:

```bash
container machine set -n compose cpus=8 memory=8gb
container machine stop compose
container compose ps
```

Changes apply on the next boot and affect every Compose project.

## Lock files

Do not delete the initialization lock while a Compose command is running.
A concurrent invocation could then lock a different inode and start a second
initialization. Leave the forwarder lock file in place too. Check the
[live holder](#stopping-the-forwarder) before stopping the service.
