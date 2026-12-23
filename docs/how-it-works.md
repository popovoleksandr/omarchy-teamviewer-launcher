# How it works

These are notes from diagnosing incoming TeamViewer connections on Omarchy on 2026-09-23 and 2026-09-25. Paths and versions are from that machine; see the Tested section of the README.

## How TeamViewer starts a remote session on Linux

1. `teamviewerd` is a root system service. It gets the incoming connection from TeamViewer's router.
2. It needs a per-user **desktop helper**, `/opt/teamviewer/tv_bin/TeamViewer_Desktop`, running inside the user's graphical session to capture the screen and inject input.
3. To start the helper, the daemon looks for the user's **session D-Bus**. If it finds the bus, it calls `StartServiceByName("com.teamviewer.TeamViewer.Desktop")` on it. D-Bus then starts the helper with the session's activation environment (`WAYLAND_DISPLAY`, `XDG_CURRENT_DESKTOP`, `HYPRLAND_INSTANCE_SIGNATURE`, …).
4. The helper chooses a screen backend, connects back to the daemon on `127.0.0.1:5939`, runs the password check, and streams the screen.

Each of the first three problems below breaks one of these steps. The fourth comes with every TeamViewer update.

## Problem 1: "session bus not found"

Daemon log:

```
LaunchDesktopProcess: session bus not found, Errorcode=11
CreateProcess '/opt/teamviewer/tv_bin/TeamViewer_Desktop' as user … marked with 'TV_SPAWNED'
```

When the bus isn't found, the daemon starts the helper itself, inside its own system-service cgroup. The helper can't match itself to a login session and quits (`GetOwnProcessSession: No session found!`). The client waits at "Connecting to partner…" forever.

**How TeamViewer finds the bus.** A gdb syscall trace of `TeamViewer_Desktop` showed the lookup. The daemon uses the same code, and its binary contains the same name list.

1. Get the logind session leader, here `sddm-helper` (`loginctl show-session <id> -p Leader`). Under greetd it is greetd's session worker, `greetd --session-worker`.
2. Read `/proc/*/stat` for every process to build the parent/child tree.
3. Among the leader's descendants, look for a process whose name is on a built-in list: `plasmashell`, `plasma-desktop`, `kwin_x11`, `kwin_wayland`, `startplasma-wayland`, `openbox`, `gdm-wayland-session`, `gnome-session`, `gnome-session-binary`, `cinnamon`, `cinnamon-session`, `xfce4-session`, `lxsession`, `dbus-daemon`, `wayfire`, `labwc`, `sway`, …
4. Read `DBUS_SESSION_BUS_ADDRESS` from that process's `/proc/<pid>/environ`.

**Why Omarchy fails.** uwsm starts Hyprland as a systemd **user** unit (`wayland-wm@hyprland.desktop.service` under `user@1000.service`). The login session's scope ends up holding only the launcher chain:

```
session-1.scope
├─ sddm-helper … --start "uwsm start -g -1 -e -D Hyprland hyprland.desktop"
├─ sh /usr/lib/uwsm/signal-handler.sh wayland-session-envelope@hyprland.desktop.target
└─ systemctl --user start --wait wayland-session-envelope@hyprland.desktop.target
```

None of those names is on the list. Hyprland, the real session `dbus-daemon`, and every app live under `user@1000.service`. `Hyprland` isn't on the list either.

Things tested that did **not** help:

- Replacing dbus-broker with `dbus-daemon-units`, as TeamViewer's knowledge base suggests. The real bus daemon is then called `dbus-daemon`, but it still sits outside the tree.
- A `dbus-daemon` started with `systemd-run --user` that had `XDG_SESSION_ID=1` and `DBUS_SESSION_BUS_ADDRESS` in its environment. Environment variables don't count; only ancestry does.

**Fix.** The login manager runs a shell inside the session tree before it starts the session, and that shell reads the login profile.

SDDM runs every Wayland session through `/usr/share/sddm/scripts/wayland-session`. That script re-executes itself as a *login shell* of the user's shell (`bash --login`), so `~/.bash_profile` runs **inside** the session tree, as a child of `sddm-helper`. At that point the environment from PAM already holds `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/<uid>/bus`.

