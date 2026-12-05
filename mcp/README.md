# MCP server

`server/server.py` is a stdio MCP server (JSON-RPC 2.0) over the same local models the app uses.
No network, no cloud calls.

`install.sh` never edits another tool's configuration by default. Adding the Codex
block below is opt-in (`--with-mcp`); DeepSeek Harness is configured through its
Settings UI. The snippets in this directory are the manual route.

## Tools

| Tool | Arguments | Returns |
|---|---|---|
| `transcribe` | `audio_path` (required), `engine` = `auto` \| `sensevoice` \| `whisper` \| `qwen`, `language` (whisper only) | JSON with `text`, `segments[{start,end,text}]`, `engine`, `model`, `audio_seconds`, `infer_seconds`, `rtf` |
| `list_engines` | — | availability and tradeoffs for each engine |

`auto` picks qwen for files ≤120 s and whisper for longer ones.

`transcribe` returns the v0.1-compatible keys (`text`, `segments`, `engine`, `model`,
`audio_seconds`, `infer_seconds`, `rtf`); `list_engines` additionally reports `status`
and `capabilities` (timestamps / progress / language detection). SenseVoice returns
`segments: []` because it has no real segment timestamps.

## Codex

`~/.codex/config.toml`:

```toml
[mcp_servers.stt]
command = "/Users/you/.local/share/stt/.venv/bin/python"
args = ["/Users/you/.local/share/stt/server.py"]
startup_timeout_sec = 60
tool_timeout_sec = 600.0
```

`install.sh` appends this automatically when the file exists.

## DeepSeek Harness

Add the server through Settings → MCP, or extend `~/.dsh/profiles/<profile>/cordis.patch.yml`:

```yaml
- id: mcp-manager
  config:
    servers:
      stt:
        transport: stdio
        command: /Users/you/.local/share/stt/.venv/bin/python
        args:
          - /Users/you/.local/share/stt/server.py
        toolCallTimeoutMs: 600000
```

## Claude Desktop

`~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "stt": {
      "command": "/Users/you/.local/share/stt/.venv/bin/python",
      "args": ["/Users/you/.local/share/stt/server.py"]
    }
  }
}
```

## Cursor

`~/.cursor/mcp.json` uses the same shape as Claude Desktop.

## CLI mode

The same file runs as a one-shot CLI, which is what the app uses:

```sh
"$HOME/.local/share/stt/.venv/bin/python" "$HOME/.local/share/stt/server.py" \
  --cli <file> --engine auto --progress
```

`--progress` writes `@@PROGRESS {"fraction":0.42,"label":"识别中","engine":"whisper"}` lines to stderr.

## Notes

- A missing model makes `transcribe` fail with `engine … unavailable`; run `./install.sh --check`.
- Long files can take minutes: set `tool_timeout_sec` / `toolCallTimeoutMs` to at least 600 s.
- The server loads models lazily; the first qwen call costs ~3 s, SenseVoice ~0.8 s.
- `STT_ROOT` relocates the whole store for the server, the app and the CLI.
