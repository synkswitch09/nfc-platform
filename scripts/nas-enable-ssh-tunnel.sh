#!/bin/sh
set -eu
umask 077

account=${SUDO_USER:-}
case "$account" in
  ''|root|*[!A-Za-z0-9_.-]*) echo 'Run with sudo from the NAS staging SSH account.' >&2; exit 1 ;;
esac

sshd=/usr/sbin/sshd
config=/etc/ssh/sshd_config.d/99-nfc-nas-staging.conf
stage_user="user=$account,host=localhost,addr=127.0.0.1"
other_user='user=root,host=localhost,addr=127.0.0.1'
"$sshd" -t
before=$("$sshd" -T -C "$other_user")

candidate=$(mktemp /etc/ssh/sshd_config.d/.nfc-nas-staging.XXXXXXXX)
installed=false
reload_attempted=false
cleanup() {
  rm -f "$candidate"
  if [ "$installed" = true ]; then
    rm -f "$config"
    if [ "$reload_attempted" = true ]; then systemctl reload ssh.service || true; fi
  fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cat > "$candidate" <<EOF
Match User $account
    AllowTcpForwarding local
    PermitOpen 127.0.0.1:14443
    GatewayPorts no
Match all
EOF
chmod 0644 "$candidate"

if [ -e "$config" ] || [ -L "$config" ]; then
  if [ -L "$config" ] || ! cmp -s "$candidate" "$config"; then
    echo 'An SSH drop-in already exists with different settings.' >&2
    exit 1
  fi
else
  ln "$candidate" "$config"
  installed=true
fi

"$sshd" -t
effective=$("$sshd" -T -C "$stage_user")
printf '%s\n' "$effective" | grep -qx 'allowtcpforwarding local'
printf '%s\n' "$effective" | grep -qx 'permitopen 127.0.0.1:14443'
printf '%s\n' "$effective" | grep -qx 'gatewayports no'
after=$("$sshd" -T -C "$other_user")
[ "$before" = "$after" ] || { echo 'Global SSH settings changed unexpectedly.' >&2; exit 1; }

reload_attempted=true
systemctl reload ssh.service
installed=false
echo 'SSH forwarding is enabled only for the staging gateway.'