greetd, which replaced SDDM as Omarchy's login manager in Omarchy 4.6 (`omarchy-settings` 4.6.0), runs the session command as `/bin/sh -c '[ -f /etc/profile ] && . /etc/profile; [ -f $HOME/.profile ] && . $HOME/.profile; exec <command>'` (its `source_profile` setting, on by default). That `sh` is a child of greetd's session worker, the session leader, and execs into Omarchy's `login-session`, then uwsm. It reads `~/.profile` with `/bin/sh` whatever the user's shell, so a checkout puts its block there under greetd. `~/.bash_profile` isn't read at all.

The profile block starts `omarchy-teamviewer-bus-placeholder` in the background. The package does the same from `/etc/profile.d/omarchy-teamviewer-launcher.sh` instead: a login shell reads `/etc/profile`, which sources `/etc/profile.d/*.sh`, before `~/.bash_profile` (on Arch, zsh reads `/etc/profile` through `/etc/zsh/zprofile`). That script starts the placeholder only for users whose D-Bus override (below) is in place, so installing the package changes nothing for anyone who hasn’t run `omarchy-teamviewer-launcher enable`. That script `exec`s a real `/usr/bin/dbus-daemon` that listens on its own unused socket, so its process name is `dbus-daemon` and its parent is the login shell. TeamViewer finds it, reads the real bus address from its environment, and from then on talks to the real bus.

Details:

- The block checks that its parent process is `sddm-helper` or `greetd`, so it does nothing in terminals, SSH or TTY logins. greetd also runs the login screen itself as the `greeter` user, through the same `sh`; that user has no D-Bus override, so nothing starts there.
- `setsid` must not be used: it would move the process out of the tree.
- uwsm's `signal-handler.sh` waits only for its own `systemctl` child, so the extra child doesn't hold up logout. When the session ends, logind stops the scope and the placeholder with it.

## Problem 2: RemoteDesktop portal

Once the bus is found, the helper starts through D-Bus and the password check succeeds. Then the helper log shows:

```
DesktopMainLin: FreedesktopPortal SPI created
RemoteDesktopPortal error: calling method CreateSession on interface org.freedesktop.portal.RemoteDesktop failed:
  DBus: 'org.freedesktop.DBus.Error.UnknownMethod' (No such interface "org.freedesktop.portal.RemoteDesktop" …)
FreedesktopPortalScreenPlatformInterface: invalid state (2)
tvpipewirespi::ScreenGrabMethodPipeWire::…: Could not start streaming because no stream buffers are available.
```

TeamViewer's portal backend requires the **RemoteDesktop** portal, which combines screen sharing and input. `xdg-desktop-portal-hyprland` 1.4.1 implements only `Screenshot`, `ScreenCast`, `GlobalShortcuts` and `InputCapture` (see `/usr/share/xdg-desktop-portal/portals/hyprland.portal`). The session never starts, and the partner waits for a local confirmation that is never shown.

`TeamViewer_Desktop` also contains a **wlroots backend** (`tvwlrootsspi`). It uses `zwlr_screencopy_manager_v1` for capture and `zwlr_virtual_pointer_manager_v1` and `zwp_virtual_keyboard_manager_v1` for input, and Hyprland supports all of them. In the binary, the strings `XDG_CURRENT_DESKTOP`, `XDG_SESSION_DESKTOP` and `wlroots` sit next to each other, which suggests the backend is chosen from those variables. Setting `XDG_CURRENT_DESKTOP=Hyprland:wlroots` for the helper alone was tested and switches it over:

```
DesktopMainLin: WLRoots SPI created
```

