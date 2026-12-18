# gists

Bash helpers, sourced from `~/.bashrc`.

| Script | What it does |
|---|---|
| [kubenv](docs/kubenv.md) | Per-terminal kubectl context and namespace |
| [claude-agent](docs/claude-agent.md) | Claude Code as an isolated system user, one per account |

```bash
./install.sh [name...]     # links ~/.<name>.sh -> scripts/<name>.sh
echo '[ -f ~/.kubenv.sh ] && . ~/.kubenv.sh' >> ~/.bashrc
```

`./install.sh --uninstall [name...]` removes the links.

## Tools

| Tool | What it does |
|---|---|
| `tools/sync-gists.sh` | Publishes `scripts/*.sh` to [gists](https://gist.github.com/rayderua). Runs on push to `main`, needs the `GIST_TOKEN` secret (a token with write access to gists) |
| `tools/migrate-agent-home.sh` | Copies an agent user's home into another agent user's home |
