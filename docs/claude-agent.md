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
sudo groupadd --system claude-agents
chmod o-rwx ~                                  # the agents must not read your home
./install.sh claude-agent
echo '[ -f ~/.claude-agent.sh ] && . ~/.claude-agent.sh' >> ~/.bashrc
```

Per profile (`P=work` here):

```bash
P=work
sudo useradd --system --user-group --groups claude-agents \
    --create-home --home-dir /home/claude-$P --shell /usr/sbin/nologin claude-$P
sudo chmod 700 /home/claude-$P
sudo -u claude-$P -H bash -lc 'cd && curl -fsSL https://claude.ai/install.sh | bash'
sudo -u claude-$P -H bash -c 'cd && git config --global user.name "$1" && git config --global user.email "$2"' \
    _ "Your Name" "you@example.com"
claude-agent profile add $P
```

Commands run as an agent start with `cd`: the agent can't enter your current
directory.

- System users (UID < 1000, `nologin`) don't appear on the login screen and
  can't log in.
- You log in to the Claude account on the first run in that profile.
- The agent has no SSH keys: it commits, you push.
- Never add agents to `sudo`, `docker` or similar groups: that's root.
- Agent instructions go to `/home/claude-$P/.claude/CLAUDE.md`.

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

- `claude-agent <name>` shares a registered project first if needed, e.g.
  after a reboot. Arguments after the name go to `claude`.
- `claude-agent help` lists all subcommands.
