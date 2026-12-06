# agent-launcher

`al`: agent launcher. Reads `devenv.yaml` files from the current directory up to `$HOME`, switches the gh account, and starts `claude` / `copilot` with config dir, plugins and instructions. Single-file Python script run via `uv run --script`. Usage and keys: [README.md](README.md).

## Directory Structure

```
agent-launcher/
├── al                     # The launcher (uv script) → ~/.local/bin/al
├── _al                    # zsh completion → ~/.zfunc/_al
├── devenv.example.yaml    # Annotated example config
└── README.md              # Usage, devenv.yaml keys, install
```

## Guidelines

- Bare plugin names resolve to `$AL_PLUGINS_DIR`, else `~/.config/agent-launcher/plugins`.
- Keep `README.md`, `devenv.example.yaml`, the `al` docstring/`HELP` and `_al` in sync when changing commands or keys.
- Do not store secrets or credentials here.
