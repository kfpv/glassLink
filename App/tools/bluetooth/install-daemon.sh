#!/bin/bash
# Installs (or upgrades, or removes) the glassLink Bluetooth speaker launch daemon.
# Run as root, once, through a single administrator prompt:
#   install-daemon.sh <source glassLink.app> <console user uid>
#   install-daemon.sh --uninstall
# After installation the app enables and disables the speaker by writing the
# user-owned request file only; the daemon starts the root helper on its own.
set -euo pipefail
umask 022
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

label=dev.kfpv.glasslink.bluetooth
base=/Library/PrivilegedHelperTools/$label
plist=/Library/LaunchDaemons/$label.plist
backup=/var/root/glasslink-native-a2dp-probe-backup.plist
helper_relative=glassLink.app/Contents/Resources/Bluetooth/native-a2dp-disable-probe
receiver_relative='glassLink.app/Contents/Resources/Bluetooth/glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe'

die() { echo "install-daemon: $*" >&2; exit 1; }
[[ $(id -u) == 0 ]] || die "must run as root"

sha() { shasum -a 256 -- "$1" | awk '{ print $1 }'; }
helper_running() { pgrep -x native-a2dp-disable-probe >/dev/null; }

# Stop the installed job. Its helper receives SIGTERM and restores the Bluetooth
# preferences itself; a backup left behind by a crashed helper is restored here.
stop_job() {
    launchctl bootout "system/$label" 2>/dev/null || true
    local i
    for ((i = 0; i < 100; i++)); do helper_running || break; sleep 0.2; done
    if [[ -f $backup ]] && ! helper_running; then
        local restorer=$base/$helper_relative
        [[ -x $restorer ]] || restorer=${1:-}
        if [[ -n $restorer && -x $restorer ]]; then
            "$restorer" --restore-backup || echo "install-daemon: warning: Bluetooth preference backup could not be restored" >&2
        fi
    fi
}