**Fix.** A per-user D-Bus service file, `~/.local/share/dbus-1/services/com.teamviewer.TeamViewer.Desktop.service`, takes priority over TeamViewer's copy in `/usr/share/dbus-1/services/`. Its `Exec=` points at `omarchy-teamviewer-desktop`, which appends `wlroots` to `XDG_CURRENT_DESKTOP` and then runs the real helper. No other app sees the changed variable. The `Exec=` line runs the wrapper through `/bin/sh -c` and falls back to `/opt/teamviewer/tv_bin/TeamViewer_Desktop` when the wrapper is missing, so removing the package without running `disable` leaves TeamViewer as it was, not broken.

**Under greetd: the desktop name logind recorded.** Omarchy 4.6's greetd setup broke this fix again: the helper logged `TeamViewerDesktop started: … desktop=Hyprland` and `FreedesktopPortal SPI created`, even though its `XDG_CURRENT_DESKTOP` was `Hyprland:wlroots`. Under SDDM the same line had said `desktop=`. The disassembly of TeamViewer 15.83.3 shows how the backend is picked (`TeamViewer_Desktop` at `0x5f9dd2`):

1. Take the desktop name of the helper's own logind session: logind's `Desktop` property, the `desktop=` in that log line.
2. If it isn't empty, use the wlroots backend only if it contains `labwc`, `wayfire` or `sway`. Hyprland hasn't been built on wlroots since 0.42 and isn't on that list.
3. Only if it is empty: use wlroots if `XDG_CURRENT_DESKTOP` contains `wlroots`, otherwise check `XDG_SESSION_DESKTOP` against the same list.

SDDM's Omarchy session file has no `DesktopNames`, so logind recorded no desktop name, and step 3 found the `wlroots` the wrapper adds. Omarchy's greetd PAM service, `/etc/pam.d/omarchy-login`, sets `XDG_SESSION_DESKTOP=Hyprland` (from `/usr/share/omarchy/default/splash/login-session.env`) before `pam_systemd` registers the session, so logind records `Desktop=Hyprland`. logind has no method to change it afterwards, and the helper reads it from logind over the system bus, so no variable the wrapper sets can override it.

**Fix under greetd.** `enable` adds a marked block to `/etc/pam.d/omarchy-login`, right before `session include greetd`, whose stack runs `pam_systemd`:

```
session   optional                    pam_env.so conffile=/etc/security/omarchy-teamviewer-launcher.conf readenv=0
```

That file holds only `XDG_SESSION_DESKTOP`, a name with no value, which `pam_env` unsets. logind then records no desktop name, as under SDDM. Apps still see `XDG_SESSION_DESKTOP=Hyprland`, because Omarchy's Hyprland config sets it (`default/hypr/envs.lua`). `/etc/pam.d/omarchy-login` is a backup file of `omarchy-settings`, so updates keep the block and put a changed upstream version in a `.pacnew` instead. The block applies to every user of the PC, since the PAM service is shared; it only takes the desktop name off logind's record. It takes effect at the next login, and `disable` removes it.

## Problem 3: fractional scaling

With the wlroots backend the session starts, but every frame is rejected:

```
WLRScreenCopyFrame: Unsupported shared memory buffer (format: 0, size: 3840x2160, expected size: 3072x1728), grabbing failed
ScreenGrabMethodWLRoots: grab failed for output with monitor id 0
Desktop grab failed.
```

The screencopy buffer is in physical pixels, 3840×2160. TeamViewer expects the monitor's logical size, 3840/1.25 × 2160/1.25 = 3072×1728, and throws away anything else. Setting the monitor to scale 1 during a live session fixed it immediately:

```
Desktop: Grabbed screen is ok.
Desktop grab succeeded.
```

**Fix.** Before starting the helper, `omarchy-teamviewer-desktop` saves every monitor whose scale isn't 1 to `$XDG_RUNTIME_DIR/omarchy-teamviewer-scales.json`, then switches it to scale 1 at the resolution that keeps its logical layout: the monitor's size divided by its scale, so 3072×1728 for 3840×2160 at 1.25 and 1920×1080 at 2. The mode is chosen in this order:

