# claude-wrapper

A Nix flake providing `mkClaudeWrapper` — a generic [claude-code](https://github.com/anthropics/claude-code) wrapper generator that points claude-code at any Anthropic-compatible `/v1/messages` endpoint: real Anthropic, z.ai, a self-hosted Ollama 0.5+ that speaks the Anthropic API natively, a LiteLLM gateway, etc.

Each tier (opus / sonnet / haiku) is bound to a model via the standard `ANTHROPIC_DEFAULT_*_MODEL` env vars. Auth comes from the environment: an optional `authFile` read at exec time, else the inherited `ANTHROPIC_AUTH_TOKEN`, else a dummy for no-auth endpoints.

## Vision gating

Some models (e.g. `glm-5.2:cloud`) hard-reject image content blocks with HTTP 400 *before* they reason, so a system-prompt "delegate to a multimodal model" can never fire. claude-code has no per-model permissions and its hooks can only add context, not strip an inline image block.

`mkClaudeWrapper` solves this with a tiny stdlib-only Node proxy that rewrites the `model` field on image-bearing requests to that tier's `imageModel`. Each tier has its own `imageModel` defaulting to the tier's own model — so **a tier handles its own images unless you point it elsewhere**. The proxy is only built when some tier overrides its `imageModel`; an all-multimodal endpoint compiles to a **zero-proxy** wrapper that points claude-code straight at the endpoint.

## Usage

### As an overlay (recommended)

```nix
# flake.nix inputs
claude-wrapper.url = "github:mccartykim/claude-wrapper";
claude-wrapper.inputs.nixpkgs.follows = "nixpkgs";

# apply the overlay
nixpkgs.overlays = [ claude-wrapper.overlays.default ];
```

Then customize via the idiomatic callPackage `.override`:

```nix
# Local Ollama, opus is text-only glm-5.2 -> its image requests reroute to kimi.
claude-ollama = pkgs.mkClaudeWrapper.override {
  name = "claude-ollama";
  endpoint = "http://localhost:11434";
  opusModel = "glm-5.2:cloud";
  sonnetModel = "kimi-k2.7-code:cloud";
  haikuModel = "qwen3.5:397b-cloud";
  opusImageModel = "kimi-k2.7-code:cloud";
  dummyAuth = "ollama";
};

# Real Anthropic, all-multimodal -> no rerouting, zero-proxy wrapper.
# Auth read from $ANTHROPIC_AUTH_TOKEN at exec time.
claude-anthropic = pkgs.mkClaudeWrapper.override {
  name = "claude-anthropic";
  endpoint = "https://api.anthropic.com";
  opusModel = "claude-opus-5";
  sonnetModel = "claude-sonnet-5";
  haikuModel = "claude-haiku-4-5-20251001";
};

# Authenticated endpoint with a secret file (e.g. an agenix path).
claude-zai = pkgs.mkClaudeWrapper.override {
  name = "claude-zai";
  endpoint = "https://api.z.ai/api/anthropic";
  opusModel = "glm-5.1";
  sonnetModel = "glm-5-turbo";
  haikuModel = "glm-4.5-air";
  authFile = "/run/agenix/zai-api-key";
};
```

### Standalone build

```bash
nix build github:mccartykim/claude-wrapper#default        # example Anthropic wrapper
nix run   github:mccartykim/claude-wrapper#example-ollama  # example Ollama vision-reroute wrapper
```

## Options

| Option | Default | Description |
| --- | --- | --- |
| `name` | `"claude-wrapped"` | The generated binary name. |
| `endpoint` | `"http://localhost:11434"` | Anthropic-compatible base URL (no `/v1`). |
| `opusModel` / `sonnetModel` / `haikuModel` | Anthropic model ids | The model bound to each claude-code tier. |
| `opusImageModel` / `sonnetImageModel` / `haikuImageModel` | the tier's own model | Model an image-bearing request is rewritten to. Override only for a text-only tier. |
| `authFile` | `null` | Path read for `ANTHROPIC_AUTH_TOKEN` at exec time (must be readable). |
| `dummyAuth` | `"ollama"` | Fallback token when no `authFile` and no inherited `ANTHROPIC_AUTH_TOKEN` (no-auth endpoints ignore it). |
| `proxyPort` | `"4011"` | Local port the vision-rerouting proxy listens on (only used when a tier reroutes). |
| `timeoutMs` | `"3000000"` | `API_TIMEOUT_MS`. |

## License

MIT