# Migrate from OpenCode / Cursor to DeepSeek Harness (+ remote access)

You've used OpenCode (open-source agent) or Cursor (in-IDE AI). This guide helps you complete the DSH deployment in 3 minutes.

## Concept mapping

| OpenCode / Cursor | DeepSeek Harness (DSH) | Notes |
|---|---|---|
| OpenCode CLI / Cursor editor | `dsh` CLI + Web GUI | DSH ships with a browser UI, i.e. a "built-in IDE panel" |
| opencode.json config | profile + cordis.patch.yml | More thorough config layering |
| Cursor Rules (.cursorrules) | persona / skill | Project conventions can be migrated |
| Cursor Composer / Agent | Session + goal (long tasks) | Launch long tasks from the phone |
| Multi-model switching (built in) | Model settings page + plugins like `dsh-polyglot` | Ecosystem plugins can connect to any OpenAI-compatible endpoint |
| MCP | Built-in `dsh-mcp-client` | Reuse the same set of MCP servers |

## Credentials

- OpenCode users have most likely configured a **DeepSeek Key** (one of OpenCode's most common backends) → **reuse that same Key directly**;
- Cursor users use a subscription or bring their own Key: if you've used a DeepSeek Key, reuse it too; otherwise open one at [platform.deepseek.com](https://platform.deepseek.com/).
- Pass it at install time: `sudo bash install.sh --api-key sk-...`

## 3-minute migration checklist

```bash
curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/server/install.sh -o install.sh
sudo bash install.sh --api-key sk-your-deepseek-key
# Scan the QR code → chat on your phone; open the URL on a computer and enter the pairing code → add to home screen / install the PWA
```

## Coexistence

- **OpenCode**: coexists with DSH on the same machine with no conflicts; both are local agent tools, so one can run experiments while the other runs production.
- **Cursor**: Cursor handles in-editor completion and refactoring, DSH handles "unattended long tasks on the server + phone remote control" — complementary, not a replacement.

## Common pitfalls

1. **Cursor's project rules won't carry over automatically**: paste the `.cursorrules` content at the start of a DSH session or turn it into a skill;
2. **OpenCode's config is JSON, DSH's is layered YAML**: don't copy it over directly when migrating;
3. The "hot-swap between models" you're used to: DSH's settings page supports it, and the plugin ecosystem has more routing tricks;
4. If remote access asks you to pick a workspace on first open: pick it once on the server machine (or the Key was already auto-configured at install — first-time setup is already much simpler).
