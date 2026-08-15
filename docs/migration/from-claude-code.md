# Migrate from Claude Code to DeepSeek Harness (+ remote access)

You already have Claude Code habits. This guide gets DSH deployed in 3 minutes and maps your old habits over.

## Concept mapping

| Claude Code | DeepSeek Harness (DSH) | Notes |
|---|---|---|
| `claude` CLI | `dsh` CLI | Same npm global install |
| CLAUDE.md / memory | System prompt + persona plugin | DSH personas/presets are controlled by plugin combinations |
| subagents | `subagent` / `subagent_fork` tools | The latter can inherit conversation context |
| hooks | Plugins (cordis) | In DSH everything is a plugin; the capability surface is broader |
| checkpoints | Session log (event sourcing) | Auto-persisted; can fork branches |
| `/login` OAuth | DeepSeek API Key | See "Credentials" below |
| Permission modes (plan/auto) | Three sandbox tiers + plan mode | Read-only / workspace write / full access + `/plan` |
| MCP | `dsh-mcp-client` (built in) | Reuse your MCP servers directly |

## Credentials (the most critical step)

- Claude Code logs in via OAuth and has **no API Key**. DSH needs a [DeepSeek API Key](https://platform.deepseek.com/): sign up → top up a small amount → create a Key (`sk-...`).
- Hand the Key to the dsh-remote install script: `sudo bash install.sh --api-key sk-...`, or enter it interactively during install. Once installed, scan the QR code on your phone and you're ready — no further configuration needed.

## 3-minute migration checklist

```bash
# On the server (Ubuntu recommended; for macOS/Windows see the host/ directory)
curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/server/install.sh -o install.sh
sudo bash install.sh --api-key sk-your-key
# A QR code appears in the terminal → scan with your phone → start chatting
```

## Coexistence (no need to pick one)

DSH and Claude Code can live on the same machine: different ports (3080 vs no port) and non-interfering configuration.
Keep running long tasks on the server with Claude Code, and let DSH handle "remote control from your phone" — that works fine.

## Common pitfalls

1. **Wrong Key**: DSH must use a DeepSeek platform Key; Claude's key is not interchangeable;
2. **First web page still asks you to pick a model**: go to Settings → Model and select the deepseek provider;
3. **Used to `/clear`**: DSH uses "New session" instead; you can always go back and view old session history;
4. **Finer-grained permissions**: DSH's sandbox tiers are more low-level than Claude Code's allow list — when denied, first read the sandbox mode note in the prompt.
