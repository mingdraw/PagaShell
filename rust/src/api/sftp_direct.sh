# Run inside the initiating SSH exec channel. Never install an identity or
# change the initiating account's SSH configuration.
umask 077
export LC_ALL=C SHELL=/bin/sh
command -v sftp >/dev/null 2>&1 && command -v stat >/dev/null 2>&1 || exit 125
IFS= read -r endpoint && IFS= read -r port && IFS= read -r hostkey || exit 125

# The SFTP subsystem and login shell may have different filesystem roots.
# Validate each file just before its command enters the authenticated client.
matches_file() {
    [ -f "$local_file" ] && [ ! -L "$local_file" ] || return 1
    parent=${local_file%/*}
    physical=$(cd -P "${parent:-/}" 2>/dev/null && pwd -P) || return 1
    [ "${physical%/}/${local_file##*/}" = "$canonical" ] || return 1
    actual=$(stat "$stat_flag" "$stat_fmt" "$local_file" 2>/dev/null) || return 1
    [ "$actual" = "$expected" ]
}

work=$(mktemp -d /tmp/pagashell-sftp.XXXXXXXXXX) || exit 125
trap 'rm -f "$work/peer" "$work/batch" "$work"/agent-* "$work/askpass" "$work/answer"; rmdir "$work"' EXIT
printf 'pagashell-peer %s\n' "$hostkey" >"$work/peer" || exit 125
if stat -c '%s %Y' "$work/peer" >/dev/null 2>&1; then
    stat_flag=-c
    stat_fmt='%s %Y'
else
    stat_flag=-f
    stat_fmt='%z %m'
fi
mkfifo "$work/batch" || exit 125
printf 'PAGA_SFTP_WORK %s\n' "${work##*.}"

IFS= read -r auth || exit 125
set -- -o BatchMode=yes -o PreferredAuthentications=publickey
case "$auth" in
    "$work"/agent-*) set -- "$@" -o "IdentityAgent=$auth" -o IdentityFile=none \
        -o PubkeyAuthentication=host-bound ;;
    native) ;;
    password)
        # Only enabled for an explicitly trusted initiator. The helper contains
        # no secret. The response goes from the SSH channel into a private FIFO.
        command -v dd >/dev/null 2>&1 && mkfifo "$work/answer" || exit 125
        exec 4<>"$work/answer"
        # Open the reader before signalling readiness. It must still own the
        # FIFO if a fast response arrives and closes the last writer.
        printf '%s\n' '#!/bin/sh' \
            'case "$1" in *"assword:"*) ;; *) exit 1 ;; esac' \
            'exec 3<"${0%/*}/answer" || exit 1' \
            'printf "PAGA_SFTP_ASK\n" >&2' \
            'exec cat <&3' >"$work/askpass" || exit 125
        chmod 700 "$work/askpass" || exit 125
        export SSH_ASKPASS="$work/askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=pagashell
        # Put these before -b, which appends its own BatchMode setting.
        set -- -o BatchMode=no -o PreferredAuthentications=password \
            -o NumberOfPasswordPrompts=1 -o PubkeyAuthentication=no -o IdentityAgent=none
        ;;
    *) exit 125 ;;
esac

# This private pipe carries only batch commands. The SSH session remains a
# separate control channel so EOF also stops a client blocked in a data copy.
exec 3<&0
sftp -F /dev/null "$@" -B 258048 -R 64 -b - -P "$port" \
    -o ForwardAgent=no -o ClearAllForwardings=yes \
    -o ConnectTimeout=4 -o ConnectionAttempts=1 \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
    -o StrictHostKeyChecking=yes -o HostKeyAlias=pagashell-peer \
    -o GlobalKnownHostsFile=/dev/null -o UserKnownHostsFile="$work/peer" \
    -o CheckHostIP=no -o UpdateHostKeys=no -o VerifyHostKeyDNS=no \
    -- "$endpoint" 3<&- 4>&- <"$work/batch" &
client=$!
(
    printf '%s\n' '!echo PAGA_SFTP_READY'
    while IFS= read -r local_file <&3; do
        case "$local_file" in
            "PAGA_SFTP_REPLY "*)
                [ "$auth" = password ] || break
                # Only the byte count is an argument. The password is
                # never a shell variable, batch line or environment value.
                dd bs=1 count="${local_file#* }" <&3 >&4 2>/dev/null || break
                exec 4>&-
                continue ;;
            PAGA_SFTP_PING)
                # Force a round trip to the subsystem, even if ssh exited
                # while the batch client was blocked reading the FIFO.
                printf '%s\n' '-cd .' '!echo PAGA_SFTP_ALIVE'
                continue ;;
            /*) ;;
            *) break ;;
        esac
        IFS= read -r canonical <&3 && IFS= read -r expected <&3 &&
            IFS= read -r operation <&3 || break
        if matches_file; then
            printf '%s\n' "$operation" '!echo PAGA_SFTP_DONE'
        else
            printf 'PAGA_SFTP_SKIP\n' >&5
        fi
    done
    kill -TERM "$client" 2>/dev/null
) 5>&1 >"$work/batch" &
guard=$!
exec 4>&-
wait "$client"
status=$?
kill "$guard" 2>/dev/null
wait "$guard" 2>/dev/null
exit "$status"
