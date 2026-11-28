#!/bin/sh
set -eu
package=$1
# An empty game path installs the server and companion without Mirthwood. The game can be attached by reinstalling later.
game=$2
if [ "$game" = --no-game ]; then game='';else case $game in /*) ;; *) echo "Unexpected game path: $game" >&2;exit 1;; esac;fi
saves=$3
base=/opt/mirthwood-echoes
state=/var/lib/mirthwood-echoes
unit=mirthwood-echoes.service
console=mirthwood-echoes-console.service
config_hash(){
    { sha256sum "/etc/systemd/system/$unit" /etc/mirthwood-echoes.env 2>/dev/null || true; } | sha256sum | cut -d' ' -f1
}
test -f "$package/app/Mirthwood.Echoes.Server.dll"
test -f "$package/app/bundle/manifest.json"
test -f "$package/upgrade-identity.py"
test -f "$package/app/echoes-runtime.py"
if [ -n "$game" ]; then test -f "$game/Mirthwood.exe" || { echo "Mirthwood was not found in $game." >&2;exit 1; };fi
# Without systemd as PID 1, the runtime helper supervises the companion session and the backend instead.
if [ -d /run/systemd/system ]; then systemd=1; supervisor=systemd-run; else systemd=''; supervisor=start-stop-daemon; fi
for tool in dotnet psql curl python3 flock sudo visudo runuser useradd sha256sum "$supervisor"; do command -v "$tool" >/dev/null || { echo "Missing WSL prerequisite: $tool" >&2;exit 1; };done
test -f "$package/app/web-control.py"
test -x /usr/bin/dotnet || { echo "Expected .NET runtime at /usr/bin/dotnet." >&2;exit 1; }
exec 9>/run/lock/mirthwood-echoes-installer.lock
flock -x 9
if [ -f /opt/mirthwoodai/.install.lock ]; then exec 8<>/opt/mirthwoodai/.install.lock;flock -x 8;fi
old_config=$(config_hash)
runtime(){ /usr/bin/python3 -I -B "$base/current/echoes-runtime.py" "$@"; }
session_live(){ [ -e /run/mirthwood-echoes/session.lock ] && ! flock -n /run/mirthwood-echoes/session.lock true; }
backend_was_on=''
web_was_on=''
# The previous release enabled two boot services. The new console exists only while its Windows window holds a pipe.
old_console="/etc/systemd/system/$console"
if [ -z "$systemd" ]; then
    # Never start every PostgreSQL cluster through the init script; the distro's own cluster must already be online.
    runuser -u postgres -- psql -Atqc 'SELECT 1' >/dev/null 2>&1 || { echo "PostgreSQL is not running in this distro. Start DwemerDistro's database, then try again." >&2;exit 1; }
    if [ -f "$base/current/echoes-runtime.py" ] && runtime backend status >/dev/null 2>&1; then backend_was_on=1;fi
    # A helper from before the browser runtime rejects the web command, so its release had no web page running.
    if [ -f "$base/current/echoes-runtime.py" ] && runtime web status >/dev/null 2>&1; then web_was_on=1;fi
elif [ -e "$old_console" ]; then
    grep -Fqx 'ExecStart=/usr/bin/python3 -B /opt/mirthwood-echoes/web-control.py' "$old_console" || { echo "Unrecognized Echoes console unit." >&2;exit 1; }
    systemctl stop "$unit"
    systemctl disable --now "$console"
    rm -- "$old_console"
fi
if [ -n "$systemd" ] && [ -f "/etc/systemd/system/$unit" ]; then
    systemctl disable "$unit" >/dev/null
    if ! systemctl is-active --quiet "$console"; then systemctl stop "$unit";fi
fi
if [ -n "$systemd" ]; then systemctl start postgresql;fi
python3 "$package/upgrade-identity.py"
id mirthwood_echoes >/dev/null 2>&1 || useradd --system --user-group --create-home --home-dir "$state" --shell /bin/bash mirthwood_echoes
install -d -m 700 -o mirthwood_echoes -g mirthwood_echoes "$state"
if ! runuser -u postgres -- psql -Atqc "SELECT 1 FROM pg_roles WHERE rolname='mirthwood_echoes'" | grep -qx 1; then runuser -u postgres -- createuser mirthwood_echoes; fi
if ! runuser -u postgres -- psql -Atqc "SELECT 1 FROM pg_database WHERE datname='mirthwood_echoes'" | grep -qx 1; then runuser -u postgres -- createdb -O mirthwood_echoes mirthwood_echoes; fi
install -d "$base/releases"
id mirthwood_echoes_console >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin mirthwood_echoes_console
digest=$(cd "$package/app" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-32)
previous=$(readlink "$base/current" || true)
release="$base/releases/$digest"
staging=''
# Rollback restores the configuration the previous release ran with: the env file, unit and sudoers grant.
saved=$(mktemp -d)
trap 'if [ -n "$staging" ]; then rm -rf -- "$staging"; fi; rm -rf -- "$saved"' EXIT
configs="/etc/mirthwood-echoes.env /etc/systemd/system/$unit /etc/sudoers.d/mirthwood-echoes-console"
n=0
for file in $configs; do
    n=$((n+1))
    if [ -f "$file" ] && [ ! -L "$file" ]; then cp -p -- "$file" "$saved/$n";fi
done
if [ ! -d "$release" ]; then
    staging=$(mktemp -d "$base/releases/.staged.XXXXXX")
    cp -r "$package/app/." "$staging/"
    chmod -R u=rwX,go=rX "$staging"
    check=$(cd "$staging" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-32)
    [ "$check" = "$digest" ]
    mv "$staging" "$release"
    staging=''
fi
# Quote only administrator-selected filesystem paths for systemd's EnvironmentFile grammar.
python3 - "$game" "$saves" <<'PY'
import sys
from pathlib import Path
def quote(value):
    if any(c in value for c in '\r\n\0'): raise ValueError('Invalid path')
    return '"' + value.replace('\\','\\\\').replace('"','\\"') + '"'
# Without a game the variable is omitted, so no component can mistake a default folder for the installation.
game='MIRTHWOOD_ECHOES_GAME='+quote(sys.argv[1])+'\n' if sys.argv[1] else ''
Path('/etc/mirthwood-echoes.env').write_text(game+'MIRTHWOOD_ECHOES_SAVES='+quote(sys.argv[2])+'\n')
PY
if [ -n "$systemd" ]; then
cat >/etc/systemd/system/$unit <<'UNIT'
[Unit]
Description=Mirthwood: Echoes
After=postgresql.service mirthwood-echoes-console.service
Requires=postgresql.service
BindsTo=mirthwood-echoes-console.service
[Service]
User=mirthwood_echoes
Group=mirthwood_echoes
SyslogIdentifier=mirthwood-echoes
Environment=HOME=/var/lib/mirthwood-echoes
Environment=MIRTHWOOD_ECHOES_STATE=/var/lib/mirthwood-echoes
Environment=MIRTHWOOD_ECHOES_PORT=17842
Environment=DOTNET_CLI_TELEMETRY_OPTOUT=1
Environment=DOTNET_PROCESSOR_COUNT=2
Environment=DOTNET_gcServer=0
EnvironmentFile=/etc/mirthwood-echoes.env
WorkingDirectory=/opt/mirthwood-echoes/current
ExecStart=/usr/bin/dotnet /opt/mirthwood-echoes/current/Mirthwood.Echoes.Server.dll
Restart=on-failure
RestartSec=3
TimeoutStopSec=10
UMask=0077
UNIT
fi
permission=$(mktemp)
if [ -n "$systemd" ]; then
    printf '%s\n' 'mirthwood_echoes_console ALL=(root) NOPASSWD: /usr/bin/systemctl start mirthwood-echoes.service, /usr/bin/systemctl stop mirthwood-echoes.service' >"$permission"
else
    helper='/usr/bin/python3 -I -B /opt/mirthwood-echoes/current/echoes-runtime.py backend'
    printf '%s\n' "mirthwood_echoes_console ALL=(root) NOPASSWD: $helper start, $helper stop, $helper status" >"$permission"
fi
visudo -cf "$permission" >/dev/null
install -m 0440 "$permission" /etc/sudoers.d/mirthwood-echoes-console
rm "$permission"
activate(){
    ln -sfn "$1" "$base/.next"
    mv -Tf "$base/.next" "$base/current"
}
activate "$release"
rollback(){
    if [ -n "$previous" ] && [ -f "$previous/Mirthwood.Echoes.Server.dll" ]; then
        n=0
        for file in $configs; do
            n=$((n+1))
            if [ -f "$saved/$n" ]; then cp -p -- "$saved/$n" "$file.echoes-rollback" && mv -f -- "$file.echoes-rollback" "$file"
            else rm -f -- "$file";fi
        done
        activate "$previous"
        if [ -n "$systemd" ]; then systemctl daemon-reload || true
        # The web page was running: bring it back, with its backend if that was on, on the previous release.
        elif [ -n "$web_was_on" ]; then
            if runtime web start; then
                if [ -n "$backend_was_on" ]; then runtime backend start || echo "The Echoes server could not be restarted. Use the server switch." >&2;fi
            else echo "The Echoes web page could not be restarted." >&2
            fi
        # The open companion had its backend on: bring it back on the previous release.
        elif [ -n "$backend_was_on" ] && session_live; then runtime backend start || echo "The Echoes server could not be restarted. Use the server switch." >&2
        fi
    fi
    echo "Echoes installation checks failed." >&2; exit 1
}
if [ -n "$systemd" ]; then
systemctl daemon-reload
if systemctl is-active --quiet "$unit" && systemctl is-active --quiet "$console"; then
    if [ "$previous" != "$release" ] || [ "$old_config" != "$(config_hash)" ]; then systemctl try-restart "$unit";fi
else
    # Migrate storage and reconcile the game module without opening either HTTP listener.
    systemd-run --quiet --wait --pipe --collect -p User=mirthwood_echoes -p EnvironmentFile=/etc/mirthwood-echoes.env \
        --setenv=HOME="$state" --setenv=MIRTHWOOD_ECHOES_STATE="$state" --setenv=DOTNET_PROCESSOR_COUNT=2 \
        /usr/bin/dotnet "$release/Mirthwood.Echoes.Server.dll" --prepare-install || rollback
fi
elif [ -n "$web_was_on" ]; then
    # Stop the page and its backend, migrate the new release without listeners, then serve it again.
    runtime web stop || rollback
    runtime prepare || rollback
    runtime web start || rollback
    if [ -n "$backend_was_on" ]; then runtime backend start || echo "The Echoes server could not be restarted. Use the server switch." >&2;fi
elif [ -n "$backend_was_on" ] && session_live; then
    # The open companion owns its running backend. Restart it on the new release.
    runtime backend stop || rollback
    if ! runtime backend start; then
        # The start refuses only after the companion has closed; then check the release without listeners instead.
        if session_live; then rollback;fi
        runtime prepare || rollback
    fi
else
    if [ -n "$backend_was_on" ]; then runtime backend stop;fi
    # Migrate storage and reconcile the game module without opening either HTTP listener.
    runtime prepare || rollback
    # Leave the web page available for immediate use, unless a companion window owns the session.
    if session_live; then echo "A Mirthwood: Echoes companion window is open. Close it, then run DwemerDistro startup or this update to serve the web page." >&2
    else runtime web start || rollback
    fi
fi
rm -f /var/lib/.mirthwood-echoes-identity-upgrade
# Keep the running release and one prior release. Only installer-named hashes qualify.
if [ "$previous" != "$release" ]; then
    for old in "$base"/releases/*;do
        [ -d "$old" ] && [ "$old" != "$release" ] && [ "$old" != "$previous" ] || continue
        name=$(basename "$old")
        if echo "$name" | grep -Eq '^[0-9a-f]{32}$'; then rm -rf -- "$old";fi
    done
fi
echo "Mirthwood: Echoes is installed. Release $digest."
