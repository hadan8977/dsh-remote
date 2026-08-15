# Migrate from other tools (domestic Code-family / Copilot / Aider / unlisted tools)

Whatever you used before (Tongyi Lingma, Doubao MarsCode, GitHub Copilot, Aider, Gemini CLI, Qwen Code…),
migrating to DSH only takes three things to remember: **one Key, one command, one scan**.

## Three steps

### Step 1: prepare a DeepSeek API Key

- Sign up at [platform.deepseek.com](https://platform.deepseek.com/) and create an API Key (`sk-...`).
- **No Key from your previous tools is interchangeable** (OpenAI/Moonshot/Anthropic are each their own platform) — unless you've configured a
  DeepSeek model before (many domestic tools default to DeepSeek; that Key can be reused directly).
- Or: was your old tool already calling the DeepSeek official API? Just take the `sk-...` stored in that tool.

### Step 2: deploy with one command

```bash
# On the server (Ubuntu recommended; for macOS / Windows hosts see the compatibility matrix in the main README)
curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/server/install.sh -o install.sh
sudo bash install.sh --api-key sk-your-deepseek-key
```

The script automatically installs Node, DSH, the gateway, the tunnel, the daemon and the watchdog, and finishes configuring the Key.

### Step 3: scan and use

- A QR code appears in the terminal → **scan it with your phone camera → auto-pair → start chatting** (zero input, zero install);
- Computer: open the URL → enter the 8-digit pairing code shown in the terminal;
- Want it "like an app": browser menu → Add to home screen.

## Generic concept mapping

| Common concept in old tools | DSH equivalent |
|---|---|
| Plugin/extension marketplace | Built-in plugin marketplace (550+ plugins) + awesome-dsh-plugin |
| Scheduled tasks | `dsh-remote` watchdog + DSH goal/schedule |
| Multiple models | Switch in the settings page, or connect any endpoint via plugins like `dsh-polyglot` |
| MCP servers | Built-in client, reuse directly |
| Task-completion notification | `sudo dsh-remote notify-config set --bark <URL>` (Bark app phone push) |
| Troubleshooting | `sudo dsh-remote doctor` one-shot health check |

## Common pitfalls (generic version)

1. **Mixing up Key platforms** is behind 90% of configuration failures — look for the official DeepSeek platform;
2. Another agent already running on the server? **No conflict** — DSH uses its own port and directory, so coexist with confidence;
3. URL won't open? Run `dsh-remote health` first: it tells you exactly which layer is the problem — DSH, the gateway, or the tunnel;
4. Got a new phone? Install nothing; just scan to pair.
