#!/bin/bash
# Installs ymuxd on a Linux x86_64 server as ~/.local/bin/ymuxd (docs/ymuxd.md).
#
#   scripts/deploy-ymuxd.sh [--restart] [--install-hook] <ssh-target>
#
# YMUXD_SSH is the command that runs a command on the target: "ssh" by default, or
# "coder ssh" for a Coder workspace by name. YMUXD_BINARY defaults to the output of
# scripts/build-ymuxd-linux.sh.
#
# A running ymuxd keeps running the version it started with. --restart stops it (its
# agents stop, as when the Mac app quits; wait until they're idle) and starts the new one.
# --install-hook adds the startup line to the target's ~/.profile without asking.
set -euo pipefail
cd "$(dirname "$0")/.."
restart=0 hook=ask target=""
for arg in "$@"; do
    case "$arg" in
        --restart) restart=1 ;;
        --install-hook) hook=yes ;;
        -*) echo "Unknown option $arg" >&2; exit 2 ;;
        *) target="$arg" ;;
    esac
done
[ -n "$target" ] || { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
read -r -a ssh <<< "${YMUXD_SSH:-ssh}"
binary="${YMUXD_BINARY:-dist/ymuxd-linux-x86_64}"
[ -f "$binary" ] || { echo "No $binary; run scripts/build-ymuxd-linux.sh first." >&2; exit 1; }
remote() { "${ssh[@]}" "$target" "$1"; }

arch="$(remote 'uname -sm')"
[ "$arch" = "Linux x86_64" ] || { echo "$target is $arch; this ymuxd is for Linux x86_64." >&2; exit 1; }
local_sum="$(shasum -a 256 "$binary" | cut -d' ' -f1)"
echo "Copying $binary ($(du -h "$binary" | cut -f1 | tr -d ' ')) to $target:~/.local/bin/ymuxd"
remote_sum="$(remote 'mkdir -p "$HOME/.local/bin" && cat > "$HOME/.local/bin/ymuxd.new" && chmod 755 "$HOME/.local/bin/ymuxd.new" && sha256sum "$HOME/.local/bin/ymuxd.new"' < "$binary" | cut -d' ' -f1)"
[ "$remote_sum" = "$local_sum" ] || { echo "The copy on $target doesn't match ($remote_sum, expected $local_sum)." >&2; exit 1; }
# A rename: a running ymuxd keeps the file it started from.
installed="$(remote 'mv -f "$HOME/.local/bin/ymuxd.new" "$HOME/.local/bin/ymuxd" && "$HOME/.local/bin/ymuxd" version')"
echo "$installed"
read -r name version _ <<< "$installed"
[[ "$name" = ymuxd && -n "$version" ]] || { echo "Cannot read the installed version." >&2; exit 1; }

# The same host-side runner as Settings → Remote Hosts → Update ymuxd. Hook
# failure is reported by the runner and must not prevent starting the new ymuxd.
if remote '"$HOME/.local/bin/ymuxd" update-agents'; then
    :
else
    agent_status=$?
    if [ "$agent_status" != 3 ]; then
        echo "Agent update failed (status $agent_status); continuing ymuxd update."
    fi
fi

# A supervisor can still be restarting a failed server even when status fails.
# Keep a running installation untouched unless --restart was requested.
if [ "$restart" = 1 ]; then
    remote '"$HOME/.local/bin/ymuxd" stop && "$HOME/.local/bin/ymuxd" ensure-running'
elif remote '"$HOME/.local/bin/ymuxd" status >/dev/null 2>&1'; then
    echo "ymuxd is running the version it started with. To switch, when its agents are idle:"
    echo "    ${ssh[*]} $target '~/.local/bin/ymuxd stop && ~/.local/bin/ymuxd ensure-running'   (or deploy again with --restart)"
else
    remote '"$HOME/.local/bin/ymuxd" ensure-running'
fi
status="$(remote '"$HOME/.local/bin/ymuxd" status')" || { echo "$status" >&2; echo "Cannot verify the running server." >&2; exit 1; }
echo "$status"
running="$(sed -n 's/^host .*, ymux \([^, ]*\), protocol .*/\1/p' <<< "$status")"
[ -n "$running" ] || { echo "No running version reported." >&2; exit 1; }
if [ "$running" != "$version" ]; then
    echo "Installed ymuxd $version but the host is running $running." >&2
    if [ "$restart" = 1 ]; then exit 1; fi
fi

# The Mac's `ymuxd connect` starts ymuxd whenever it isn't running, so a hook is only
# needed for agents to carry on after the server restarts while the Mac isn't connected.
# Coder workspaces have no systemd user bus, and autostop with no autostart, so the hook
# goes where the workspace runs things at start: the dotfiles install script, the
# template's startup script, or failing those a login shell's profile.
line='[ -x "$HOME/.local/bin/ymuxd" ] && ("$HOME/.local/bin/ymuxd" ensure-running >/dev/null 2>&1 &)'
cat <<HOOK

Startup hook. Add this line to the server's dotfiles install script or startup script:

    $line

HOOK
if remote 'grep -qs "# >>> ymuxd >>>" "$HOME/.profile"'; then
    echo "$target:~/.profile already has it."
    exit 0
fi
if [ "$hook" = ask ]; then
    if [ -t 0 ]; then
        read -r -p "Add it to $target:~/.profile now, so a login shell starts ymuxd? [y/N] " answer
        [[ "$answer" =~ ^[Yy] ]] && hook=yes
    fi
fi
if [ "$hook" = yes ]; then
    remote "printf '\n# >>> ymuxd >>>\n%s\n# <<< ymuxd <<<\n' '${line//\'/\'\\\'\'}' >> \"\$HOME/.profile\""
    echo "Added to $target:~/.profile."
fi
