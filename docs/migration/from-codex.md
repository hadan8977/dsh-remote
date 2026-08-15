# Migrate from Codex to DeepSeek Harness (+ remote access)

You already have experience with OpenAI Codex (CLI / ChatGPT cloud). This guide helps you install DSH on a server and control it from your phone.

## Concept mapping

| Codex | DeepSeek Harness (DSH) | Notes |
|---|---|---|
| `codex` CLI | `dsh` CLI | Same npm global install |
| AGENTS.md | persona + plugin combination | DSH has no AGENTS.md standard; express it with plugins/presets |
| Background tasks / cloud Agent | goal objective (autonomous continuation with a round budget) | `goal` can be launched from the phone and checked anytime |
| Approval modes (suggest/auto/full-auto) | Three sandbox tiers + approval presets | Similar concept, DSH is finer-grained |
| Cloud multi-Agent | `workflow` (JS script fan-out) | Programmable orchestration, more controllable than Codex's black box |
| MCP | Built-in `dsh-mcp-client` | Reuse directly |

## Credentials

- Codex uses an OpenAI account/Key. DSH uses a [DeepSeek API Key](https://platform.deepseek.com/) — **the two are not interchangeable**, you need a new one.
- One-liner: `sudo bash install.sh --api-key sk-...` (or enter it interactively during install).

## 3-minute migration checklist

```bash
curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/server/install.sh -o install.sh
sudo bash install.sh --api-key sk-your-key
# Scan the terminal QR code → chat directly on your phone; open the URL on a computer and enter the pairing code
```

## Coexistence

Codex CLI and DSH coexist fully: both are npm global packages and don't conflict. Give "changes that need review" to Codex,
and give "long tasks that need remote control" to DSH.

## Common pitfalls

1. **Don't paste your OpenAI Key into DSH** — it's not interchangeable and configuration will fail;
2. Codex's `AGENTS.md` won't take effect automatically: write the project conventions in it as a DSH persona, or paste them at the start of a session;
3. Cloud Codex has a "task finished" notification; DSH's equivalent is `dsh-remote notify-config` (Bark/email push), ready to use right after install;
4. Codex habit of "tossing tasks to the background": in DSH use goal (long tasks) or the `headless` profile (scripting).
