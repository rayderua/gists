#!/usr/bin/env bash
# Copies an agent user's home into another agent user's home, e.g. the old
# `claude` user into the profile user `claude-work`:
#
#   sudo tools/migrate-agent-home.sh [--dry-run] <from-user> <to-user>
#
# - copies everything except ~/projects (bindfs shares), VirtualBox VMs and
#   Vagrant machine state (.vagrant/): VMs are per user, recreate them with
#   `vagrant up` as the new user;
# - files already in the new home are overwritten, including the Claude login;
# - moves Claude session history to the new project paths and rewrites
#   /home/<from> to /home/<to> in Claude's files and in symlinks;
# - leaves the old home untouched: delete it once the new one works.
#
# Run it while no process of <from-user> is running.

set -euo pipefail

dry=0
if [ "${1:-}" = "--dry-run" ]; then dry=1; shift; fi
if [ $# -ne 2 ]; then
    sed -n '2,15s/^# \{0,1\}//p' "$0"; exit 1
fi
from="$1" to="$2"

die() { echo "error: $*" >&2; exit 1; }
run() { if [ "$dry" = 1 ]; then echo "would run: $*"; else "$@"; fi; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"
from_home="$(getent passwd "$from" | cut -d: -f6)" || true
to_home="$(getent passwd "$to" | cut -d: -f6)" || true
[ -n "$from_home" ] || die "no such user: $from"
[ -n "$to_home" ] || die "no such user: $to"
[ "$from_home" != "$to_home" ] || die "both users have the same home: $to_home"
[ -d "$from_home" ] && [ -d "$to_home" ] || die "a home directory is missing"

# Anything mounted inside a home (bindfs shares) is someone else's data:
# copying would duplicate it, and `userdel -r` later would delete it.
mounted="$(findmnt -rn -o TARGET | awk -v a="$from_home/" -v b="$to_home/" \
    'index($0 "/", a) == 1 || index($0 "/", b) == 1')"
if [ -n "$mounted" ]; then
    echo "error: mounted inside $from_home or $to_home, unmount first:" >&2
    printf '  %s\n' $mounted >&2
    echo "  e.g. sudo umount $from_home/projects/*" >&2
    exit 1
fi

if pgrep -u "$from" >/dev/null; then
    echo "processes of $from are running, stop them first:" >&2
    ps -o pid,args -u "$from" >&2
    exit 1
fi
if command -v VBoxManage >/dev/null \
    && [ -n "$(sudo -u "$from" -H VBoxManage list runningvms 2>/dev/null)" ]; then
    die "VMs of $from are running, halt them first (e.g. sudo -u $from -H bash -c 'cd ~/vagrant/devbox && vagrant halt')"
fi

echo "copy: $from_home/ -> $to_home/ (as $to)"
rsync_opts=(-aH --chown="$to:$to"
    --exclude=/projects/
    --exclude="/VirtualBox VMs/"
    --exclude=/.config/VirtualBox/
    --exclude=.vagrant/)
if [ "$dry" = 1 ]; then
    { rsync "${rsync_opts[@]}" -n --itemize-changes "$from_home/" "$to_home/" | sed 's/^/  /' | head -40; } || true
    echo "  ..."
else
    rsync "${rsync_opts[@]}" --info=progress2 "$from_home/" "$to_home/"
fi

# rsync skips files with the same size and mtime; the login must win anyway
if [ -f "$from_home/.claude/.credentials.json" ]; then
    echo "login: copy $from_home/.claude/.credentials.json"
    run install -D -m 600 -- "$from_home/.claude/.credentials.json" "$to_home/.claude/.credentials.json"
fi

# Claude keeps session history per working directory, encoded with every
# non-alphanumeric character as '-': /home/claude/projects/x ->
# -home-claude-projects-x. Move it to the new paths.
enc() { printf %s "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
from_enc="$(enc "$from_home")" to_enc="$(enc "$to_home")"
projects="$to_home/.claude/projects"
if [ -d "$projects" ] || [ "$dry" = 1 ]; then
    for d in "$from_home/.claude/projects/$from_enc" "$from_home/.claude/projects/$from_enc"-*; do
        [ -d "$d" ] || continue
        name="${d##*/}"
        new="$to_enc${name#"$from_enc"}"
        echo "history: $name -> $new"
        if [ "$dry" = 0 ]; then
            if [ -e "$projects/$new" ]; then
                cp -a -- "$projects/$name/." "$projects/$new/" && rm -rf -- "${projects:?}/$name"
            else
                mv -- "$projects/$name" "$projects/$new"
            fi
        fi
    done
fi

# Paths inside Claude's own files: settings, plugin registry, transcripts.
echo "rewrite: $from_home -> $to_home in $to_home/.claude.json and $to_home/.claude/**/*.{json,jsonl,md}"
if [ "$dry" = 0 ]; then
    export FROM_HOME="$from_home" TO_HOME="$to_home" FROM_ENC="$from_enc" TO_ENC="$to_enc"
    {
        [ -f "$to_home/.claude.json" ] && printf '%s\0' "$to_home/.claude.json"
        find "$to_home/.claude" -type f \( -name '*.json' -o -name '*.jsonl' -o -name '*.md' \) -print0
    } | xargs -0 -r perl -pi -e '
        s{\Q$ENV{FROM_HOME}\E(?![\w.-])}{$ENV{TO_HOME}}g;
        s{\Q$ENV{FROM_ENC}\E(?=-|\b)}{$ENV{TO_ENC}}g;'
fi

# Symlinks that point into the old home (e.g. ~/.local/bin/claude); found in
# the old home, so a dry run lists them too.
find "$from_home" -xdev \( -path "$from_home/projects" -o -path "$from_home/VirtualBox VMs" \) -prune \
    -o -type l -print0 |
while IFS= read -r -d '' l; do
    t="$(readlink -- "$l")"
    rel="${l#"$from_home"/}"
    case "$t" in "$from_home"/*)
        echo "symlink: $rel -> $to_home/${t#"$from_home"/}"
        run ln -sfn -- "$to_home/${t#"$from_home"/}" "$to_home/$rel"
        run chown -h "$to:$to" "$to_home/$rel"
        ;;
    esac
done

run chown -R "$to:$to" "$to_home"
run chmod 700 "$to_home"

if [ "$dry" = 0 ]; then
    echo
    echo "other files that still mention $from_home (review by hand):"
    { grep -rIl --exclude-dir=projects --exclude-dir=.claude --exclude-dir=.cache \
        -e "$from_home/" -e "$from_home\$" "$to_home" 2>/dev/null | sed 's/^/  /' | head -20; } || true
fi

[ "$dry" = 1 ] && status="dry run done, nothing changed" || status="done"
cat <<EOF

$status. Next:
  - check: claude-agent --profile <profile> <project>    (history and login should be there)
  - recreate VMs as $to, e.g.:
      sudo -u $to -H bash -lc 'cd ~/vagrant/devbox && vagrant up'
  - once all works, remove the old VMs and user ($from); not done here.
    Before 'userdel -r $from', make sure nothing is mounted in its home,
    or the shared projects get deleted with it:
      findmnt -R $from_home      # must print nothing
EOF