1. A listed mode (`availableModes`) of exactly that size.
2. Otherwise, that size as a custom mode. Hyprland tries it with an atomic test commit. On the test PC (NVIDIA RTX 5070, 4K HDMI monitor), the commit fails with `Invalid argument` for 3072×1728, most likely because the driver or the monitor accepts only the modes the monitor lists.
3. If that's refused, the closest listed mode with the same aspect ratio (2560×1440 on the test PC). Hyprland falls back on its own when a custom mode is refused, and on the test PC it picked the same mode, so the wrapper only sets it when Hyprland chose something else.

At scale 1 the screencopy buffer and the logical size are the same whatever the resolution, so TeamViewer accepts the frames. The wrapper changes the monitor the same way Omarchy's own `omarchy-hyprland-monitor-scaling` does: `hyprctl eval 'hl.monitor({…})'`, or `hyprctl keyword monitor` on a `hyprland.conf` setup. When the helper exits, the saved values are restored. `--restore` does the same by hand.

**Locked screen.** Omarchy's lock turns the displays off (DPMS) a few seconds after locking. Hyprland answers `ok` to a mode change for a display that is off but applies it only when the display comes back on. Until then TeamViewer rejects every frame, and the partner can't see the lock screen to type the password. Even at scale 1, Hyprland draws nothing on a display that is off, so the helper waits for its first frame and the partner stays at "waiting for partner to confirm the request". So whenever a display is off, the wrapper turns the displays on first, whatever the scale, and its two-second check turns them on again if the lock blanks them mid-session (5 s after each key press on the lock screen). When the session ends and the screen is still locked (`omarchy-hyprland-session-locked`), it turns them off again, because the lock would otherwise wait for a key press.

**Mid-session changes.** Anything that sets a monitor up again puts its configured scale back: a config reload, the monitor dropping off HDMI and reconnecting, or a switch that didn't take. TeamViewer then rejects frames until the monitor is at scale 1 again, and it picks up again once the monitor is back at scale 1. The wrapper checks every two seconds while the helper runs and switches any scaled monitor back, adding monitors it hasn't seen yet to the saved state. It logs only changes. When the helper exits, it waits for that check to stop before restoring, so nothing is switched again after the restore.

The helper is also started as soon as a connection arrives, before the password check, so the resolution changes for failed attempts too.

**Overlapping helpers.** teamviewerd starts a new helper once it has given up on the previous one, and retries about every 12 seconds while starts fail. The previous helper can still be running then. On 2026-10-03 one never exited. A retry failed because the helper before it was still shutting down. Its wrapper then restored scale 2 and turned the displays off (the screen was locked), just as the next helper started capturing. Hyprland held the mode change back while the displays were off, so the new wrapper still saw scale 1 and didn't step in, and the capture got no frames. When the partner disconnected 17 minutes later, that helper ignored the daemon's request to stop. It kept TeamViewer's lock, `$XDG_RUNTIME_DIR/TeamViewer_desktop_1.lock`, so for five hours every new helper logged `Cannot acquire lock … locked by other process` and quit after a few seconds. Each of those retries switched the display back and forth. Two changes in the wrapper prevent this:

- Every wrapper holds `$XDG_RUNTIME_DIR/omarchy-teamviewer-desktop.lock` shared while its helper runs, and restores only if it can take the lock exclusively. Only the last wrapper to exit restores the modes or turns the displays off, and a new wrapper waits for a restore in progress before it switches.
- Before starting its helper, the wrapper ends any older `TeamViewer_Desktop` of the same user: SIGTERM, then SIGKILL after three seconds, because a stuck helper ignores SIGTERM. teamviewerd has already given up on it, so no session depends on it.

**Displays already at scale 1.** Up to 1.0.2 the wrapper turned the displays on only when a monitor that still needed switching was off. On 2026-10-04 a session at 00:34 was still running when the screen locked at 00:40. Its helper never exited after the session, so its wrapper never restored, and the monitor stayed at scale 1. The partner's next two connections, at 00:43 and 00:55, found the screen locked, the display off and nothing to switch. The wrapper did nothing, and the helper logged `DesktopThread started` but no grab. On the phone, "waiting for partner to confirm the request" never went away. The helper from 00:55 then logged `first fullscreen grab time in ms = 29313930`: its first frame came 8 hours later, when the display woke at 09:03. Until then, its wrapper kept the monitor at scale 1. Turning the displays on doesn't depend on scale any more.

