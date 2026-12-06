# omarchy-teamviewer-launcher: lets TeamViewer find the session D-Bus under uwsm
# (see /usr/share/doc/omarchy-teamviewer-launcher/how-it-works.md).
#
# Starts an idle placeholder dbus-daemon inside the login session, only in the
# shell the login manager runs for a graphical session (SDDM's login shell, or
# the sh greetd runs Omarchy's login-session in), and only for users who turned
# the launcher on with `omarchy-teamviewer-launcher enable`.
case "$(cat /proc/$PPID/comm 2>/dev/null)" in
sddm-helper | greetd)
  if grep -qs omarchy-teamviewer-launcher "${XDG_DATA_HOME:-$HOME/.local/share}/dbus-1/services/com.teamviewer.TeamViewer.Desktop.service" &&
    [ -x /usr/share/omarchy-teamviewer-launcher/bin/omarchy-teamviewer-bus-placeholder ]; then
    /usr/share/omarchy-teamviewer-launcher/bin/omarchy-teamviewer-bus-placeholder >/dev/null 2>&1 &
  fi
  ;;
esac
