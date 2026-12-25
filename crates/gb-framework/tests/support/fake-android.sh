#!/bin/sh
# Synthetic Android command surface for Rust and Python Phone Link tests. Linked as
# cmd, dumpsys, getprop, logcat and timeout; behaviour comes from FAKE_* only.
# Output shapes follow AOSP android16-qpr2-release. Unknown calls fail loudly.
tool=${0##*/}
target=com.google.ambient.streaming
refuse() { echo "unexpected fake $tool: $*" >&2; exit 99; }
absent() { echo "error: no active notification matching key: $1"; exit 1; }
case "$tool" in
 timeout)
  [ "$1 $2" = "-s KILL" ] || refuse "$@"
  shift 3
  exec "$@";;
 getprop)
  [ "$*" = ro.fw.mu.headless_system_user ] || refuse "$@"
  echo "$FAKE_HEADLESS";;
 logcat)
  # -t would bound the log before --uid is applied, losing the owner's lines.
  [ "$*" = "-d -v raw --uid=$FAKE_UID" ] || refuse "$@"
  printf '%s\n' '--------- beginning of main' 'MULTIDEVICE_SYNC is disabled' 'PRIVATE log line';;
 dumpsys)
  case "$*" in
   'activity top')
    printf 'TASK PRIVATE id=7\n  ACTIVITY %s ab12 pid=4242 userId=%s uid=%s displayId=0(type=INTERNAL)\n    PRIVATE view\n' \
     "$target/.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity" "$FAKE_MAIN" "$FAKE_UID";;
   "package $target"|'package com.google.android.gms')
    cat <<EOF
Packages:
  Package [$2] (ab12):
    requested permissions:
      android.permission.BLUETOOTH_SCAN
      android.permission.ACCESS_LOCAL_NETWORK
    install permissions:
      android.permission.INTERNET: granted=true
    User 0: ceDataInode=1 installed=true hidden=false
      runtime permissions:
        android.permission.BLUETOOTH_SCAN: granted=true
    User $FAKE_MAIN: ceDataInode=2 installed=true hidden=false
      runtime permissions:
        android.permission.BLUETOOTH_SCAN: granted=false, flags=[ USER_SET]
Queries:
EOF
    ;;
   *) refuse "$@";;
  esac;;
 cmd)
  case "$*" in
   'user get-main-user')
    echo "$FAKE_MAIN"
    [ "$FAKE_MAIN" != None ];;
   'activity get-current-user') echo "$FAKE_FOREGROUND";;
   "activity get-started-user-state $FAKE_MAIN") echo "$FAKE_STATE";;
   "package list packages -U --user $FAKE_MAIN $target")
    echo "package:$target.decoy uid:${FAKE_MAIN}10999"
    [ -z "$FAKE_UID" ] || echo "package:$target uid:$FAKE_UID";;
   "notification get $FAKE_MAIN|$target|1|null|$FAKE_UID")
    # The Python fixture supplies either a full synthetic record or an
    # explicit empty value for absence. Unset keeps the default dump below.
    if [ "${FAKE_NOTIFICATION_RECORD+x}" = x ]; then
     [ -n "$FAKE_NOTIFICATION_RECORD" ] || absent "$3"
     printf '%s' "$FAKE_NOTIFICATION_RECORD"
     exit 0
    fi
    cat <<EOF
NotificationRecord(0x00ab12cd: pkg=$target user=UserHandle{$FAKE_MAIN} id=1 tag=null importance=2 key=$3: Notification(channel=device_link_channel_id pri=0))
  uid=$FAKE_UID userId=$FAKE_MAIN
  opPkg=$target
  key=$3
  notification=
    extras={
        android.title=String (Looking for your nearby devices…)
        android.text=String (PRIVATE body)
    }
  publicNotification=
    null
EOF
    ;;
   'notification get '*) absent "$3";;
   *) refuse "$@";;
  esac;;
 *) refuse "$@";;
esac
