#!/bin/sh
# The keeper's database copied off the server (the txkeeper-offsite service,
# docs/txkeeper.md). Runs in postgres:17-alpine (pg_dump matches the server).
#
#   txkeeper-offsite.sh          every night at TXKEEPER_BACKUP_AT (UTC), and
#                                at start when there is no copy from the last day
#   txkeeper-offsite.sh once     one copy now (make txkeeper-backup)
#
# Each copy: pg_dump -Fc, encrypted with age to TXKEEPER_AGE_RECIPIENT (one or
# more public keys, space-separated), a .sha256 beside it, both in /backups
# (TXKEEPER_BACKUP_DIR on the host, outside every docker volume), the last
# TXKEEPER_BACKUP_KEEP kept there, then both sent by scp to
# TXKEEPER_OFFSITE_TARGET (user@host:/dir) with the key mounted at
# /run/txkeeper/ssh_key. The off-server copies are never pruned from here.
# Without a public key the local copy stays unencrypted (root-only) and is
# never sent; without a target nothing leaves the server. Both say so loudly.
set -u

AT=${TXKEEPER_BACKUP_AT:-02:30}
KEEP=${TXKEEPER_BACKUP_KEEP:-14}
RECIPIENTS=${TXKEEPER_AGE_RECIPIENT:-}
TARGET=${TXKEEPER_OFFSITE_TARGET:-}
PORT=${TXKEEPER_OFFSITE_PORT:-22}
KEY=/run/txkeeper/ssh_key
DIR=/backups

log() { # level message
  printf '{"time":"%s","service":"txkeeper-offsite","level":"%s","msg":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$(printf %s "$2" | sed 's/["\\]/ /g')"
}

loud() { # message: hard to miss in make logs
  log ERROR "!!!!! $1 !!!!!"
}

tools() {
  missing=""
  [ -z "$RECIPIENTS" ] || command -v age > /dev/null 2>&1 || missing="$missing age"
  [ -z "$TARGET" ] || command -v scp > /dev/null 2>&1 || missing="$missing openssh-client"
  [ -z "$missing" ] && return 0
  apk add --no-cache $missing > /dev/null 2>&1 || loud "could not install$missing (no network to the Alpine mirror?)"
}

prune() {
  # Newest first; everything after the KEEP newest goes, with its .sha256.
  ls -1t "$DIR"/txkeeper-*.dump "$DIR"/txkeeper-*.dump.age 2> /dev/null | tail -n +$((KEEP + 1)) |
    while read -r old; do rm -f "$old" "$old.sha256"; done
}

once() {
  umask 077
  mkdir -p "$DIR"
  chmod 700 "$DIR" 2> /dev/null || true
  tools
  stamp=$(date -u +%Y%m%d-%H%M%S)
  dump=$DIR/txkeeper-$stamp.dump
  if ! pg_dump -Fc -f "$dump.part"; then
    rm -f "$dump.part"
    loud "pg_dump of the keeper's database failed: no copy tonight"
    return 1
  fi
  file=$dump
  if [ -n "$RECIPIENTS" ] && command -v age > /dev/null 2>&1; then
    args=""
    for r in $RECIPIENTS; do args="$args -r $r"; done
    # shellcheck disable=SC2086
    if age $args -o "$dump.age.part" "$dump.part"; then
      mv "$dump.age.part" "$dump.age"; rm -f "$dump.part"; file=$dump.age
    else
      rm -f "$dump.age.part"; mv "$dump.part" "$dump"
      loud "age encryption failed (check TXKEEPER_AGE_RECIPIENT): $dump kept UNENCRYPTED here and not sent"
    fi
  else
    mv "$dump.part" "$dump"
    loud "TXKEEPER_AGE_RECIPIENT is empty: $dump kept UNENCRYPTED on this server and not sent off it"
  fi
  (cd "$DIR" && sha256sum "$(basename "$file")" > "$(basename "$file").sha256")
  log INFO "copy made: $file ($(wc -c < "$file") bytes)"
  prune

  if [ -z "$TARGET" ]; then
    loud "TXKEEPER_OFFSITE_TARGET is empty: the live customers' copy exists ONLY on this server ($DIR)"
    return 0
  fi
  case $file in
    *.age) ;;
    *) loud "not sending an unencrypted copy off the server"; return 1 ;;
  esac
  if [ ! -s "$KEY" ]; then
    loud "TXKEEPER_OFFSITE_SSH_KEY is not a key file: nothing sent to $TARGET"
    return 1
  fi
  if scp -q -B -P "$PORT" -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$DIR/.known_hosts" \
      "$file" "$file.sha256" "$TARGET/"; then
    log INFO "sent off the server: $(basename "$file") to $TARGET"
  else
    loud "sending $(basename "$file") to $TARGET failed: only the local copy exists tonight"
    return 1
  fi
}

seconds_to_next() {
  now=$(date -u +%s)
  next=$(date -u -d "$(date -u +%Y-%m-%d) $AT" +%s 2> /dev/null) || { loud "TXKEEPER_BACKUP_AT=$AT is not HH:MM"; echo 86400; return; }
  [ "$next" -gt "$now" ] || next=$((next + 86400))
  echo $((next - now))
}

if [ "${1:-}" = once ]; then
  once
  exit $?
fi

log INFO "nightly copies at $AT UTC, last $KEEP kept in $DIR, target: ${TARGET:-none}"
[ -n "$TARGET" ] || loud "TXKEEPER_OFFSITE_TARGET is empty: copies will stay on this server only"
[ -n "$RECIPIENTS" ] || loud "TXKEEPER_AGE_RECIPIENT is empty: copies will be unencrypted and stay on this server"
if [ -z "$(find "$DIR" -maxdepth 1 -name 'txkeeper-*.dump*' ! -name '*.sha256' -mmin -1440 2> /dev/null)" ]; then
  log INFO "no copy from the last day: making one now"
  once || true
fi
while :; do
  wait=$(seconds_to_next)
  log INFO "next copy in ${wait}s"
  sleep "$wait"
  once || true
  sleep 60
done
