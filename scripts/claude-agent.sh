# shellcheck shell=bash
# claude-agent - run Claude Code as an isolated system user in projects you
# share, with one user per profile (e.g. work, personal)
#
# Source it, don't run it. Install with ./install.sh, then add to ~/.bashrc:
#   [ -f ~/.claude-agent.sh ] && . ~/.claude-agent.sh
#
# Shares are bindfs mounts that end with your session; `run` mounts them again.
# Run `claude-agent help` for the list of subcommands.
# Setup (agent users, bindfs, sudo): docs/claude-agent.md

# User of the implicit "default" profile, used while no profiles are configured.
AGENT_USER="${AGENT_USER:-claude}"
# Group of all agent users, checked by `profile add`.
AGENT_GROUP="${AGENT_GROUP:-claude-agents}"
# Project registry; the profile files live next to it.
AGENT_CONFIG="${AGENT_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-agent/projects}"

_CLAUDE_AGENT_SUBCOMMANDS="list add remove share unshare shell run profile help"

_claude_agent_help() {
  cat <<EOF
claude-agent [--profile <p>] <command>

claude-agent list                  - projects, their profiles and share status
claude-agent add <name> [path]     - register a project (path defaults to \$PWD)
claude-agent remove <name>         - forget a project (must be unshared)
claude-agent share <name> [path]   - share a project with the agent
claude-agent unshare <name>        - stop sharing a project (in all profiles,
                                     or only in --profile)
claude-agent shell                 - shell as the agent user
claude-agent run [name] [--new] [args...]
                                   - run claude in a project, continuing its
                                     last session (--new, a prompt or -p:
                                     a fresh one); a registered project is
                                     shared first
claude-agent <name> [--new] [args...] - same, short form

claude-agent profile list                    - profiles and their users
claude-agent profile create <p> [user]       - create the user and everything the
                                               profile needs, then add it; shows the
                                               commands and asks first
claude-agent profile add <p> [user]          - add a profile for an existing user
                                               (user: claude-<p>)
claude-agent profile remove <p>              - forget a profile (keeps the user)
claude-agent profile default [<p>]           - show or set the default profile
claude-agent profile set <name> <p>          - profile of a project
claude-agent profile unset <name>            - back to the default profile

The profile is --profile, else the project's own profile, else the default.
--profile on add/share also sets the profile of a project that has none.
Without configured profiles, the profile "default" runs as $AGENT_USER.

share without a path uses the registered path for <name>, or \$PWD if <name>
is not registered yet. share with a path registers/updates <name>.
Only directories inside your home can be shared, not the home itself.
Shares do not survive a logout or reboot; run mounts them again.

Config: $(dirname -- "$AGENT_CONFIG")/
  projects, profiles, project-profiles: "key:value" per line
  default-profile: the default profile name
EOF
}

# ---------- config files ----------

_claude_agent_file() {
  printf '%s/%s\n' "$(dirname -- "$AGENT_CONFIG")" "$1"
}

# print "key<TAB>value" for every "key:value" line of a config file;
# blank lines and lines starting with # are ignored
_claude_agent_kv() {
  [ -f "$1" ] || return 0
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ""|\#*) continue ;; esac
    key="${line%%:*}"
    val="${line#*:}"
    [ "$key" = "$line" ] && continue          # no colon, skip
    case "$val" in "~"|"~/"*) val="$HOME${val#\~}" ;; esac
    printf '%s\t%s\n' "$key" "$val"
  done < "$1"
}

_claude_agent_kv_get() {
  _claude_agent_kv "$1" | awk -F'\t' -v k="$2" '$1 == k { print $2; exit }'
}

# rewrite a config file without <key>, then append "key:value" if given
_claude_agent_kv_set() {
  local file="$1" key="$2" val="$3" tmp
  mkdir -p -- "$(dirname -- "$file")" || return 1
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if [ -f "$file" ]; then
    awk -v k="$key" 'index($0, k ":") != 1' "$file" > "$tmp"
  fi
  [ -n "$val" ] && printf '%s:%s\n' "$key" "$val" >> "$tmp"
  mv -f -- "$tmp" "$file"
}

# projects: "name<TAB>path"
_claude_agent_cfg()       { _claude_agent_kv "$AGENT_CONFIG"; }
_claude_agent_cfg_names() { _claude_agent_cfg | cut -f1; }
_claude_agent_cfg_get()   { _claude_agent_kv_get "$AGENT_CONFIG" "$1"; }
_claude_agent_cfg_write() { _claude_agent_kv_set "$AGENT_CONFIG" "$1" "$2"; }

