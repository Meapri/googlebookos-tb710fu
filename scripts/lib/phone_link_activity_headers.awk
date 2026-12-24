# Bounded on-device header counts only. Do not save/forward dumpsys input.
# Exact short/full framework component spellings; never activity/private UI text.
# Legacy 5/6-token shape. Android 16 QPR2 also prints uid/displayId, so its rows
# are header_format_unknown here: use phone_link_activity_headers_v2.awk.
# Append GB_PHONE_LINK_ACTIVITY_END_V1 <nonce> <producer-exit> unconditionally.
# owner_user/owner_uid: THIS device's main user and target UID (resolve them with
# "phone_link_scalar_capture.sh owner"). Android assigns both per installation.
# Both omitted selects the original development unit, 11/1110128. A failed lookup
# passed as "" is refused, not replaced by that pin: only a never-assigned AWK
# variable equals both "" and 0. Test the globals themselves: busybox awk loses
# that state through a function parameter. User 0 is never an owner under HSUM.
function bind_owner() {
    if(owner_user=="" && owner_user==0 && owner_uid=="" && owner_uid==0) { owner_user="11";owner_uid="1110128" }
    return owner_user ~ /^[1-9][0-9]+$/ && length(owner_user)<=3 && owner_user+0<=214 &&
        owner_uid ~ /^[1-9][0-9]+$/ && length(owner_uid)<=8 &&
        int(owner_uid/100000)==owner_user+0 && owner_uid%100000>=10000 && owner_uid%100000<=19999
}
BEGIN {
    short="com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity"
    full="com.google.ambient.streaming/com.google.ambient.streaming.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity"
    trailer="GB_PHONE_LINK_ACTIVITY_END_V1 "frame_nonce" ";producer=-1
    if(!bind_owner() || length(frame_nonce)!=32 || frame_nonce !~ /^[0-9a-f]+$/) { bad=1;exit 2 }
    owner_token="userId="owner_user
}
{
    lines++;bytes+=length($0)+1
    if(lines>8192 || bytes>1048576 || length($0)>4096 || index($0,"\r")) { bad=1;exit 2 }
    last=$0
    if(index($0,"GB_PHONE_LINK_ACTIVITY_END_V1 ")==1) {
        if(complete || index($0,trailer)!=1) { bad=1;next }
        code=substr($0,length(trailer)+1)
        if(code !~ /^(0|[1-9][0-9]?[0-9]?)$/ || code+0>255) { bad=1;next }
        complete++;producer=code+0;next
    }
    if(complete) { bad=1;next }
    if($1!="ACTIVITY" || ($2!=short && $2!=full))next
    headers++
    if($3 !~ /^[0-9a-fA-F]+$/) { malformed++;next }
    if(NF==5 && $4 ~ /^pid=[1-9][0-9]*$/ && substr($4,5)+0<=4194304 && $5==owner_token) { running++;next }
    if(NF==6 && $4=="pid=(not" && $5=="running)" && $6==owner_token) { not_running++;next }
    if(($5 ~ /^userId=[0-9]+$/ && $5!=owner_token) || ($6 ~ /^userId=[0-9]+$/ && $6!=owner_token)) { other_user++;next }
    malformed++
}
END {
    framed=(!bad && complete==1 && index(last,trailer)==1)
    valid=(framed && producer==0)
    status=!framed?"framing_refused":producer!=0?"producer_failed":malformed?"header_format_unknown":"headers_observed"
    # Partial/failed producers never yield qualified counts, including zero.
    printf "{\"schema_version\":1,\"status\":\"%s\",\"dump_complete\":%s,\"producer_exit_code\":",status,(valid?"true":"false")
    if(framed)printf "%d",producer;else printf "null"
    printf ",\"matching_headers\":%d,\"owner_running_headers\":%d,\"owner_not_running_headers\":%d,\"other_user_headers\":%d,\"malformed_target_headers\":%d}\n",(valid?headers:0),(valid?running:0),(valid?not_running:0),(valid?other_user:0),(valid?malformed:0)
    if(!valid || malformed)exit 2
}
