#!/bin/sh
# Read-only helper. All variable input arrives via stdin, never in shell source.
set -eu
export LC_ALL=C PATH=/usr/bin:/bin
test -d /proc/self/fd
command -v sha256sum >/dev/null
command -v head >/dev/null
command -v stat >/dev/null
echo PAGA_HASH_1
IFS= read -r path
test -f "$path"
exec 3< "$path"
fd=/proc/$$/fd/3
test -f "$fd"
before=$(stat -Lc '%d %i %s %y %z' "$fd")
stat -Lc "$$ %s %Y" "$fd"
# Wait until the SFTP side confirms the descriptor and its metadata.
read -r left block
expected=$left
while [ "$left" -gt 0 ]; do
    n=$block
    if [ "$left" -lt "$n" ]; then n=$left; fi
    head -c "$n" <&3 | sha256sum
    left=$((left - n))
done
# Both peers must have consumed the entire prefix, even if head failed
# and the last command in the pipeline still produced a digest.
read -r key consumed rest <"/proc/$$/fdinfo/3"
test "$key" = "pos:" && test "$consumed" = "$expected" || exit 1
if [ "$before" != "$(stat -Lc '%d %i %s %y %z' "$fd")" ]; then
    echo PAGA_CHANGED
    exit 1
fi
echo PAGA_OK
