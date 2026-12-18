# claude-agent

Runs [Claude Code](https://claude.com/claude-code) as a separate system user
that sees only the projects you share with it. Each profile (e.g. `work`,
`personal`) is its own user `claude-<profile>` with its own home, Claude
account and session history.

Projects are shared with [bindfs](https://bindfs.org/) into
`/home/claude-<profile>/projects/<name>`; files the agent creates show up as
yours.

## Setup

Once:

```bash
sudo apt install bindfs
./install.sh claude-agent
echo '[ -f ~/.claude-agent.sh ] && . ~/.claude-agent.sh' >> ~/.bashrc
```

Per profile:

```bash
claude-agent profile create work
```

It creates what's missing (the `claude-agents` group, the system user
`claude-work` with home `/home/claude-work`, Claude Code, your git identity
for the agent) and adds the profile. It prints every command and runs them
only after you confirm. For an existing user: `claude-agent profile add <p> <user>`.

- System users (UID < 1000, `nologin`) don't appear on the login screen and
  can't log in.
- You log in to the Claude account on the first run in that profile.
- The agent has no SSH keys: it commits, you push.
- Never add agents to `sudo`, `docker` or similar groups: that's root.
- Agent instructions go to `/home/claude-<profile>/.claude/CLAUDE.md`.

Optional, no password for running as any agent
(`sudo visudo -f /etc/sudoers.d/claude-agent`):

```
you ALL=(%claude-agents) NOPASSWD: ALL
```

`share` still asks for a password: mounting needs root, and passwordless
`bindfs` as root is as good as root.

## Usage

```bash
claude-agent profile default work         # profile used when none is given
claude-agent profile set billing personal # profile for one project

cd ~/work/billing
claude-agent share billing                # register $PWD as "billing" and share it
claude-agent billing                      # run Claude Code (continues the last session)
claude-agent billing --new                # new session
claude-agent --profile work billing       # run once in another profile
claude-agent list                         # projects, profiles, share status
claude-agent unshare billing
```

- Before deleting an agent user, unshare everything and check
  `findmnt -R /home/claude-<profile>` prints nothing: `userdel -r` deletes
  files through bindfs mounts, i.e. your projects.
- `claude-agent <name>` shares a registered project first if needed, e.g.
  after a logout or reboot. Arguments after the name go to `claude`; a prompt, a
  subcommand or `-p` start a new session (add `-c` to continue).
- `claude-agent help` lists all subcommands.

## Limits

The agent can't read your home, but it edits the shared projects, and
some files there run code as you:

- `.git/config` and `.git/hooks` are mounted read-only for the agent
  (`core.fsmonitor` alone runs on every `git status`, e.g. in your prompt).
  The agent still commits; `git config`, `remote add` or setting an
  upstream fail for it. Submodules (`.git/modules`) are not covered.
- Everything else you run is not covered: `Makefile`, `package.json`
  scripts, `.pre-commit-config.yaml`, IDE run configs (`.idea`, `.vscode`).
  Review the agent's changes before running them.
- `share` accepts only directories inside your home, not the home itself.
