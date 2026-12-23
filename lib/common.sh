# Shared paths and helpers for omarchy-teamviewer-launcher.
# shellcheck shell=bash
#
# The caller sets ROOT: the directory holding bin/, lib/ and share/. That is the
# git checkout, or /usr/share/omarchy-teamviewer-launcher when installed as a
# package.

TV_DESKTOP=/opt/teamviewer/tv_bin/TeamViewer_Desktop
TV_CONFIG=/opt/teamviewer/tv_bin/script/tvw_config
SERVICE=com.teamviewer.TeamViewer.Desktop.service
DBUS_FILE="${XDG_DATA_HOME:-$HOME/.local/share}/dbus-1/services/$SERVICE"
STATE_FILE="${XDG_RUNTIME_DIR:-/run/user/$UID}/omarchy-teamviewer-scales.json"
DAEMON_LOG=/opt/teamviewer/logfiles/TeamViewer15_Logfile.log
HELPER_LOG="$HOME/.local/share/teamviewer15/logfiles/TeamViewer15_Logfile.log"
MENU_FILE="$HOME/.config/omarchy/extensions/omarchy-menu.jsonc"
MENU_BEGIN="// >>> omarchy-teamviewer-launcher >>>"
MENU_END="// <<< omarchy-teamviewer-launcher <<<"
PROFILE_BEGIN="# >>> omarchy-teamviewer-launcher >>>"
PROFILE_END="# <<< omarchy-teamviewer-launcher <<<"
# Every profile a checkout may have put the placeholder block in.
PROFILE_FILES=("$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile" "${ZDOTDIR:-$HOME}/.zprofile")
PROFILE_D=/etc/profile.d/omarchy-teamviewer-launcher.sh
# The package's pacman hook: restarts teamviewerd after a TeamViewer upgrade.
PACMAN_HOOK=/usr/share/libalpm/hooks/omarchy-teamviewer-launcher.hook
# greetd's PAM service for the desktop session (see omarchy-system-login), and
# the pam_env file the marked block that enable adds to it reads.
PAM_FILE=/etc/pam.d/omarchy-login
PAM_ENV_CONF=/etc/security/omarchy-teamviewer-launcher.conf

# The package starts the placeholder from /etc/profile.d and runs the scripts
# where it installed them. A checkout copies them to ~/.local/bin and adds a
# block to the login profile instead, the way the first versions did.
if [[ $ROOT == */share/omarchy-teamviewer-launcher ]]; then
  PACKAGED=true
  BIN_DIR="$ROOT/bin"
  CMD=omarchy-teamviewer-launcher
else
  PACKAGED=false
  BIN_DIR="$HOME/.local/bin"
  CMD="$ROOT/bin/omarchy-teamviewer-launcher"
fi
DESKTOP_BIN="$BIN_DIR/omarchy-teamviewer-desktop"
PLACEHOLDER_BIN="$BIN_DIR/omarchy-teamviewer-bus-placeholder"

warn() {
  echo "warning: $*" >&2
}

die() {
  echo "error: $*" >&2
  exit 1
}

# True if this user turned the launcher on: their D-Bus override is ours.
is_enabled() {
  grep -qs omarchy-teamviewer-launcher "$DBUS_FILE"
}

reload_user_bus() {
  busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus ReloadConfig >/dev/null 2>&1
}

# The TeamViewer version installed in /opt/teamviewer. Empty if unknown.
installed_version() {
  sed -n "s/^TV_VERSION='\(.*\)'$/\1/p" "$TV_CONFIG" 2>/dev/null | head -n 1
}

# The version the running teamviewerd was started as, from its crash handler's
# command line, the one place an unprivileged user can read it. The handler
# isn't the daemon's child, so it is looked up among the processes of the
# daemon's unit. An upgrade of the teamviewer package doesn't restart the
# daemon, and the old daemon refuses the new version's helper. Empty if unknown.
daemon_version() {
  local cgroup pid
  cgroup=$(systemctl show teamviewerd -p ControlGroup --value 2>/dev/null) || return 0
  [[ -n $cgroup ]] || return 0
  while read -r pid; do
    tr '\0' '\n' <"/proc/$pid/cmdline" | sed -n 's/^--annotation=version=//p'
  done 2>/dev/null <"/sys/fs/cgroup$cgroup/cgroup.procs" | head -n 1
}

# The display manager systemd starts: sddm on older Omarchy, greetd since
# Omarchy's own login screen replaced SDDM. Empty if there is none.
login_manager() {
  local unit
  unit=$(readlink /etc/systemd/system/display-manager.service 2>/dev/null) || true
  unit=${unit##*/}
  echo "${unit%.service}"
}

# The desktop name logind recorded for the graphical session when it started.
# Fails if there is no such session.
session_desktop() {
  local session
  session=$(loginctl show-user "$USER" -p Display --value 2>/dev/null) && [[ -n $session ]] || return 1
  loginctl show-session "$session" -p Desktop --value 2>/dev/null
}

# True if TeamViewer's helper will pick its wlroots backend for this session.
# It trusts logind's desktop name over XDG_CURRENT_DESKTOP: a name has to
# contain labwc, wayfire or sway, and only an empty one lets the "wlroots" the
# wrapper adds to XDG_CURRENT_DESKTOP count. Unknown counts as true.
session_desktop_ok() {
  local desktop
  desktop=$(session_desktop) || return 0
  [[ -z $desktop || $desktop == *labwc* || $desktop == *wayfire* || $desktop == *sway* ]]
}

# The profile the login manager's shell reads before the session starts. greetd
# sources ~/.profile with /bin/sh, whatever the login shell. SDDM's
# wayland-session script runs the user's login shell, which picks its own.
profile_file() {
  local shell f
  if [[ $(login_manager) == greetd ]]; then
    echo "$HOME/.profile"
    return
  fi
  shell=$(getent passwd "$USER" | cut -d: -f7)
  case "${shell##*/}" in
  bash)
    # bash reads only the first of these that exists.
    for f in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
      [[ -f $f ]] && { echo "$f"; return; }
    done
    echo "$HOME/.bash_profile"
    ;;
  zsh) echo "${ZDOTDIR:-$HOME}/.zprofile" ;;
  *) echo "$HOME/.profile" ;;
  esac
}

# Prints a file without the block between two marker lines (matched with or
# without indentation).
strip_block() {
  awk -v b="$2" -v e="$3" '
    { line = $0; sub(/^[[:space:]]+/, "", line) }
    line == b { skip = 1 }
    !skip { print }
    line == e { skip = 0 }
  ' "$1"
}

# True if the placeholder dbus-daemon runs inside this user's graphical login
# session, where TeamViewer looks for it. Prints its PID.
placeholder_in_session() {
  local session leader pid p
  session=$(loginctl show-user "$USER" -p Display --value 2>/dev/null)
  leader=$(loginctl show-session "$session" -p Leader --value 2>/dev/null)
  [[ -n $leader ]] || return 1
  for pid in $(pgrep -u "$UID" -f 'dbus-daemon .*teamviewer-placeholder-bus'); do
    p=$pid
    while [[ -n $p && $p -gt 1 ]]; do
      [[ $p == "$leader" ]] && { echo "$pid"; return 0; }
      p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    done
  done
  return 1
}

# True if a JSONC file parses the way the Omarchy menu reads it: full-line //
# comments and trailing commas are dropped, the rest must be a JSON object.
menu_jsonc_valid() {
  sed -E '/^[[:space:]]*\/\//d' "$1" | sed -zE 's/,([[:space:]]*[]}])/\1/g' | jq -e 'type == "object"' >/dev/null 2>&1
}
