# Migrate from Kimi Code to DeepSeek Harness (+ remote access)

You've used Kimi Code (or the Kimi CLI). This guide helps you complete the DSH deployment in 3 minutes.

## Concept mapping

| Kimi Code | DeepSeek Harness (DSH) | Notes |
|---|---|---|
| `kimi` CLI | `dsh` CLI | Both are command-line agents |
| Moonshot account | DeepSeek account/Key | Credentials are not interchangeable (see below) |
| / commands (e.g. /init) | Slash commands + skill system | The DSH ecosystem has 550+ plugins to extend |
| Session history | Event-sourced session log | Can fork branches, can export |
| No sandbox concept | Three sandbox tiers (read-only / workspace / full access) | Safer |
| MCP | Built-in `dsh-mcp-client` | Reuse your MCP configuration directly |

## Credentials (note!)

- Kimi uses a Moonshot Key (`sk-...`, from the moonshot.ai platform). **DSH needs a Key from the DeepSeek platform** (platform.deepseek.com); Keys from the two platforms cannot be mixed.
- Good news: if you've previously run DeepSeek models via OpenRouter / Kimi, you very likely **already have a DeepSeek Key** — just reuse it.
- Pass it at install time: `sudo bash install.sh --api-key sk-...`

## 3-minute migration checklist

```bash
curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/server/install.sh -o install.sh
sudo bash install.sh --api-key sk-your-deepseek-key
# Scan the QR code → chat directly on your phone
```

## Coexistence

Kimi Code and DSH can coexist on the same machine (no conflicts). Keep your Kimi session habits (lightweight Q&A) in the original tool,
and use DSH when you need to "remote-control heavy work on the server from your phone."

## Common pitfalls

1. **Mixing up Key platforms**: a Moonshot Key pasted into DSH will fail authentication — look for the Key from `platform.deepseek.com`;
2. **Domestic network**: DSH remote access goes through a Cloudflare tunnel, which is slow on some networks; if speed matters, switch to a named tunnel or self-host a relay (see the main README);
3. **Chinese UI**: the DSH Web GUI ships in Chinese out of the box, no extra configuration;
4. Kimi habit of "one-line small tasks": DSH can do everything, but remember to use goal for long tasks on the phone instead of leaving the page open.
