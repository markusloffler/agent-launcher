# al — agent launcher

Starts the configured agent CLI with the right agent environment and `gh` account, based on `devenv.yaml` files in the directory tree.

## Usage

```sh
al [--sandbox] [--prompt] [agent args...]
al config
al config create [--open]
al plugin create <name or path> [--open]
al plugin create-local [--open]
al plugin show
al skills
al instructions
al memory [--all]
al trust [PATH...]
al info
```

- `--sandbox` starts `sclaude` / `scopilot` (sandbox wrappers, not included; must be on `PATH`) instead of `claude` / `copilot`. It is removed from the arguments; everything else is passed to the agent.
- Before starting, `al` prints a header and the resolved settings (agent, config dir, gh account, arguments) to stderr, then waits 1 second. `--prompt` waits for a key press instead; pressing Return during that second does the same. Ctrl-C aborts before anything is switched or started.
- `al config` lists the `devenv.yaml` files that apply here (deepest first, each with its `name` and path) and opens the selected one with `open`. Only as the first argument; `al -- config` passes `config` to the agent (e.g. `claude config`).
- `al config create [--open]` creates `./devenv.yaml` with all keys empty. It aborts if the file exists; `--open` then opens it.
- `al plugin create <name or path>` creates an empty plugin and adds it to a `devenv.yaml` (see [New plugin](#new-plugin)). Only as the first argument.
- `al plugin create-local` creates a local plugin for the current directory (see [Local plugin](#local-plugin)). Only as the first argument.
- With `--open`, both open the new plugin folder in Finder.
- `al plugin show` lists the plugins active here (from `devenv.yaml` plus the local plugin). Pick one (or `Exit`, the default), then `Exit`, `Open in Finder`, `Open in Visual Studio Code` or `Open in Typora`.
- `al skills` lists the skills (`skills/<skill>/SKILL.md`, or `<skill>/SKILL.md` if the plugin has no `skills/`) of the plugins active here as `plugin:skill` (plugin name from `plugin.json`). Typing filters the list fuzzily, fzf-style (characters in order, tightest match first). The selected skill folder opens in Visual Studio Code. Only as the first argument.
- `al instructions` lists the instructions files loaded here: `plugin.instructions.md` of each active plugin (by plugin name) and each `devenv.yaml` whose `instructions`/`add_instructions` take effect (deepest first, with its `name`); the generated `.devenv` file is not listed. Fuzzy filtering as in `al skills`; the selected file opens in Typora. Only as the first argument.
- `al memory` lists the instructions files al injects (the `plugin.instructions.md` files from `al instructions`, plus `.devenv/devenv.instructions.md` sized as it would be rendered now, without writing it) with size and an estimated token count (bytes ÷ 4), and a total row. `--all` adds the files the agent loads on its own (skills and `@` imports are not counted):
  - `claude`: `CLAUDE.md`, `.claude/CLAUDE.md`, `CLAUDE.local.md` and `.claude/rules/**/*.md` from the current directory up to `/`; `CLAUDE.md` and `rules/**/*.md` in the config dir (`agent_env`, else `$CLAUDE_CONFIG_DIR`, else `~/.claude`); the auto memory `projects/<git root>/memory/MEMORY.md` there (first 200 lines).
  - `copilot`: `AGENTS.md` from the current directory up to the git root; `CLAUDE.md`, `GEMINI.md`, `.github/copilot-instructions.md` and `.github/instructions/**/*.instructions.md` at the git root; `copilot-instructions.md` in the config dir (`agent_env`, else `$COPILOT_HOME`, else `~/.copilot`).

  Files are grouped, each group with a subtotal: `plugins` (what al injects: plugin instructions and the `.devenv` file), `local` (the project files) and `global` (config-dir files incl. auto memory). Paths inside the current directory are shown relative to it, others with `~`. Prints a plain table to stdout. Only as the first argument.
- `al info` prints an overview to stdout and writes nothing. **Global**: the al script, the plugins dir and its plugins (or a warning if it is missing), the `claude`/`sclaude`/`copilot`/`scopilot` and `gh` binaries, the active `gh` user per host (from `hosts.yml`), and the environment variables al reads or sets. **Here**: the `devenv.yaml` chain with the keys each file sets; `name`, `agent`, `agent_env`, `gh_account` with the file each comes from; the plugins (source, instructions, skill count); agent and sandbox args, the `sandbox` options (missing paths warned); vars and paths; the `.devenv` state (up to date, stale or not written yet); for claude, whether the git root here and the added dirs are trusted; and a launch preview (command and al-related variables, without `--sandbox`). Problems are shown inline as warnings: unknown keys and sandbox options, unsupported agent, missing binaries, `agent_env` or paths that don't exist, `AGENTS.md` instead of `plugin.instructions.md`, a missing `CLAUDE.md` symlink. File lists are left to `al memory`, `al skills` and `al plugin show`. Only as the first argument.
- `al trust [PATH...]` (claude only) marks directories as trusted in the config dir that applies here: `hasTrustDialogAccepted` in `<agent_env or $CLAUDE_CONFIG_DIR>/.claude.json`, else `~/.claude.json`. Without PATHs it trusts the dirs al passes via `--add-dir` (instruction plugins, `.devenv`). Each path is widened to its git root, as Claude does when started there. This stops the per-session trust prompt for those dirs; run it once per config dir. Run it while no Claude session of that config dir is open, which could overwrite the file. Only as the first argument.
- In all pickers, Esc (like Ctrl-C) aborts.
- `AL_DEBUG=1` enables debug logging.
- `al --help` shows al's own help; to pass `--help` (or `--sandbox`) to the agent, put it after `--`: `al -- --help`. The same applies to `--prompt`.

Requires [uv](https://docs.astral.sh/uv/): the script declares its dependencies (Rich, Typer, Questionary, PyYAML) inline (PEP 723) and runs via `uv run --script`.

## Config lookup

`al` collects every `devenv.yaml` from the current directory up to `$HOME` (it aborts if the current directory is not inside `$HOME`). Files are merged per key; deeper files override parent ones.

```yaml
name: My Project              # optional; shown at the top of the header, exported as $DEV_ENVIRONMENT
agent: claude                 # claude | copilot
agent_env: ../agent-env       # optional; relative to this devenv.yaml, or absolute / ~; unset = agent's default
agent_args: --model opus      # optional; replaces inherited args; shell-style split, $VARs and ~ expanded, before CLI args
add_agent_args: --add-dir ~/x # optional; appended to inherited args
sandbox_agent_args: --foo    # optional; like agent_args, only with --sandbox (after agent_args)
add_sandbox_agent_args: --bar # optional; appended to inherited sandbox args
sandbox:                      # optional; only with --sandbox, replaces the inherited block
  allow-dir: [../shared, ~/x] #   paths relative to this devenv.yaml (~ expanded) → --allow-dir <path>
  allow-dir-rw: data          #   → --allow-dir-rw <path>
  profile: play_audio         #   → --profile <name>
  open-network: example.com   #   → --open-network <host>
add_sandbox:                  # optional; appended per option to the inherited block
  allow-dir: ../more
plugins:                      # optional; replaces inherited plugins
  - my-plugin                 #   bare name → <name> next to this devenv.yaml, else $AL_PLUGINS_DIR/<name> (default ~/.config/agent-launcher/plugins)
  - ../my-plugin              #   path (contains / or starts with ~) → relative to this devenv.yaml
add_plugins: [other]          # optional; appended to inherited plugins
instructions: |               # optional; Markdown for the agent, replaces inherited text
  Answer in German.
add_instructions: Be brief.   # optional; appended to inherited instructions
vars:                         # optional; plain values for the agent, merged per name
  TICKET_PREFIX: APP
paths:                        # optional; like vars, resolved relative to this devenv.yaml (~ expanded)
  NOTES: docs
gh_account: my-gh-login       # optional; skips `gh auth switch` if unset
```

Parsed with PyYAML. `plugins` / `add_plugins` are lists (a single string counts as a one-entry list); `vars` / `paths` are mappings of single values; `sandbox` / `add_sandbox` are mappings of the four options above to lists (unknown options are an error); all other values are single strings. An empty key (`key:`) counts as not set, so it inherits; `plugins: []` clears. See [devenv.example.yaml](devenv.example.yaml).

## What it runs

1. `gh auth switch --user <gh_account>` (if set)
2. The agent binary with its config directory set and `--plugin-dir <dir>` per plugin (with `--sandbox` also `--allow-dir <dir>` first, so the sandbox can read it). Order: plugin sandbox flags, `sandbox` flags, plugin flags, `agent_args`, `sandbox_agent_args`, command-line args.

## Local plugin

`al plugin create-local` in `~/code/myapp` creates `~/code/.myapp` with an empty plugin skeleton: `.claude-plugin/plugin.json` (name `myapp-local`), an empty `plugin.instructions.md`, `CLAUDE.md -> plugin.instructions.md`, and `skills/`. It aborts if the folder exists.

On every start, if `../.<current folder name>` exists, al appends it to the plugins from `devenv.yaml`. With `--sandbox` it gets `--allow-dir-rw` instead of `--allow-dir`, so the agent can edit it.

## New plugin

`al plugin create <name or path> [--open]` creates an empty plugin with the same skeleton as `plugin create-local` (`plugin.json` name = folder name). It is created relative to the current directory (a bare name: `./<name>`). It aborts if the folder exists.

It then asks which of the applying `devenv.yaml` files gets the plugin (or `Don't add (only create)`) and appends its path, relative to that `devenv.yaml`, to `add_plugins` there. The file is edited as text (comments and layout kept); a flow list or single value is rewritten as a flow list. `--open` opens the new folder in Finder.

## Plugin instructions

A plugin can carry always-on instructions in `<plugin>/plugin.instructions.md`, plus a symlink `CLAUDE.md -> plugin.instructions.md` (Claude only reads `CLAUDE.md`; Copilot applies `*.instructions.md` up front, but treats an `AGENTS.md` there as "nested" and does not apply it). A plugin still using `AGENTS.md` gets a rename warning. For each such plugin al adds:

- `claude`: `--add-dir=<plugin>` and `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1` (loaded like a `CLAUDE.md`; note the variable also loads `CLAUDE.md` from other `--add-dir` dirs). al warns if the symlink is missing.
- `copilot`: the plugin dir appended to `COPILOT_CUSTOM_INSTRUCTIONS_DIRS`.

The header lists them under `Instructions`.

## Instructions

`instructions` / `add_instructions` hold Markdown text for the agent, merged like `agent_args`: `instructions` replaces the text inherited from parent `devenv.yaml` files, `add_instructions` appends (after `instructions` of the same file); `instructions: ""` clears. The text is written to `.devenv/devenv.instructions.md` (see below) under `## Instructions`, before the variables, and can refer to them by name. Use a YAML block scalar (`|`) for multiple lines.

## Variables and paths

`vars` and `paths` merge per name across all `devenv.yaml` files (deeper wins). Names must be uppercase (`[A-Z][A-Z0-9_]*`), so they stand out in text. A name defined in both `vars` and `paths` is an error.

On every start, al renders them (after the instructions) as Markdown into `.devenv/devenv.instructions.md` next to the deepest `devenv.yaml` (plus `CLAUDE.md -> devenv.instructions.md`, dir `0700`, file `0600`; only rewritten when the content changes) and loads that dir like plugin instructions; with `--sandbox` it also gets `--allow-dir`. Anything the agent sees (instructions, skills, prompts, your messages) can then refer to a value by its name, e.g. "save notes to `NOTES`". No environment variables are exported.

`.devenv/` can contain sensitive values and must not be committed. Add it to your global gitignore once:

```sh
git config --global core.excludesFile   # shows the file, e.g. ~/.config/git/ignore
echo .devenv/ >> ~/.config/git/ignore
```

| agent     | binary (`--sandbox`)   | environment variable |
|-----------|------------------------|----------------------|
| `claude`  | `claude` (`sclaude`)   | `CLAUDE_CONFIG_DIR`  |
| `copilot` | `copilot` (`scopilot`) | `COPILOT_HOME`       |

## Install

In the cloned repo:

```sh
ln -s "$PWD/al" ~/.local/bin/al
```

## Tab completion (zsh)

[`_al`](_al) completes the subcommands (first argument only), `plugin create` / `create-local` / `show`, `--open` and folders, `--sandbox` / `--prompt` / `--help`, and files for agent arguments. Link it into a directory on `fpath` that is set before `compinit` in `~/.zshrc`. In the cloned repo:

```sh
mkdir -p ~/.zfunc
ln -s "$PWD/_al" ~/.zfunc/_al
# ~/.zshrc, before compinit:  fpath=(~/.zfunc $fpath)
```

Then `rm -f ~/.zcompdump*; exec zsh`.
