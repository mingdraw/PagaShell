# A fixed, non-interactive command. Neither crontab nor the user's command
# is ever parsed by this shell. Only byte counts are passed as arguments.
set -eu
export LC_ALL=C NO_COLOR=1
umask 077
command -v crontab >/dev/null 2>&1 || exit 40
login=$(id -un) || exit 41
dir=$(mktemp -d /tmp/pagashell-cron.XXXXXXXX) || exit 41
trap 'rm -rf "$dir"' EXIT
trap 'exit 49' HUP INT TERM

read_table() {
    if crontab -l </dev/null >"$dir/current" 2>"$dir/error"; then
        return 0
    else
        status=$?
    fi
    # Only a known "no table" response is an empty table. A permission or
    # connection failure must never be turned into an empty write baseline.
    [ "$status" -eq 1 ] && [ ! -s "$dir/current" ] || return 1
    case $(cat "$dir/error") in
        "no crontab for $login"|"crontab: no crontab for $login"|\
        "crontab: can't open '$login': No such file or directory") return 0 ;;
        *) return 1 ;;
    esac
}

if [ "$1" = write ]; then
    cat >"$dir/payload" || exit 41
    [ "$(wc -c <"$dir/payload")" -eq "$(($2 + $3))" ] || exit 41
    if [ "$2" -eq 0 ]; then
        : >"$dir/original"
        mv "$dir/payload" "$dir/next" || exit 41
    else
        head -c "$2" "$dir/payload" >"$dir/original" || exit 41
        tail -c "+$(($2 + 1))" "$dir/payload" >"$dir/next" || exit 41
    fi
    [ "$(wc -c <"$dir/next")" -eq "$3" ] || exit 41
    read_table || exit 41
    cmp -s "$dir/current" "$dir/original" || exit 42
    crontab - <"$dir/next" >/dev/null 2>&1 || exit 43
    read_table && cmp -s "$dir/current" "$dir/next" || exit 49
else
    read_table || exit 41
fi
now=$(date '+%Y-%m-%dT%H:%M:%S') || exit 49
zone=$(date '+%Z %z') || exit 49
size=$(wc -c <"$dir/current") || exit 49
printf 'PAGASHELL_CRON\t%s\t%s\t%s\t%s\n' "$login" "$now" "$zone" "$size"
cat "$dir/current"