_claude_agent_project_profile() {
  _claude_agent_kv_get "$(_claude_agent_file project-profiles)" "$1"
}

_claude_agent_valid_name() {
  case "$1" in
    ""|.|..|-*|*/*|*:*|*[[:space:]]*)
      echo "bad name: '$1'" >&2; return 1 ;;
  esac
  case " $_CLAUDE_AGENT_SUBCOMMANDS " in *" $1 "*)
    echo "name '$1' clashes with a subcommand, pick another" >&2; return 1 ;;
  esac
}

# ---------- profiles ----------

# print "profile<TAB>user" for every profile
_claude_agent_profiles() {
  local p
  p="$(_claude_agent_kv "$(_claude_agent_file profiles)")"
  if [ -n "$p" ]; then
    printf '%s\n' "$p"
  else
    printf 'default\t%s\n' "$AGENT_USER"
  fi
}

_claude_agent_profile_names() {
  _claude_agent_profiles | cut -f1
}

_claude_agent_profile_user() {
  _claude_agent_profiles | awk -F'\t' -v k="$1" '$1 == k { print $2; exit }'
}

# the default profile: the one set with `profile default`, else the only one
_claude_agent_default_profile() {
  local d= f names
  f="$(_claude_agent_file default-profile)"
  [ -f "$f" ] && IFS= read -r d < "$f"
  if [ -n "$d" ] && [ -n "$(_claude_agent_profile_user "$d")" ]; then
    echo "$d"; return 0
  fi
  names="$(_claude_agent_profile_names)"
  if [ "$(printf '%s\n' "$names" | wc -l)" -eq 1 ]; then
    echo "$names"; return 0
  fi
  return 1
}

_claude_agent_user_home() {
  getent passwd "$1" | cut -d: -f6
}

# set _CA_PROFILE/_CA_USER/_CA_HOME/_CA_PROJECTS (locals of claude-agent)
_claude_agent_load() {
  _CA_PROFILE="$1"
  _CA_USER="$(_claude_agent_profile_user "$1")"
  if [ -z "$_CA_USER" ]; then
    echo "unknown profile: $1 (see: claude-agent profile list)" >&2; return 1
  fi
  _CA_HOME="$(_claude_agent_user_home "$_CA_USER")"
  if [ -z "$_CA_HOME" ]; then
    echo "user '$_CA_USER' of profile '$1' does not exist, see docs/claude-agent.md" >&2
    return 1
  fi
  _CA_PROJECTS="$_CA_HOME/projects"
}

# load the profile for project <name> (may be empty): --profile, then the
# project's own profile, then the default one
_claude_agent_select() {
  local p="$_CA_OPT_PROFILE"
  [ -z "$p" ] && [ -n "$1" ] && p="$(_claude_agent_project_profile "$1")"
  if [ -z "$p" ] && ! p="$(_claude_agent_default_profile)"; then
    echo "no default profile, run: claude-agent profile default <profile>" >&2
    return 1
  fi
  _claude_agent_load "$p"
}

# ---------- mounts ----------

# print "profile<TAB>name<TAB>source" for every shared (mounted) project
_claude_agent_mounts() {
  local roots
  roots="$(_claude_agent_profiles | while IFS=$'\t' read -r p u; do
    h="$(_claude_agent_user_home "$u")"
    [ -n "$h" ] && printf '%s\t%s/projects/\n' "$p" "$h"
  done)"
  [ -n "$roots" ] || return 0
  findmnt -rn -o SOURCE,TARGET | awk -v roots="$roots" '
    BEGIN {
      n = split(roots, r, "\n")
      for (i = 1; i <= n; i++) { split(r[i], f, "\t"); prof[i] = f[1]; dir[i] = f[2] }
    }
    {
      for (i = 1; i <= n; i++) {
        if (index($2, dir[i]) != 1) continue
        name = substr($2, length(dir[i]) + 1)
        if (name != "" && name !~ /\//) print prof[i] "\t" name "\t" $1
      }
    }'
}

_claude_agent_shared_names() {
  _claude_agent_mounts | cut -f2 | sort -u
}

# is <name> shared (in profile <p>, or in any profile)
_claude_agent_is_shared() {
  _claude_agent_mounts | awk -F'\t' -v n="$1" -v p="$2" '
    $2 == n && (p == "" || $1 == p) { found = 1 } END { exit !found }'
}

# is the share of <name> in the loaded profile dead: bindfs is killed when
# you log out, but the mount is still there and every access to it fails
_claude_agent_is_dead() {
  [ "$(sudo -u "$_CA_USER" sh -c 'test -d "$1" || echo dead' _ "$_CA_PROJECTS/$1")" = dead ]
}

_claude_agent_umount() {
  # lazy for a dead share: the mounts inside it can't be reached
  local how=-R
  _claude_agent_is_dead "$1" && how=-l
  sudo umount "$how" -- "$_CA_PROJECTS/$1"
}

# ---------- subcommands ----------

# print "col<TAB>col..." rows as aligned columns under a header
_claude_agent_table() {
  awk -F'\t' -v header="$1" '
    BEGIN { nc = split(header, h, "\t"); for (j = 1; j <= nc; j++) w[j] = length(h[j]) }
    { rows[NR] = $0; for (j = 1; j < nc; j++) if (length($j) > w[j]) w[j] = length($j) }
    END {
      for (i = 0; i <= NR; i++) {
        split(i ? rows[i] : header, c, "\t"); line = ""
        for (j = 1; j < nc; j++) line = line sprintf("%-" w[j] "s  ", c[j])
        print line c[nc]
      }
    }'
}

_claude_agent_list() {
  local cfg mounts pp def
  cfg="$(_claude_agent_cfg)"
  mounts="$(_claude_agent_mounts)"
  pp="$(_claude_agent_kv "$(_claude_agent_file project-profiles)")"
  def="$(_claude_agent_default_profile)"

  if [ -z "$cfg" ] && [ -z "$mounts" ]; then
    echo "no projects, see: claude-agent help"; return 0
  fi

  {
    printf '%s\n' "$cfg" | while IFS=$'\t' read -r name path; do
      [ -n "$name" ] || continue
      prof="$(printf '%s\n' "$pp" | awk -F'\t' -v n="$name" '$1 == n { print $2; exit }')"
      [ -n "$prof" ] || prof="${def:-?}*"
      shared="$(printf '%s\n' "$mounts" | awk -F'\t' -v n="$name" '
        $2 == n { printf "%s%s", sep, $1; sep = "," }')"
      printf '%s\t%s\t%s\t%s\n' "$name" "$prof" "${shared:--}" "$path"
    done
    # shared but not registered
    printf '%s\n' "$mounts" | while IFS=$'\t' read -r p name src; do
      [ -n "$name" ] || continue
      printf '%s\n' "$cfg" | cut -f1 | grep -qxF -- "$name" && continue
      printf '%s\t%s\t%s\t%s\n' "$name" "-" "$p" "$src (not registered)"
    done
  } | sort | _claude_agent_table $'NAME\tPROFILE\tSHARED IN\tPATH'

  printf '\n* - default profile\n'
}

_claude_agent_add() {
  [ -z "$1" ] && { echo "usage: claude-agent add <name> [path]" >&2; return 1; }
  _claude_agent_valid_name "$1" || return 1
  local src
  src="$(realpath -e -- "${2:-$PWD}")" || return 1
  [ -d "$src" ] || { echo "not a directory: $src" >&2; return 1; }
  _claude_agent_cfg_write "$1" "$src" || return 1
  echo "registered: $1 -> $src"
  _claude_agent_adopt_profile "$1"
}

# --profile on add/share sets the profile of a project that has none
_claude_agent_adopt_profile() {
  [ -n "$_CA_OPT_PROFILE" ] || return 0
  [ -z "$(_claude_agent_project_profile "$1")" ] || return 0
  _claude_agent_kv_set "$(_claude_agent_file project-profiles)" "$1" "$_CA_OPT_PROFILE" || return 1
  echo "profile of $1: $_CA_OPT_PROFILE"
}

_claude_agent_remove() {
  [ -z "$1" ] && { echo "usage: claude-agent remove <name>" >&2; return 1; }
  if _claude_agent_is_shared "$1"; then
    echo "'$1' is shared, run: claude-agent unshare $1" >&2; return 1
  fi
  [ -n "$(_claude_agent_cfg_get "$1")" ] || { echo "unknown project: $1" >&2; return 1; }
  _claude_agent_cfg_write "$1" || return 1
  _claude_agent_kv_set "$(_claude_agent_file project-profiles)" "$1"
  echo "removed: $1"
}

_claude_agent_share() {
  [ -z "$1" ] && { echo "usage: claude-agent share <name> [path]" >&2; return 1; }

  local name="$1" src tgt p u h
  _claude_agent_valid_name "$name" || return 1

  if [ -n "$2" ]; then
    src="$2"
  else
    src="$(_claude_agent_cfg_get "$name")"
    [ -n "$src" ] || src="$PWD"
  fi
  src="$(realpath -e -- "$src")" || return 1
  [ -d "$src" ] || { echo "not a directory: $src" >&2; return 1; }

  # only directories inside your home, not the home itself (keys, configs)
  local home
  home="$(realpath -e -- "$HOME")" || return 1
  case "$src/" in "$home"/?*) ;; *)
    echo "refusing to share $src: only directories inside $home can be shared" >&2
    return 1 ;;
  esac

  # never share an agent's own home (or a part of it) with an agent
  while IFS=$'\t' read -r p u; do
    h="$(_claude_agent_user_home "$u")"
    [ -n "$h" ] || continue
    case "$src/" in "$h"/*)
      echo "refusing to share a path inside $h: $src" >&2; return 1 ;;
    esac
  done < <(_claude_agent_profiles)

  _claude_agent_select "$name" || return 1

  if _claude_agent_is_shared "$name" "$_CA_PROFILE"; then
    if ! _claude_agent_is_dead "$name"; then
      echo "already shared in profile $_CA_PROFILE: $name" >&2; return 1
    fi
    echo "share of $name is dead, mounting it again"
    _claude_agent_umount "$name" || return 1
  fi

  # register or update
  if [ "$(_claude_agent_cfg_get "$name")" != "$src" ]; then
    _claude_agent_cfg_write "$name" "$src" || return 1
  fi
  _claude_agent_adopt_profile "$name"

  tgt="$_CA_PROJECTS/$name"
  local map
  map="$(id -un)/$_CA_USER:@$(id -gn)/@$(id -gn -- "$_CA_USER")"

  sudo -u "$_CA_USER" mkdir -p -- "$tgt" || return 1
  # no "--" here: bindfs appends its own fuse options after the paths
  sudo bindfs --map="$map" "$src" "$tgt" || return 1
  if ! _claude_agent_protect_git "$src" "$tgt"; then
    echo "could not protect $src/.git, not sharing" >&2
    sudo umount -R -- "$tgt"; return 1
  fi
  echo "shared ($_CA_PROFILE): $src -> $tgt"
}

# Mount .git/config and .git/hooks read-only over the share: git runs them
# as you (core.fsmonitor on every `git status`). Commits still work.
_claude_agent_protect_git() {
  local src="$1" tgt="$2" p
  [ -d "$src/.git" ] || return 0
  mkdir -p -- "$src/.git/hooks" || return 1
  for p in config hooks; do
    sudo mount --bind -o ro -- "$src/.git/$p" "$tgt/.git/$p" || return 1
  done
}

_claude_agent_unshare() {
  [ -z "$1" ] && { echo "usage: claude-agent unshare <name>" >&2; return 1; }
  local name="$1" profiles p rc=0
  if [ -n "$_CA_OPT_PROFILE" ]; then
    profiles="$_CA_OPT_PROFILE"
  else
    profiles="$(_claude_agent_mounts | awk -F'\t' -v n="$name" '$2 == n { print $1 }')"
  fi
  if [ -z "$profiles" ] || ! _claude_agent_is_shared "$name" "${_CA_OPT_PROFILE}"; then
    echo "not shared${_CA_OPT_PROFILE:+ in profile $_CA_OPT_PROFILE}: $name" >&2; return 1
  fi
  for p in $profiles; do
    _claude_agent_load "$p" || { rc=1; continue; }
    if _claude_agent_umount "$name"; then
      sudo -u "$_CA_USER" rmdir -- "$_CA_PROJECTS/$name" 2>/dev/null
      echo "unshared ($p): $name"
    else
      rc=1
    fi
  done
  return "$rc"
}

_claude_agent_shell() {
  _claude_agent_select "" || return 1
  # agents have nologin as their shell, so start bash explicitly
  sudo -u "$_CA_USER" -H bash -c 'cd && exec bash -l'
}

_claude_agent_run() {
  local name=
  if [ -n "$1" ] && [ "${1#-}" = "$1" ]; then
    name="$1"; shift
  fi
  _claude_agent_select "$name" || return 1

  local dir="$_CA_PROJECTS"
  if [ -n "$name" ]; then
    if ! _claude_agent_is_shared "$name" "$_CA_PROFILE" || _claude_agent_is_dead "$name"; then
      # share registered projects on demand; an unknown name is more likely
      # a typo than a request to share $PWD
      if [ -z "$(_claude_agent_cfg_get "$name")" ]; then
        echo "unknown project: $name (run: claude-agent share $name [path])" >&2
        return 1
      fi
      _claude_agent_share "$name" || return 1
    fi
    dir="$_CA_PROJECTS/$name"
  fi

  local new=
  if [ "$1" = "--new" ]; then new=1; shift; fi

  local cmd="cd $(printf %q "$dir") || exit 1"
  if [ -z "$new" ] && _claude_agent_should_continue "$@"; then
    # claude keeps sessions in <config>/projects/<cwd with non-alnum -> '-'>;
    # add -c only if one exists, otherwise claude -c fails
    local enc
    enc="$(printf %s "$dir" | sed 's/[^A-Za-z0-9]/-/g')"
    cmd+="; compgen -G \"\${CLAUDE_CONFIG_DIR:-\$HOME/.claude}/projects/$enc/*.jsonl\" >/dev/null && set -- -c \"\$@\""
  fi
  cmd+="; exec ~/.local/bin/claude \"\$@\""
  sudo -u "$_CA_USER" -H bash -lc "$cmd" bash "$@"
}

# continue by default, unless the args start with a word (a subcommand or a
# prompt; pass -c to continue with a prompt), pick a session, print once
# (-p) or ask for help/version
_claude_agent_should_continue() {
  case "$1" in [!-]*) return 1 ;; esac
  local a
  for a in "$@"; do
    case "$a" in
      -c|--continue|-r|--resume|--resume=*|--session-id|--session-id=*|--from-pr*|\
      -p|--print|-h|--help|-v|--version)
        return 1 ;;
    esac
  done
  return 0
}

# ---------- profile subcommands ----------

_claude_agent_profile_list() {
  local def
  def="$(_claude_agent_default_profile)"
  _claude_agent_profiles | while IFS=$'\t' read -r p u; do
    status=""
    entry="$(getent passwd "$u")"
    if [ -z "$entry" ]; then
      status="no such user"
      home="-"
    else
      home="$(printf '%s\n' "$entry" | cut -d: -f6)"
      issues="$(_claude_agent_user_issues "$u")"
      # without a password prompt only; '?' when sudo would ask
      if sudo -n -u "$u" true 2>/dev/null; then
        sudo -n -u "$u" test -x "$home/.local/bin/claude" || issues+="${issues:+, }claude not installed"
      else
        issues+="${issues:+, }claude: ? (needs sudo password)"
      fi
      status="${issues:-ok}"
    fi
    [ "$p" = "$def" ] && p="$p*"
    printf '%s\t%s\t%s\t%s\n' "$p" "$u" "$home" "$status"
  done | _claude_agent_table $'PROFILE\tUSER\tHOME\tSTATUS'
  printf '\n* - default profile\n'
}

# warnings about an agent user that exists: not a system user, not in the group
_claude_agent_user_issues() {
  local u="$1" uid uid_min issues=""
  uid="$(id -u -- "$u")"
  uid_min="$(awk '$1 == "UID_MIN" { print $2 }' /etc/login.defs 2>/dev/null)"
  [ "$uid" -ge "${uid_min:-1000}" ] && issues="not a system user (UID $uid)"
  id -nG -- "$u" | tr ' ' '\n' | grep -qxF -- "$AGENT_GROUP" \
    || issues+="${issues:+, }not in group $AGENT_GROUP"
  printf '%s\n' "$issues"
}

_claude_agent_profile_add() {
  [ -z "$1" ] && { echo "usage: claude-agent profile add <profile> [user]" >&2; return 1; }
  local p="$1" u="${2:-claude-$1}" file entry home issues
  _claude_agent_valid_name "$p" || return 1
  file="$(_claude_agent_file profiles)"

  if [ -n "$(_claude_agent_kv_get "$file" "$p")" ]; then
    echo "profile exists: $p" >&2; return 1
  fi

  entry="$(getent passwd "$u")"
  if [ -z "$entry" ]; then
    cat >&2 <<EOF
no such user: $u, create it with: claude-agent profile create $p $u
or by hand:
  sudo useradd --system --user-group --groups $AGENT_GROUP \\
      --create-home --home-dir /home/$u --shell /usr/sbin/nologin $u
  sudo chmod 700 /home/$u
EOF
    return 1
  fi
  if [ "$(id -u -- "$u")" -eq 0 ] || [ "$u" = "$(id -un)" ]; then
    echo "refusing: $u is root or you" >&2; return 1
  fi
  home="$(printf '%s\n' "$entry" | cut -d: -f6)"
  case "$home/" in "$HOME"/*)
    echo "refusing: home of $u ($home) is inside yours" >&2; return 1 ;;
  esac

  issues="$(_claude_agent_user_issues "$u")"
  [ -n "$issues" ] && echo "warning: $u: $issues" >&2

  # the implicit profile goes away once profiles are configured
  if [ -z "$(_claude_agent_kv "$file")" ] && getent passwd "$AGENT_USER" >/dev/null; then
    echo "note: the implicit profile 'default' ($AGENT_USER) is replaced by configured" \
         "profiles; to keep it: claude-agent profile add default $AGENT_USER" >&2
  fi

  _claude_agent_kv_set "$file" "$p" "$u" || return 1
  echo "added profile $p: user $u, home $home"

  local deffile
  deffile="$(_claude_agent_file default-profile)"
  if [ ! -s "$deffile" ]; then
    printf '%s\n' "$p" > "$deffile" && echo "default profile: $p"
  fi
}

_claude_agent_profile_remove() {
  [ -z "$1" ] && { echo "usage: claude-agent profile remove <profile>" >&2; return 1; }
  local p="$1" file used u
  file="$(_claude_agent_file profiles)"
  u="$(_claude_agent_kv_get "$file" "$p")"
  [ -n "$u" ] || { echo "unknown profile: $p" >&2; return 1; }

  if _claude_agent_mounts | awk -F'\t' -v p="$p" '$1 == p { f = 1 } END { exit !f }'; then
    echo "profile $p has shared projects, unshare them first (claude-agent list)" >&2
    return 1
  fi
  used="$(_claude_agent_kv "$(_claude_agent_file project-profiles)" \
    | awk -F'\t' -v p="$p" '$2 == p { printf "%s%s", s, $1; s = " " }')"
  if [ -n "$used" ]; then
    echo "profile $p is set for: $used (claude-agent profile unset <name>)" >&2
    return 1
  fi

  _claude_agent_kv_set "$file" "$p" || return 1
  local deffile d=
  deffile="$(_claude_agent_file default-profile)"
  [ -f "$deffile" ] && IFS= read -r d < "$deffile"
  [ "$d" = "$p" ] && rm -f -- "$deffile"
  echo "removed profile $p; user $u is kept"
  echo "to delete it, check that nothing is mounted in its home (userdel -r deletes"
  echo "shared projects through bindfs), then delete it:"
  echo "  findmnt -R $(_claude_agent_user_home "$u")   # must print nothing"
  echo "  sudo userdel -r $u"
}

_claude_agent_profile_default() {
  if [ -z "$1" ]; then
    _claude_agent_default_profile || { echo "no default profile" >&2; return 1; }
    return 0
  fi
  [ -n "$(_claude_agent_profile_user "$1")" ] || { echo "unknown profile: $1" >&2; return 1; }
  local f
  f="$(_claude_agent_file default-profile)"
  mkdir -p -- "$(dirname -- "$f")" && printf '%s\n' "$1" > "$f" && echo "default profile: $1"
}

_claude_agent_profile_set() {
  if [ -z "$1" ] || [ -z "$2" ]; then
    echo "usage: claude-agent profile set <project> <profile>" >&2; return 1
  fi
  [ -n "$(_claude_agent_cfg_get "$1")" ] || { echo "unknown project: $1" >&2; return 1; }
  [ -n "$(_claude_agent_profile_user "$2")" ] || { echo "unknown profile: $2" >&2; return 1; }
  _claude_agent_kv_set "$(_claude_agent_file project-profiles)" "$1" "$2" || return 1
  echo "profile of $1: $2"
  local other
  other="$(_claude_agent_mounts | awk -F'\t' -v n="$1" -v p="$2" '$2 == n && $1 != p { print $1 }')"
  [ -n "$other" ] && echo "note: $1 is still shared in: $other (claude-agent --profile <p> unshare $1)"
  return 0
}

_claude_agent_profile_unset() {
  [ -z "$1" ] && { echo "usage: claude-agent profile unset <project>" >&2; return 1; }
  _claude_agent_kv_set "$(_claude_agent_file project-profiles)" "$1" || return 1
  echo "profile of $1: default"
}

# Creates what a profile needs (group, system user, Claude Code, git identity),
# showing every command and asking before running them. Steps already done
# are skipped, so it can be re-run after a failure.
_claude_agent_profile_create() {
  [ -z "$1" ] && { echo "usage: claude-agent profile create <profile> [user]" >&2; return 1; }
  local p="$1" u="${2:-claude-$1}" home name email
  _claude_agent_valid_name "$p" || return 1
  if ! [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    echo "bad user name: '$u'" >&2; return 1
  fi
  if [ -n "$(_claude_agent_kv_get "$(_claude_agent_file profiles)" "$p")" ]; then
    echo "profile exists: $p" >&2; return 1
  fi
  if [ "$u" = "$(id -un)" ] || [ "$u" = root ]; then
    echo "refusing: $u is root or you" >&2; return 1
  fi
  if [ ! -t 0 ]; then
    echo "profile create asks for confirmation, run it in a terminal" >&2; return 1
  fi

  local -a what=() cmds=()
  step() { what+=("$1"); cmds+=("$2"); }

  if ! getent group "$AGENT_GROUP" >/dev/null; then
    step "create group $AGENT_GROUP for all agent users" \
      "sudo groupadd --system $(printf %q "$AGENT_GROUP")"
  fi

  if getent passwd "$u" >/dev/null; then
    home="$(_claude_agent_user_home "$u")"
    if ! id -nG -- "$u" | tr ' ' '\n' | grep -qxF -- "$AGENT_GROUP"; then
      step "add existing user $u to group $AGENT_GROUP" \
        "sudo usermod -aG $(printf %q "$AGENT_GROUP") $(printf %q "$u")"
    fi
  else
    home="/home/$u"
    step "create system user $u (not on the login screen, no login), home $home" \
      "sudo useradd --system --user-group --groups $(printf %q "$AGENT_GROUP") --create-home --home-dir $(printf %q "$home") --shell /usr/sbin/nologin $(printf %q "$u")"
    step "make $home private" \
      "sudo chmod 700 $(printf %q "$home")"
  fi

  # as the agent: start in its home, it can't enter $PWD
  local as="sudo -u $(printf %q "$u") -H bash -c"
  if ! sudo -n -u "$u" test -x "$home/.local/bin/claude" 2>/dev/null; then
    step "install Claude Code for $u (downloads and runs https://claude.ai/install.sh as $u)" \
      "$as 'cd && curl -fsSL https://claude.ai/install.sh | bash'"
  fi

  name="$(git config --global user.name 2>/dev/null)"
  email="$(git config --global user.email 2>/dev/null)"
  if [ -n "$name" ] && [ -n "$email" ]; then
    step "git identity of $u: $name <$email> (commits by the agent carry your name)" \
      "$as 'cd && git config --global user.name \"\$1\" && git config --global user.email \"\$2\"' _ $(printf %q "$name") $(printf %q "$email")"
  fi

  if [ $(( 8#$(stat -c %a -- "$HOME") & 7 )) -ne 0 ]; then
    step "close your home to other users, agents included ($HOME is $(stat -c %a -- "$HOME"))" \
      "chmod o-rwx $(printf %q "$HOME")"
  fi

  echo "profile $p, user $u, home $home"
  command -v bindfs >/dev/null || echo "note: bindfs is not installed, sharing needs it (e.g. sudo apt install bindfs)"
  if [ ${#cmds[@]} -gt 0 ]; then
    echo
    echo "These commands will run:"
    local i
    for i in "${!cmds[@]}"; do
      printf '\n  %d. %s\n     %s\n' "$((i + 1))" "${what[i]}" "${cmds[i]}"
    done
    echo
    local answer
    read -r -p "Run them? [y/N] " answer
    case "$answer" in [yY]|[yY][eE][sS]) ;; *) echo "nothing done"; unset -f step; return 1 ;; esac
    for i in "${!cmds[@]}"; do
      echo "+ ${cmds[i]}"
      if ! eval "${cmds[i]}"; then
        echo "step $((i + 1)) failed; fix it and run the same command again" >&2
        unset -f step; return 1
      fi
    done
  else
    echo "user $u is ready"
  fi
  unset -f step

  _claude_agent_profile_add "$p" "$u" || return 1
  echo "next: claude-agent --profile $p <project>   (log in to the Claude account on the first run)"
}

_claude_agent_profile() {
  case "$1" in
    ""|list)  _claude_agent_profile_list ;;
    create)   shift; _claude_agent_profile_create "$@" ;;
    add)      shift; _claude_agent_profile_add "$@" ;;
    remove)   shift; _claude_agent_profile_remove "$@" ;;
    default)  shift; _claude_agent_profile_default "$@" ;;
    set)      shift; _claude_agent_profile_set "$@" ;;
    unset)    shift; _claude_agent_profile_unset "$@" ;;
    *)        echo "unknown: claude-agent profile $1 (see: claude-agent help)" >&2; return 1 ;;
  esac
}

# ---------- entry point ----------

claude-agent() {
  # set by --profile and _claude_agent_load, seen by the functions called below
  local _CA_OPT_PROFILE= _CA_PROFILE= _CA_USER= _CA_HOME= _CA_PROJECTS=

  while :; do
    case "$1" in
      --profile)
        [ -n "$2" ] || { echo "--profile needs a value" >&2; return 1; }
        _CA_OPT_PROFILE="$2"; shift 2 ;;
      --profile=*)
        _CA_OPT_PROFILE="${1#*=}"; shift ;;
      *) break ;;
    esac
  done
  if [ -n "$_CA_OPT_PROFILE" ] && [ -z "$(_claude_agent_profile_user "$_CA_OPT_PROFILE")" ]; then
    echo "unknown profile: $_CA_OPT_PROFILE (see: claude-agent profile list)" >&2
    return 1
  fi

  case "$1" in
    list)              _claude_agent_list ;;
    add)       shift;  _claude_agent_add "$@" ;;
    remove)    shift;  _claude_agent_remove "$@" ;;
    share)     shift;  _claude_agent_share "$@" ;;
    unshare)   shift;  _claude_agent_unshare "$@" ;;
    shell)             _claude_agent_shell ;;
    run)       shift;  _claude_agent_run "$@" ;;
    profile)   shift;  _claude_agent_profile "$@" ;;
    help|-h|--help)    _claude_agent_help ;;
    "")
      if [ -n "$_CA_OPT_PROFILE" ]; then _claude_agent_run; else _claude_agent_help; fi ;;
    *)                 _claude_agent_run "$@" ;;
  esac
}

# ---------- completion ----------

# projects run can start: shared or registered
_claude_agent_run_names() {
  { _claude_agent_shared_names; _claude_agent_cfg_names; } | sort -u
}

_claude_agent_complete() {
  local cur="${COMP_WORDS[COMP_CWORD]}"
  local words=("${COMP_WORDS[@]}") cword="$COMP_CWORD"
  COMPREPLY=()

  # skip a leading "--profile <p>"
  if [ "${words[1]}" = "--profile" ]; then
    if [ "$cword" -eq 2 ]; then
      COMPREPLY=($(compgen -W "$(_claude_agent_profile_names)" -- "$cur"))
      return
    fi
    words=("${words[0]}" "${words[@]:3}")
    cword=$((cword - 2))
  elif [ "${words[1]#--profile=}" != "${words[1]}" ]; then
    words=("${words[0]}" "${words[@]:2}")
    cword=$((cword - 1))
  fi

  local pos=$((cword - 1))   # index among args after the subcommand

  if [ "$cword" -eq 1 ]; then
    local opts="$_CLAUDE_AGENT_SUBCOMMANDS $(_claude_agent_run_names)"
    [ "$COMP_CWORD" -eq 1 ] && opts+=" --profile"
    COMPREPLY=($(compgen -W "$opts" -- "$cur"))
    return
  fi

  case "${words[1]}" in
    share)
      if [ "$pos" -eq 1 ]; then
        COMPREPLY=($(compgen -W "$(_claude_agent_cfg_names)" -- "$cur"))
      elif [ "$pos" -eq 2 ]; then
        compopt -o filenames
        COMPREPLY=($(compgen -d -- "$cur"))
      fi
      ;;
    add)
      if [ "$pos" -eq 2 ]; then
        compopt -o filenames
        COMPREPLY=($(compgen -d -- "$cur"))
      fi
      ;;
    remove)
      [ "$pos" -eq 1 ] && COMPREPLY=($(compgen -W "$(_claude_agent_cfg_names)" -- "$cur"))
      ;;
    unshare)
      [ "$pos" -eq 1 ] && COMPREPLY=($(compgen -W "$(_claude_agent_shared_names)" -- "$cur"))
      ;;
    run)
      [ "$pos" -eq 1 ] && COMPREPLY=($(compgen -W "$(_claude_agent_run_names)" -- "$cur"))
      [ "$pos" -eq 2 ] && COMPREPLY=($(compgen -W "--new" -- "$cur"))
      ;;
    profile)
      case "$pos" in
        1) COMPREPLY=($(compgen -W "list create add remove default set unset" -- "$cur")) ;;
        2)
          case "${words[2]}" in
            remove|default) COMPREPLY=($(compgen -W "$(_claude_agent_profile_names)" -- "$cur")) ;;
            set|unset)      COMPREPLY=($(compgen -W "$(_claude_agent_cfg_names)" -- "$cur")) ;;
          esac
          ;;
        3)
          [ "${words[2]}" = "set" ] && COMPREPLY=($(compgen -W "$(_claude_agent_profile_names)" -- "$cur"))
          ;;
      esac
      ;;
    *)
      # short form: claude-agent <name> --new
      [ "$cword" -eq 2 ] && COMPREPLY=($(compgen -W "--new" -- "$cur"))
      ;;
  esac
}
complete -F _claude_agent_complete claude-agent