**No display at all.** The test PC's LG drops off HDMI while it's asleep. With the lid shut and the laptop panel turned off, Hyprland then has no display, only its FALLBACK placeholder. On 2026-10-04 a connection at 20:20 found it that way. The wrapper had nothing to switch or turn on and logged nothing. The helper's first frame came at 21:49, when someone at the PC woke it, and the partner had disconnected at 20:56. Omarchy's clamshell check (`omarchy-hyprland-monitor-clamshell`) turns the panel on when the lid is shut and `/sys/class/drm` shows no external monitor connected, but it runs only on a wake or a lid event. With no display, the wrapper now runs it too, then carries on with the panel like any other monitor. The panel stays on after the session, as Omarchy leaves it, and the next wake check turns it off once the external monitor is back.

**Laptop panel in clamshell mode.** On wake, Omarchy's clamshell handling (`omarchy-hyprland-monitor-clamshell`) reloads Hyprland. That can turn a lid-closed laptop panel on for a moment. The wrapper's two-second check can catch the panel then and save it with the other monitors. Restoring its mode later would turn the panel on again, with the lid shut and in the same place as the external monitor. So restoring skips monitors that are disabled by then.

## Problem 4: an old daemon after a TeamViewer update

On 2026-12-23 an update took TeamViewer from 15.84.7 to 15.85.6. The next connection hung, then dropped. Daemon log:

```
StartServiceByName: Starting com.teamviewer.TeamViewer.Desktop
IpcInitConnection::Received_Control_InitIPC: version incompatible, process: 862403, version: 15.85.6
```

Helper log:

```
Received Control_DisconnectIPC processtype=1, reason=8 IncompatibleVersion
InterProcessBase::HandleRetryTimer(): Retry IPC failed. Neither SHM nor TCP worked
```

The daemon was still the 15.84.7 process from boot. It starts the helper from the files on disk, by then 15.85.6, and refuses it when it connects back. TeamViewer's own setup script stops the daemon, the GUI and the helper before it installs and starts the daemon afterwards (`removeDaemon` and `installDaemon` in `tvw_daemon`). The AUR package doesn't run it, and its install script only prints a reminder to enable the daemon. A reboot after the update hides the problem.

**Fix.** The package installs a pacman hook, `/usr/share/libalpm/hooks/omarchy-teamviewer-launcher.hook`. After a transaction that upgrades `teamviewer` it runs `systemctl try-restart teamviewerd.service`, through systemd's own hook script, which skips a chroot. A session running at that moment ends. A checkout has no hook.

`status` compares the two versions. The installed one is `TV_VERSION` in `/opt/teamviewer/tv_bin/script/tvw_config`. The running daemon's is on its crash handler's command line (`--annotation=version=…`), which any user can read; the handler is found among the processes of the daemon's systemd unit, since it isn't the daemon's child.

**The helper's command line changed too.** Up to 15.83, `/opt/teamviewer/tv_bin/TeamViewer_Desktop` was the binary. Since 15.84 it is a link to a launcher script (`script/wrapstdc++`) that picks a libstdc++ and execs the binary: `_TeamViewer_Desktop` next to it in 15.84, `bin/TeamViewer_Desktop` in 15.85. The wrapper looked for older helpers by the first command line, so from 15.84 on it found none to end (see Overlapping helpers). It now matches all three.

## Why the helper starts where it does

For reference, when the daemon starts the helper through D-Bus:

- `dbus-daemon`, with `/usr/bin/dbus-daemon` running the user bus, starts the command from the service file as its own child, under `user@<uid>.service`.
- The helper finds its login session because the activation environment carries `XDG_SESSION_ID`. It finds the bus again through the same process-tree lookup, so the placeholder is needed for the helper as well as the daemon.
- `HYPRLAND_INSTANCE_SIGNATURE` is in the activation environment (uwsm exports it), which is what lets the wrapper call `hyprctl`.
