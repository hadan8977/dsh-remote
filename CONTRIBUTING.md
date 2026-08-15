# Contributing

Contributions of any kind are welcome: bug reports, feature ideas, docs fixes, and code. By
participating you agree to the [Code of Conduct](CODE_OF_CONDUCT.md).

## Getting started

```bash
git clone https://github.com/hadan8977/dsh-remote.git && cd dsh-remote
# The core suite is pure bash + Node with zero runtime dependencies — no install step needed.
# After a change, run the static checks locally (install Node first on Windows):
node --check server/gateway.js
node --check plugin/lib/index.js
bash -n server/install.sh server/dsh-remote server/watchdog.sh host/macos/*.sh
```

## Repository layout

```
server/install.sh    One-command Linux deployment (embeds gateway/watchdog/CLI/plugin copies;
                     changes must be re-injected — see below)
server/gateway.js    Security gateway (authoritative source)
server/dsh-remote    Ops CLI for Linux (authoritative source)
server/watchdog.sh   Heartbeat watchdog for Linux (authoritative source)
plugin/              Companion notification plugin (npm package dsh-remote-plugin)
host/macos/          macOS host: installer + CLI + watchdog (launchd)
host/windows/        Windows host: installer + CLI + watchdog (Task Scheduler)
docs/migration/      Migration guides from other agent tools
tools/inject.ps1     Injects the authoritative sources into install.sh
```

## Single source of truth

`install.sh` contains **embedded copies** of `gateway.js`, `watchdog.sh`, `dsh-remote`, and the two
plugin files. Change the authoritative files under `server/` and `plugin/` first, then run the
injection script from the repository root:

```powershell
pwsh -File tools/inject.ps1
```

The embedded copies must be byte-identical with the authoritative sources before you commit — CI
verifies this on every PR (it re-runs the injector and diffs `server/install.sh`).

## Pull request rules

- One PR, one thing. English or Chinese both fine.
- Security-relevant changes must describe the threat-model delta in the PR body and update
  `SECURITY.md` where applicable.
- New commands / config options must update `README.md`, `README.zh-CN.md`, `docs/operations.md`,
  and the CLI's usage help.
- Never commit keys, pairing codes, real URLs, or cookie contents.
- CI runs syntax checks for Node, bash, and PowerShell files and the embedded-copy consistency
  check; keep it green.

## Testing

- Gateway (local): `DSH_REMOTE_DIR=<temp dir> DSH_REMOTE_UPSTREAM=127.0.0.1:<port> node server/gateway.js`
- The companion plugin needs a real DSH to load (use an isolated `DSH_HOME` + a fresh port).
- macOS/Windows host scripts should be exercised on a real machine before release; CI only
  validates their syntax.
