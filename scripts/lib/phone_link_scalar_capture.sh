#!/system/bin/sh
# Fixed read-only producers only. Run ON DEVICE with a pinned owned awk reducer.
# No temporary files, raw forwarding, log dump, private text or settings changes.
# Usage: sh SCRIPT owner
#        sh SCRIPT MODE <32hex frame nonce> <absolute reducer> [auto | USER UID]
# MODE and its reducer (phone_link_*.awk):
#   notification           notification_state_v2     activity-shape  activity_shape
#   activity-v2            activity_headers_v2       feature-log     feature_log_counts_v2
#   permissions-streaming  permission_grants_v2      permissions-gms permission_grants_v2
#   activity               activity_headers (legacy 5/6-token rows; not Android 16+)
# Android assigns the main user and target UID per installation, and under
# headless system user mode (HSUM) user 0 is never the owner. "owner" reports the
# resolved identity; "auto" captures only if that owner is foreground+unlocked.
# USER UID is a caller-bound identity. With neither, the original development
# unit (11/1110128) is assumed, and refused if the device names another main user.
# A refusal exits 2 and prints the owner report instead of a reducer report.
target=com.google.ambient.streaming

number() { # canonical decimal within a range
 case "$1" in ''|*[!0-9]*|0?*) return 1;; esac
 [ "${#1}" -le 9 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}
bound_owner() {
 number "$1" 10 214 && number "$2" 1010000 21419999 &&
  [ "$(($2 / 100000))" -eq "$1" ] &&
  [ "$(($2 % 100000))" -ge 10000 ] && [ "$(($2 % 100000))" -le 19999 ]
}
query() { timeout -s KILL 2 "$@" 2>/dev/null; }
or_null() { if [ -n "$1" ]; then printf '%s' "$1"; else printf null; fi; }
owner_report() { # status; every other field is a bounded scalar or null
 printf '{"schema_version":1,"status":"%s","headless_system_user":%s,"main_user":%s,"foreground_user":%s,"owner_unlocked":%s,"target_uid":%s,"raw_fields_exported":false}\n' \
  "$1" "$(or_null "$headless")" "$(or_null "$main")" "$(or_null "$foreground")" \
  "$(or_null "$unlocked")" "$(or_null "$uid")"
}
# Sets owner_status and the bounded fields above. Only "owner_resolved" passes.
resolve_owner() {
 unlocked= uid= owner_status=
 headless=$(query getprop ro.fw.mu.headless_system_user)
 case "$headless" in true|false) ;; *) headless=;; esac
 foreground=$(query cmd activity get-current-user)
 number "$foreground" 0 21474 || foreground=
 main=$(query cmd user get-main-user)
 number "$main" 0 21474 || main=
 if [ -z "$main" ]; then owner_status=main_user_unresolved; return 1; fi
 if [ "$headless" != true ]; then owner_status=headless_mode_unconfirmed; return 1; fi
 if ! number "$main" 10 214; then owner_status=main_user_refused; return 1; fi
 case "$(query cmd activity get-started-user-state "$main")" in
  RUNNING_UNLOCKED) unlocked=true;;
  *) unlocked=false;;
 esac
 # The filter is a substring match, so require this one exact package row.
 uid=$(query cmd package list packages -U --user "$main" "$target" |
  sed -n "s/^package:$target uid:\([0-9]*\)\$/\1/p")
 if ! bound_owner "$main" "$uid"; then uid=; owner_status=target_uid_unresolved; return 1; fi
 if [ "$foreground" != "$main" ]; then owner_status=owner_not_foreground; return 1; fi
 if [ "$unlocked" != true ]; then owner_status=owner_locked; return 1; fi
 owner_status=owner_resolved
}

if [ "$#" -eq 1 ] && [ "$1" = owner ]; then
 resolve_owner
 owner_report "$owner_status"
 [ "$owner_status" = owner_resolved ] || exit 2
 exit 0
fi

[ "$#" -ge 3 ] && [ "$#" -le 5 ] || exit 2
mode=$1
frame_nonce=$2
reducer=$3
case "$mode" in
 notification|activity|activity-v2|activity-shape|feature-log|permissions-streaming|permissions-gms) ;;
 *) exit 2;;
esac
[ "${#frame_nonce}" -eq 32 ] || exit 2
case "$frame_nonce" in *[!0-9a-f]*) exit 2;; esac
case "$reducer" in /*) ;; *) exit 2;; esac
case "$reducer" in *[!A-Za-z0-9_./-]*) exit 2;; esac
[ "${#reducer}" -le 256 ] && [ -f "$reducer" ] && [ ! -L "$reducer" ] || exit 2
case "$#" in
 3)
  owner_user=11
  owner_uid=1110128
  # Otherwise a wrong pin is indistinguishable from "notification_absent".
  observed=$(query cmd user get-main-user)
  if number "$observed" 0 21474 && [ "$observed" -ne "$owner_user" ]; then
   resolve_owner
   owner_report pinned_owner_mismatch
   exit 2
  fi
  ;;
 4)
  [ "$4" = auto ] || exit 2
  resolve_owner || { owner_report "$owner_status"; exit 2; }
  owner_user=$main
  owner_uid=$uid
  ;;
 5)
  bound_owner "$4" "$5" || exit 2
  owner_user=$4
  owner_uid=$5
  ;;
esac

reduce() {
 LC_ALL=C awk -v frame_nonce="$frame_nonce" -v owner_user="$owner_user" \
  -v owner_uid="$owner_uid" "$@" -f "$reducer"
}
trailer() { printf '\n%s %s %s\n' "$1" "$frame_nonce" "$2"; }
# Each outer limit expires before dumpsys's normal 10s internal deadline; a
# killed partial producer cannot be relabeled complete by a successful awk.
activity() {
 {
  timeout -s KILL "$2" dumpsys activity top
  trailer "$1" "$?"
 } 2>/dev/null | reduce
}
# NUL becomes CR, which these reducers refuse. pipefail keeps a failed filter
# visible in the exit status, so callers must require exit 0 AND valid JSON.
permissions() {
 set -o pipefail || exit 2
 {
  timeout -s KILL 8 dumpsys package "$1"
  trailer GB_PHONE_LINK_PERMISSION_END_V2 "$?"
 } 2>/dev/null | LC_ALL=C tr '\000' '\r' |
  reduce -v input_nul_guarded=1 -v expected_package="$1"
}

case "$mode" in
 notification)
  {
   timeout -s KILL 2 cmd notification get "$owner_user|$target|1|null|$owner_uid"
   trailer GB_PHONE_LINK_NOTIFICATION_END_V2 "$?"
  } 2>/dev/null | reduce
  ;;
 activity) activity GB_PHONE_LINK_ACTIVITY_END_V1 2;;
 activity-v2) activity GB_PHONE_LINK_ACTIVITY_END_V2 5;;
 activity-shape) activity GB_PHONE_LINK_ACTIVITY_SHAPE_END_V1 5;;
 feature-log)
  set -o pipefail || exit 2
  {
   # --uid, not --pid: under HSUM several users can run this package, and a
   # restart changes the PID. logcat applies --uid AFTER its own -t tail, so
   # "-t N --uid" would drop owner lines; filter first, then bound the count.
   timeout -s KILL 5 logcat -d -v raw --uid="$owner_uid" | tail -n 2000
   trailer GB_PHONE_LINK_FEATURE_LOG_END_V2 "$?"
  } 2>/dev/null | LC_ALL=C tr '\000' '\r' | reduce -v input_nul_guarded=1
  ;;
 permissions-streaming) permissions "$target";;
 permissions-gms) permissions com.google.android.gms;;
esac
