{
  description = "claude-wrapper — generic claude-code wrapper generator for any Anthropic-compatible endpoint";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      pkgsFor = system: import nixpkgs { inherit system; };
    in {
      # Inject `mkClaudeWrapper` into any nixpkgs that applies this overlay.
      # Consumers customize via the idiomatic callPackage `.override`:
      #   pkgs.mkClaudeWrapper.override { endpoint = "..."; opusModel = "..."; ... }
      overlays.default = final: prev: {
        mkClaudeWrapper = final.callPackage ./nix/mkClaudeWrapper.nix { };
      };

      # For consumers that don't use overlays: pass an explicit pkgs + args.
      lib.mkClaudeWrapper = pkgs: args: pkgs.callPackage ./nix/mkClaudeWrapper.nix args;

      packages = forAllSystems (system:
        let pkgs = pkgsFor system; in {
          # Example: real Anthropic, env auth, all-multimodal -> zero-proxy wrapper.
          # Buildable without a key (the key is read at exec time from the env).
          default = pkgs.callPackage ./nix/mkClaudeWrapper.nix {
            name = "claude-anthropic";
            endpoint = "https://api.anthropic.com";
          };
          # Example: local anthropic-native Ollama, opus is text-only glm-5.2 so its
          # image requests are rerouted to the multimodal kimi sonnet via the proxy.
          example-ollama = pkgs.callPackage ./nix/mkClaudeWrapper.nix {
            name = "claude-ollama";
            endpoint = "http://localhost:11434";
            opusModel = "glm-5.2:cloud";
            sonnetModel = "kimi-k2.7-code:cloud";
            haikuModel = "qwen3.5:397b-cloud";
            opusImageModel = "kimi-k2.7-code:cloud";
            dummyAuth = "ollama";
          };
        });
    };
}