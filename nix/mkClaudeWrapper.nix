# mkClaudeWrapper: a generic claude-code wrapper generator.
#
# Produces a wrapped `claude` binary pointed at any Anthropic-compatible
# /v1/messages endpoint (real Anthropic, z.ai, a self-hosted Ollama 0.5+ that
# speaks the Anthropic API natively, a LiteLLM gateway, etc.). Auth comes from
# the environment: an optional authFile read at exec time, else the inherited
# ANTHROPIC_AUTH_TOKEN, else a dummy for no-auth endpoints.
#
# The ONLY transform this wrapper can perform is vision gating. Some models
# (e.g. glm-5.2:cloud) hard-reject image content blocks with HTTP 400 before
# they can reason, so a system-prompt "delegate to a multimodal model" can never
# fire — the bytes arrive first. claude-code has no per-model permissions and
# its hooks can only ADD context, not strip an inline image block. The one place
# that can guarantee a text-only tier never sees an image is a proxy that
# inspects the request body and rewrites the model field on image-bearing
# requests to that tier's image model.
#
# So this package ships a tiny stdlib-only Node proxy, but ONLY when a tier's
# imageModel differs from its own model (needProxy). When every tier handles
# its own images (the default, and the case for any all-multimodal endpoint),
# the proxy is not built and the wrapper points claude-code straight at the
# endpoint — a zero-proxy wrapper. When the proxy runs it streams every request
# straight through unchanged EXCEPT a POST /v1/messages whose body contains an
# image block, which gets its model rewritten. Responses (incl. SSE) pipe back
# untouched. Auth headers pass straight through, so the proxy works for any
# authenticated endpoint too.
#
# Per-tier imageModels default to the tier's own model (a tier handles its own
# images unless you point it elsewhere — only needed for a text-only tier).
# Mirrors systems-flake/pkgs/claude-zai.nix (runCommand + makeWrapper).
{
  lib,
  runCommand,
  writeText,
  writeShellScript,
  makeWrapper,
  claude-code,
  nodejs,
  curl,
  coreutils,
  name ? "claude-wrapped",
  endpoint ? "http://localhost:11434", # anthropic-compatible base (no /v1)
  opusModel ? "claude-opus-5",
  sonnetModel ? "claude-sonnet-5",
  haikuModel ? "claude-haiku-4-5-20251001",
  # Per-tier image fallbacks. Default = the tier's own model, so a tier handles
  # its own images unless you point it elsewhere (only needed for a text-only tier).
  opusImageModel ? opusModel,
  sonnetImageModel ? sonnetModel,
  haikuImageModel ? haikuModel,
  # Auth: if authFile is set, it MUST be readable and supplies ANTHROPIC_AUTH_TOKEN
  # at exec time; else the inherited ANTHROPIC_AUTH_TOKEN env is used; else dummyAuth
  # (a non-empty placeholder so claude-code's SDK starts — no-auth endpoints ignore it).
  authFile ? null,
  dummyAuth ? "ollama",
  proxyPort ? "4011",
  timeoutMs ? "3000000",
}: let
  # The proxy is only needed when some tier reroutes images to a different model.
  # When false, the proxy derivation and nodejs aren't referenced (not built) and
  # the wrapper points claude-code straight at the endpoint.
  needProxy = (opusImageModel != opusModel) || (sonnetImageModel != sonnetModel) || (haikuImageModel != haikuModel);

  # Stdlib-only streaming passthrough + one image-rewrite rule. Model names come
  # from env (set by the launcher) so a single store path serves every variant.
  proxy = writeText "${name}-proxy.js" ''
    const http = require('http'), https = require('https');
    const base = process.env.UPSTREAM_BASE.replace(/\/$/, "");
    const port = parseInt(process.env.PROXY_PORT || '4011', 10);
    const u = new URL(base);
    const mod = u.protocol === 'https:' ? https : http;

    // Per-tier image fallback: tier model -> image model. Default is the tier's
    // own model (no-op); only a text-only tier points elsewhere. An image-bearing
    // request is rewritten to its tier's image model, if different.
    const reroutes = {};
    reroutes[process.env.OPUS_MODEL] = process.env.OPUS_IMAGE;
    reroutes[process.env.SONNET_MODEL] = process.env.SONNET_IMAGE;
    reroutes[process.env.HAIKU_MODEL] = process.env.HAIKU_IMAGE;

    function hasImage(j) {
      try {
        for (const m of j.messages || []) {
          const c = m.content;
          if (Array.isArray(c))
            for (const b of c)
              if (b && (b.type === 'image' || b.type === 'image_url')) return true;
        }
      } catch {}
      return false;
    }

    http.createServer((req, res) => {
      const chunks = [];
      req.on('data', c => chunks.push(c));
      req.on('end', () => {
        let body = Buffer.concat(chunks);
        let out = body;
        // Rewrite ONLY image-bearing requests whose tier has a different image
        // model. Tiers whose imageModel == their own model (the default) pass
        // through unchanged — they handle images themselves.
        if (req.method === 'POST' && req.url.startsWith('/v1/messages')) {
          try {
            const j = JSON.parse(body.toString('utf8'));
            if (hasImage(j) && reroutes[j.model] && reroutes[j.model] !== j.model) {
              j.model = reroutes[j.model];
              out = Buffer.from(JSON.stringify(j));
            }
          } catch {}
        }
        const headers = {...req.headers, host: u.host};
        headers['content-length'] = Buffer.byteLength(out);
        const pr = mod.request({
          protocol: u.protocol, hostname: u.hostname,
          port: u.port || (u.protocol === 'https:' ? 443 : 80),
          path: req.url, method: req.method, headers,
        }, ur => {
          res.writeHead(ur.statusCode, ur.headers);
          ur.pipe(res); // streams SSE responses straight through
        });
        pr.on('error', e => {
          if (!res.headersSent) res.writeHead(502);
          res.end(String(e));
        });
        pr.end(out);
      });
    }).listen(port, '127.0.0.1', () => {
      console.error('${name} proxy 127.0.0.1:' + port + ' -> ' + base +
        ' (image reroutes: ' + Object.entries(reroutes).filter(e => e[0] !== e[1]).map(e => e[0] + '->' + e[1]).join(', ') + ')');
    });
  '';

  # The launcher: set auth (authFile > env > dummy), start the proxy when needed,
  # wait for it, then exec claude-code. The proxy is killed when claude exits.
  startProxy = writeShellScript "${name}-launcher" ''
    set -eu
    # Auth precedence: authFile (if set) > inherited ANTHROPIC_AUTH_TOKEN > dummyAuth.
    ${lib.optionalString (authFile != null) ''
      if [ ! -r "${authFile}" ]; then
        echo "${name}: cannot read authFile ${authFile}" >&2
        exit 1
      fi
      export ANTHROPIC_AUTH_TOKEN="$(${coreutils}/bin/cat "${authFile}")"
    ''}
    if [ -z "''${ANTHROPIC_AUTH_TOKEN:-}" ]; then
      export ANTHROPIC_AUTH_TOKEN="${dummyAuth}"
    fi
    ${lib.optionalString needProxy ''
      export UPSTREAM_BASE="${endpoint}"
      export OPUS_MODEL="${opusModel}"
      export SONNET_MODEL="${sonnetModel}"
      export HAIKU_MODEL="${haikuModel}"
      export OPUS_IMAGE="${opusImageModel}"
      export SONNET_IMAGE="${sonnetImageModel}"
      export HAIKU_IMAGE="${haikuImageModel}"
      export PROXY_PORT="${proxyPort}"
      ${nodejs}/bin/node ${proxy} &
      proxy=$!
      trap 'kill "$proxy" 2>/dev/null || true' EXIT
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        if ${curl}/bin/curl -sf "http://127.0.0.1:${proxyPort}/" >/dev/null 2>&1; then break; fi
        sleep 0.2
      done
    ''}
    exec ${claude-code}/bin/claude "$@"
  '';
in
  runCommand name {nativeBuildInputs = [makeWrapper];} ''
    mkdir -p $out/bin
    makeWrapper ${startProxy} $out/bin/${name} \
      --set ANTHROPIC_BASE_URL "${if needProxy then "http://127.0.0.1:${proxyPort}" else endpoint}" \
      --set ANTHROPIC_DEFAULT_OPUS_MODEL "${opusModel}" \
      --set ANTHROPIC_DEFAULT_SONNET_MODEL "${sonnetModel}" \
      --set ANTHROPIC_DEFAULT_HAIKU_MODEL "${haikuModel}" \
      --set API_TIMEOUT_MS "${timeoutMs}" \
      ${lib.optionalString needProxy "--prefix PATH : ${nodejs}/bin"}
  ''