if [[ ${1:-} == --uninstall ]]; then
    [[ $# == 1 ]] || die "usage: $0 --uninstall"
    stop_job
    rm -f "$plist"
    rm -rf "$base"
    echo "install-daemon: removed $label"
    exit 0
fi

[[ $# == 2 ]] || die "usage: $0 <source glassLink.app> <console user uid> | --uninstall"
source_app=${1%/}
uid=$2
[[ -d $source_app/Contents ]] || die "not an app bundle: $source_app"
[[ $uid =~ ^[0-9]+$ && $uid != 0 ]] || die "invalid uid: $uid"
user=$(id -un "$uid" 2>/dev/null) || die "no user with uid $uid"
home=$(dscl . -read "/Users/$user" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p' || true)
[[ -n $home ]] || home=$(eval echo "~$(printf '%q' "$user")")
[[ $home == /* ]] || die "no home directory for $user"

install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools /Library/LaunchDaemons
stage=$(mktemp -d "/Library/PrivilegedHelperTools/.glasslink.XXXXXX")
trap 'rm -rf "$stage"' EXIT
new=$stage/new
mkdir "$new"

# Copy first, then verify the root-owned copy, so the user-writable source cannot
# change between verification and installation.
ditto "$source_app" "$new/glassLink.app"
chown -Rh root:wheel "$new"
chmod -R go-w "$new"
team=$(codesign -dv --verbose=2 "$new/glassLink.app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[[ $team =~ ^[A-Z0-9]{10}$ ]] || die "the app is not signed with a team identity"
if [[ -f $base/VERSION ]]; then
    installed_team=$(sed -n 's/^team=//p' "$base/VERSION")
    [[ -z $installed_team || $installed_team == "$team" ]] || die "signing team $team does not match the installed helper ($installed_team)"
fi
codesign --verify --deep --strict \
    -R "=anchor apple generic and identifier \"dev.kfpv.glasslink.app\" and certificate leaf[subject.OU] = \"$team\"" \
    "$new/glassLink.app" || die "code signature verification failed"
[[ -x $new/$helper_relative ]] || die "the app does not include the Bluetooth helper"
[[ -x $new/$receiver_relative ]] || die "the app does not include the Bluetooth receiver"

# The start script picks the console user at run time; nothing user-specific is baked in.
cat > "$new/start" <<'START'
#!/bin/bash
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
base=/Library/PrivilegedHelperTools/dev.kfpv.glasslink.bluetooth
helper=$base/glassLink.app/Contents/Resources/Bluetooth/native-a2dp-disable-probe
backup=/var/root/glasslink-native-a2dp-probe-backup.plist
uid=$(stat -f %u /dev/console 2>/dev/null) || exit 0
[[ $uid =~ ^[0-9]+$ && $uid != 0 ]] || exit 0
user=$(id -un "$uid" 2>/dev/null) || exit 0
home=$(dscl . -read "/Users/$user" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p')
[[ -n $home ]] || home=$(eval echo "~$(printf '%q' "$user")")
[[ $home == /* && -d $home ]] || exit 0
request="$home/Library/Application Support/glassLink/bluetooth-request.json"
state=/var/run/glasslink-bluetooth-$uid.json
log=/var/log/glasslink-bluetooth-$uid.log
[[ $(plutil -extract enabled raw -o - -- "$request" 2>/dev/null) == true ]] || exit 0
pid=$(ps -axo pid=,uid=,comm= | awk -v uid="$uid" '$2 == uid {
    p = $1; sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "")
    if ($0 ~ /\/glassLink\.app\/Contents\/MacOS\/glasslink$/) { print p; exit }
}')
[[ -n $pid ]] || exit 0
pgrep -x native-a2dp-disable-probe >/dev/null && exit 0
# After a failure in this app session, wait until the user enables again instead
# of restarting bluetoothd every interval.
if [[ -f $state && $(plutil -extract phase raw -o - -- "$state" 2>/dev/null) == error
    && $(plutil -extract app_pid raw -o - -- "$state" 2>/dev/null) == "$pid"
    && $(stat -f %m "$request") -le $(stat -f %m "$state") ]]; then
    exit 0
fi
exec >>"$log" 2>&1
if [[ -f $backup ]]; then
    "$helper" --restore-backup || exit 1
    sleep 3
fi
exec "$helper" --app-session "$pid"
START
chmod 755 "$new/start"

xml() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }
cat > "$stage/plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$base/start</string></array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>15</integer>
  <key>WatchPaths</key><array><string>$(xml "$home/Library/Application Support/glassLink/bluetooth-request.json")</string></array>
  <key>StandardOutPath</key><string>/var/log/glasslink-bluetooth-daemon.log</string>
  <key>StandardErrorPath</key><string>/var/log/glasslink-bluetooth-daemon.log</string>
</dict>
</plist>
PLIST
plutil -lint "$stage/plist" >/dev/null || die "generated launchd plist is invalid"

bundle_version=$(plutil -extract CFBundleVersion raw -o - -- "$new/glassLink.app/Contents/Info.plist" 2>/dev/null || echo unknown)
{
    echo "bundle_version=$bundle_version"
    echo "helper_sha256=$(sha "$new/$helper_relative")"
    echo "receiver_sha256=$(sha "$new/$receiver_relative")"
    echo "installer_sha256=$(sha "$0")"
    echo "team=$team"
} > "$new/VERSION"
chmod 644 "$new/VERSION"

# Swap in the new install. The old job stops first so its helper restores the
# Bluetooth preferences while its own binary is still in place.
stop_job "$new/$helper_relative"
if [[ -e $base ]]; then mv "$base" "$stage/old"; fi
mv "$new" "$base"
install -o root -g wheel -m 644 "$stage/plist" "$plist"
launchctl bootstrap system "$plist"
echo "install-daemon: installed $label ($bundle_version) for uid $uid"
