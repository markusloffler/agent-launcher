#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["rich>=14", "typer>=0.16", "questionary>=2", "pyyaml>=6"]
# ///
"""al — agent launcher.

Collects devenv.yaml files from the current directory up to $HOME (deeper
files override parents per key), switches the gh account, and starts the
configured agent CLI with its config directory set via environment variable.
Plugins from plugins/add_plugins are passed as --plugin-dir (plus
--allow-dir with --sandbox); a plugin's plugin.instructions.md is loaded as
instructions
(claude: --add-dir with CLAUDE.md loading enabled, copilot:
COPILOT_CUSTOM_INSTRUCTIONS_DIRS). Arguments from agent_args (plus
sandbox_agent_args with --sandbox) in devenv.yaml come before command-line args.
With --sandbox, the sandbox/add_sandbox blocks (allow-dir, allow-dir-rw,
profile, open-network) are passed as --<option> <value> after the plugin flags.
A local plugin in ../.<current folder name> (created by `al plugin create-local`)
is always added, with --allow-dir-rw under --sandbox.
instructions/add_instructions (Markdown text) and vars/paths are rendered into .devenv/ next to the deepest
devenv.yaml and loaded as instructions the same way.
`al config` lists the devenv.yaml files and opens the selected one;
`al config create [--open]` creates ./devenv.yaml with all keys empty.
`al plugin create <name or path> [--open]` creates an empty plugin and appends it
to add_plugins of a selected devenv.yaml.
`al skills` lists the skills of the active plugins and opens the selected one
in Visual Studio Code; `al instructions` lists the loaded instructions
(plugin files, devenv.yaml files with instructions) and opens one in Typora;
`al memory [--all]` lists the instructions files al injects (--all: also
those the agent loads itself) with size and estimated tokens, plus a total.
`al info` prints an overview of al and the config that applies here.
`al trust [PATH...]` marks the git roots of PATHs (default: the dirs passed
via --add-dir) as trusted in the Claude config dir that applies here.
Set AL_DEBUG=1 for debug logging.
"""

HELP = """Start the agent configured by the devenv.yaml files from the current
directory up to $HOME (see README.md).

Commands (only as the first argument):

  al [--sandbox] [--prompt] [ARGS...]   start the agent, ARGS are passed on
  al config                             open one of the devenv.yaml files
  al config create [--open]             create ./devenv.yaml with empty keys
  al plugin create NAME|PATH [--open]   create a plugin, add it to a devenv.yaml
  al plugin create-local [--open]       create ../.<folder>, always loaded
  al plugin show                        list the active plugins, open one
  al skills                             list the active plugins' skills, open one
  al instructions                       list the loaded instructions files, open one
  al memory [--all]                     list the injected (--all: all) instructions files with sizes
  al trust [PATH...]                    trust PATHs' repos (default: added dirs) in the config dir
  al info                               overview of al and the config here, with warnings

Agent options go after --, e.g. al -- --help. AL_DEBUG=1 logs debug output.
"""

import json
import logging
import os
import re
import shlex
import select
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Annotated, NoReturn

import questionary
import questionary.prompts.common
import typer
import yaml
from rich import box
from rich.console import Console
from rich.logging import RichHandler
from rich.markup import escape
from rich.panel import Panel
from rich.table import Table
from rich.theme import Theme
from rich.traceback import install as install_rich_traceback

CONFIG_NAME = "devenv.yaml"
START_DELAY_SECONDS = 1
ESC_TIMEOUT_SECONDS = 0.05  # pickers: Esc aborts after this
NAME_ENV_VAR = "DEV_ENVIRONMENT"  # exported with `name`, e.g. for a status line
ARG_KEYS = ("agent_args", "sandbox_agent_args")  # each also has an add_ variant
LIST_KEYS = ("plugins", "add_plugins")  # YAML list (or a single string)
MAP_KEYS = ("vars", "paths")  # YAML mapping name: value, merged per name
TEXT_KEYS = ("instructions", "add_instructions")  # Markdown, rendered into .devenv
SANDBOX_KEYS = ("sandbox", "add_sandbox")  # mapping option: list, only with --sandbox
# Options in a sandbox block, each passed as --<option> <value> per entry;
# True: the values are paths, resolved relative to the devenv.yaml (~ expanded)
SANDBOX_OPTIONS = {
    "allow-dir": True,
    "allow-dir-rw": True,
    "profile": False,
    "open-network": False,
}
KEYS = (
    "name",
    "agent",
    "agent_env",
    *ARG_KEYS,
    *(f"add_{key}" for key in ARG_KEYS),
    *LIST_KEYS,
    *TEXT_KEYS,
    *MAP_KEYS,
    *SANDBOX_KEYS,
    "gh_account",
)
# Plugin instructions; Copilot loads *.instructions.md from
# COPILOT_CUSTOM_INSTRUCTIONS_DIRS up front (an AGENTS.md there only counts as
# "nested" and is not applied), Claude reads a CLAUDE.md symlink to it.
INSTRUCTIONS_FILE = "plugin.instructions.md"
LEGACY_INSTRUCTIONS_FILE = "AGENTS.md"
CLAUDE_MD_ENV_VAR = "CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD"
COPILOT_INSTRUCTIONS_ENV_VAR = "COPILOT_CUSTOM_INSTRUCTIONS_DIRS"
LOCAL_PLUGIN_SUFFIX = "-local"  # plugin.json name of the local plugin: <folder>-local
# Bare plugin names not found next to the devenv.yaml resolve here:
# $AL_PLUGINS_DIR, else $XDG_CONFIG_HOME (~/.config)/agent-launcher/plugins
PLUGINS_DIR = Path(
    os.environ.get("AL_PLUGINS_DIR")
    or Path(os.environ.get("XDG_CONFIG_HOME") or "~/.config").expanduser()
    / "agent-launcher"
    / "plugins"
).expanduser()
# instructions and vars/paths are rendered into <dir of deepest devenv.yaml>/.devenv/
# and loaded like plugin instructions (CLAUDE.md symlink for Claude)
VARIABLE_NAME = re.compile(r"[A-Z][A-Z0-9_]*")  # names in vars/paths
DEVENV_DIR = ".devenv"
DEVENV_INSTRUCTIONS_FILE = "devenv.instructions.md"
DEVENV_HEADER = """\
# devenv

Generated by al from devenv.yaml (do not edit; change devenv.yaml instead).
"""
DEVENV_VARIABLES_INTRO = """\
Values for this environment. Wherever a name below appears (instructions, skills,
prompts, the user's messages), it means this value.
"""


@dataclass(frozen=True, slots=True)
class Agent:
    binary: str
    sandbox_binary: str
    env_var: str  # environment variable receiving the config directory


AGENTS = {
    "claude": Agent("claude", "sclaude", "CLAUDE_CONFIG_DIR"),
    "copilot": Agent("copilot", "scopilot", "COPILOT_HOME"),
}

theme = Theme(
    {
        "info": "cyan",
        "success": "bold green",
        "warning": "bold yellow",
        "error": "bold red",
        "muted": "dim",
        "accent": "bold magenta",
        "path": "bright_blue",
    }
)
console = Console(theme=theme)
err_console = Console(theme=theme, stderr=True)
log = logging.getLogger("al")


def error(message: str) -> None:
    err_console.print(f"❌ [error]al:[/error] {message}", highlight=False)


class AlError(Exception):
    """Base class for errors reported to the user."""


class ConfigError(AlError):
    """Invalid or missing devenv.yaml configuration."""


class LaunchError(AlError):
    """The gh switch or agent start failed."""


@dataclass(slots=True)
class Config:
    values: dict[str, str] = field(
        default_factory=dict
    )  # name, agent, agent_env, gh_account
    args: dict[str, list[str]] = field(
        default_factory=lambda: {key: [] for key in ARG_KEYS}
    )  # agent_args, sandbox_agent_args
    sandbox: dict[str, list[str]] = field(
        default_factory=dict
    )  # sandbox option -> values (paths resolved)
    plugins: list[str] = field(default_factory=list)  # resolved plugin dirs
    local_plugin: str | None = None  # writable under --sandbox (also in plugins)
    instructions: list[str] = field(default_factory=list)  # Markdown blocks
    instruction_sources: list[Path] = field(default_factory=list)  # devenv.yaml per block
    vars: dict[str, str] = field(default_factory=dict)
    paths: dict[str, str] = field(default_factory=dict)  # resolved
    var_sources: dict[str, Path] = field(default_factory=dict)  # name -> devenv.yaml
    value_sources: dict[str, Path] = field(default_factory=dict)  # key -> devenv.yaml
    plugin_sources: dict[str, Path] = field(default_factory=dict)  # dir -> devenv.yaml
    root: Path | None = None  # dir of the deepest devenv.yaml (holds .devenv)
    devenv_dir: str | None = None  # rendered .devenv dir (set before launch)


def scalar(path: Path, key: str, value: object) -> str:
    if isinstance(value, (list, dict)):
        raise ConfigError(f"{path}: {key} must be a single value")
    return "" if value is None else str(value)


def string_list(path: Path, key: str, value: object) -> list[str]:
    """A YAML list of strings; a single value counts as a one-entry list."""
    items = value if isinstance(value, list) else [value]
    return [scalar(path, key, item) for item in items if item is not None]


def string_map(path: Path, key: str, value: object) -> dict[str, str]:
    """A YAML mapping of name: single value; empty values count as not set."""
    if not isinstance(value, dict):
        raise ConfigError(f"{path}: {key} must be a mapping of 'name: value'")
    return {
        str(name): scalar(path, f"{key}.{name}", item)
        for name, item in value.items()
        if item is not None
    }


def sandbox_map(path: Path, key: str, value: object) -> dict[str, list[str]]:
    """A YAML mapping of sandbox option: list of strings (a single value
    counts as a one-entry list). Options are not checked here."""
    if not isinstance(value, dict):
        raise ConfigError(f"{path}: {key} must be a mapping of 'option: [values]'")
    return {
        str(option): string_list(path, f"{key}.{option}", items)
        for option, items in value.items()
        if items is not None
    }


def unknown_sandbox_options(values: dict) -> list[str]:
    """Options in the sandbox blocks of a parsed devenv.yaml that are not in
    SANDBOX_OPTIONS, as key.option."""
    return [
        f"{key}.{option}"
        for key in SANDBOX_KEYS
        if isinstance(values.get(key), dict)
        for option in values[key]
        if option not in SANDBOX_OPTIONS
    ]


def parse_yaml(path: Path) -> dict[str, str | list[str] | dict]:
    """Read a devenv.yaml: LIST_KEYS become lists of strings, MAP_KEYS
    mappings of strings, SANDBOX_KEYS mappings of lists, all other values
    strings. Empty keys (`key:`) count as not set."""
    try:
        data = yaml.safe_load(path.read_text())
    except yaml.YAMLError as e:
        raise ConfigError(f"{path}: invalid YAML: {e}") from e
    if data is None:
        return {}
    if not isinstance(data, dict):
        raise ConfigError(f"{path}: expected a mapping of 'key: value'")
    return {
        str(key): string_list(path, key, value)
        if key in LIST_KEYS
        else string_map(path, key, value)
        if key in MAP_KEYS
        else sandbox_map(path, key, value)
        if key in SANDBOX_KEYS
        else scalar(path, key, value)
        for key, value in data.items()
        if value is not None
    }


def resolve_plugin(path: Path, entry: str) -> str:
    """Anything containing / or starting with ~ is a path relative to the
    devenv.yaml defining it. A bare name is looked up next to that
    devenv.yaml first, then in PLUGINS_DIR."""
    if "/" in entry or entry.startswith("~"):
        candidates = [(path.parent / Path(entry).expanduser()).resolve()]
    else:
        candidates = [(path.parent / entry).resolve(), PLUGINS_DIR / entry]
    if (plugin := next((c for c in candidates if c.is_dir()), None)) is None:
        tried = " or ".join(tilde(c) for c in candidates)
        raise ConfigError(f"{path}: plugin '{entry}' not found ({tried})")
    return str(plugin)


def find_configs(cwd: Path, home: Path) -> list[Path]:
    """Return devenv.yaml files from home down to cwd (shallowest first)."""
    if cwd != home and home not in cwd.parents:
        raise ConfigError(
            f"current directory {cwd} is not inside home directory {home}"
        )
    configs = []
    directory = cwd
    while True:
        if (candidate := directory / CONFIG_NAME).is_file():
            configs.append(candidate)
        if directory == home:
            break
        directory = directory.parent
    return list(reversed(configs))


def expand_arg(arg: str) -> str:
    """Expand environment variables ($VAR, ${VAR}; unset ones are kept) and a
    leading ~, also after '=' (e.g. --dir=~/x).

    Uses os.path.expanduser rather than Path.expanduser so the argument is not
    normalized (trailing slashes etc. are kept).
    """
    arg = os.path.expandvars(arg)
    option, sep, value = arg.partition("=")
    if sep and option.startswith("-") and value.startswith("~"):
        return f"{option}={os.path.expanduser(value)}"
    return os.path.expanduser(arg)


def split_args(path: Path, key: str, value: str) -> list[str]:
    try:
        return [expand_arg(arg) for arg in shlex.split(value)]
    except ValueError as e:
        raise ConfigError(f"{path}: invalid {key}: {e}") from e


def merge_variables(config: Config, path: Path, key: str, entries: dict[str, str]) -> None:
    """Merge vars or paths of one devenv.yaml into config, overriding per name.
    Paths resolve relative to that file (~ expanded). Names are uppercase; a
    name may not be both a var and a path."""
    target, other = (
        (config.paths, config.vars) if key == "paths" else (config.vars, config.paths)
    )
    for name, value in entries.items():
        if not VARIABLE_NAME.fullmatch(name):
            hint = f", e.g. {name.upper()}" if VARIABLE_NAME.fullmatch(name.upper()) else ""
            raise ConfigError(
                f"{path}: {key}.{name}: names must be uppercase (A-Z, 0-9, _; "
                f"starting with a letter){hint}"
            )
        if name in other:
            raise ConfigError(
                f"'{name}' is defined in both vars and paths "
                f"({tilde(config.var_sources[name])}, {tilde(path)})"
            )
        if key == "paths":
            value = str((path.parent / Path(value).expanduser()).resolve())
        target[name] = value
        config.var_sources[name] = path


def merge_sandbox(config: Config, path: Path, key: str, options: dict[str, list[str]]) -> None:
    """Merge a sandbox block of one devenv.yaml into config: `sandbox`
    replaces the inherited block, `add_sandbox` appends per option. Path
    options resolve relative to that file (~ expanded)."""
    if key == "sandbox":
        config.sandbox = {}
    for option, items in options.items():
        if SANDBOX_OPTIONS[option]:
            items = [str((path.parent / Path(i).expanduser()).resolve()) for i in items]
        config.sandbox[option] = config.sandbox.get(option, []) + items
    config.sandbox = {o: config.sandbox[o] for o in SANDBOX_OPTIONS if config.sandbox.get(o)}


def sandbox_args(config: Config) -> list[str]:
    """The sandbox block as flags: --<option> <value> per entry."""
    return [a for option, items in config.sandbox.items() for i in items for a in (f"--{option}", i)]


def load_config(configs: list[Path], strict: bool = True) -> Config:
    """Merge configs shallowest first; deeper files override per key.

    agent_env and plugin paths resolve relative to the file that defines
    them. For each of ARG_KEYS and plugins, the plain key replaces inherited
    values and the add_ variant appends (after the plain key of the same file).
    instructions replaces inherited instruction text, add_instructions
    appends. vars and paths merge per name (see merge_variables), sandbox
    blocks per merge_sandbox. Unknown keys and sandbox options are an error,
    or ignored when not strict (`al info` reports them).
    """
    config = Config()
    if configs:
        config.root = configs[-1].parent
    for path in configs:
        values = parse_yaml(path)
        log.debug(f"loaded {path}: {values}")
        if unknown := set(values) - set(KEYS):
            if strict:
                raise ConfigError(
                    f"{path}: unknown key(s) {', '.join(sorted(unknown))} (allowed: {', '.join(KEYS)})"
                )
            for key in unknown:
                values.pop(key)
        if unknown := unknown_sandbox_options(values):
            if strict:
                raise ConfigError(
                    f"{path}: unknown sandbox option(s) {', '.join(unknown)} "
                    f"(allowed: {', '.join(SANDBOX_OPTIONS)})"
                )
            for key in SANDBOX_KEYS:
                for option in set(values.get(key, {})) - set(SANDBOX_OPTIONS):
                    values[key].pop(option)
        for key in ARG_KEYS:
            if key in values:
                config.args[key] = split_args(path, key, values.pop(key))
            if (add_key := f"add_{key}") in values:
                config.args[key] += split_args(path, add_key, values.pop(add_key))
        for key in LIST_KEYS:
            if key in values:
                plugins = [resolve_plugin(path, e) for e in values.pop(key)]
                config.plugin_sources.update(dict.fromkeys(plugins, path))
                config.plugins = (
                    config.plugins + plugins if key.startswith("add_") else plugins
                )
        for key in TEXT_KEYS:
            if key not in values:
                continue
            if text := values.pop(key).strip():
                add = key.startswith("add_")
                config.instructions = (config.instructions if add else []) + [text]
                config.instruction_sources = (
                    config.instruction_sources if add else []
                ) + [path]
            elif key == "instructions":
                config.instructions = []  # `instructions: ""` clears
                config.instruction_sources = []
        for key in MAP_KEYS:
            if key in values:
                merge_variables(config, path, key, values.pop(key))
        for key in SANDBOX_KEYS:
            if key in values:
                merge_sandbox(config, path, key, values.pop(key))
        if "agent_env" in values:
            values["agent_env"] = str(
                (path.parent / Path(values["agent_env"]).expanduser()).resolve()
            )
        strings = {k: v for k, v in values.items() if isinstance(v, str)}
        config.values.update(strings)
        config.value_sources.update(dict.fromkeys(strings, path))
    return config


def render_devenv_instructions(config: Config) -> str:
    """Markdown with the instruction text, then paths and vars as `name`: value."""
    parts = [DEVENV_HEADER]
    if config.instructions:
        parts.append("## Instructions\n\n" + "\n\n".join(config.instructions) + "\n")
    parts.append(f"## Variables\n\n{DEVENV_VARIABLES_INTRO}")
    for title, entries in (("Paths", config.paths), ("Vars", config.vars)):
        if entries:
            lines = "\n".join(f"- `{name}`: {value}" for name, value in entries.items())
            parts.append(f"### {title}\n\n{lines}\n")
    return "\n".join(parts)


def write_devenv_instructions(config: Config) -> str:
    """Write the rendered vars/paths to <root>/.devenv/ (owner-only
    permissions, CLAUDE.md symlink); the file is only rewritten when its
    content changes. Returns the dir."""
    assert config.root is not None  # set by load_config when a devenv.yaml exists
    directory = config.root / DEVENV_DIR
    file = directory / DEVENV_INSTRUCTIONS_FILE
    content = render_devenv_instructions(config)
    directory.mkdir(mode=0o700, exist_ok=True)
    if not file.is_file() or file.read_text() != content:
        file.write_text(content)
        file.chmod(0o600)
        log.debug(f"wrote {file}")
    else:
        log.debug(f"{file} unchanged")
    claude_md = directory / "CLAUDE.md"
    if not claude_md.is_symlink():
        claude_md.unlink(missing_ok=True)
        claude_md.symlink_to(DEVENV_INSTRUCTIONS_FILE)
    return str(directory)


def local_plugin_dir(cwd: Path) -> Path:
    """The local plugin of a directory: the sibling folder .<name>."""
    return cwd.parent / f".{cwd.name}"


def add_local_plugin_to(config: Config, cwd: Path) -> None:
    """Append the local plugin of cwd to config.plugins if it exists."""
    plugin = local_plugin_dir(cwd)
    if not plugin.is_dir():
        log.debug(f"no local plugin at {plugin}")
        return
    config.local_plugin = str(plugin)
    if config.local_plugin not in config.plugins:
        config.plugins.append(config.local_plugin)
    log.debug(f"local plugin: {plugin}")


def check_new_plugin(plugin: Path) -> None:
    if plugin.exists():
        raise AlError(f"{tilde(plugin)} already exists")


def scaffold_plugin(plugin: Path, name: str) -> None:
    """Create an empty plugin skeleton: .claude-plugin/plugin.json,
    plugin.instructions.md, CLAUDE.md -> plugin.instructions.md, skills/."""
    check_new_plugin(plugin)
    log.debug(f"creating plugin '{name}' at {plugin}")
    manifest = plugin / ".claude-plugin" / "plugin.json"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps({"name": name}, indent=2) + "\n")
    (plugin / INSTRUCTIONS_FILE).touch()
    (plugin / "CLAUDE.md").symlink_to(INSTRUCTIONS_FILE)
    (plugin / "skills").mkdir()
    err_console.print(f"✅ [success]Created {escape(tilde(plugin))}[/success]")


def open_path(path: Path, app: str | None = None) -> None:
    """Open path with its default app (a folder: Finder) or the named app."""
    command = ["open", *(["-a", app] if app else []), str(path)]
    log.debug(f"running {command}")
    if subprocess.run(command, check=False).returncode != 0:
        raise LaunchError(f"'{shlex.join(command)}' failed")


# a choice title: plain text or styled (style, text) parts, e.g. ("fg:ansiblue", "~/x")
Title = str | list[tuple[str, str]]


def fuzzy_rank(query: str, text: str) -> tuple[int, int] | None:
    """fzf-like match: the query's characters appear in text in order (case
    ignored). Returns a sort key (shorter matched span, earlier start), or None."""
    query, text = query.lower(), text.lower()
    best = None
    for start in (i for i, c in enumerate(text) if c == query[0]):
        pos = start
        for c in query[1:]:
            if (pos := text.find(c, pos + 1)) < 0:
                break
        else:
            key = (pos - start, start)
            best = key if best is None else min(best, key)
    return best


def fuzzy_filtered_choices(self) -> list:
    """Replaces questionary's substring search filter with fuzzy_rank; like
    questionary, all choices stay listed when nothing matches."""
    if not self.search_filter:
        return self.choices
    ranked = sorted(
        (key, i, c)
        for i, c in enumerate(self.choices)
        if (key := fuzzy_rank(self.search_filter, c.title)) is not None
    )
    self.found_in_search = bool(ranked)
    return [c for _, _, c in ranked] if ranked else self.choices


questionary.prompts.common.InquirerControl.filtered_choices = property(fuzzy_filtered_choices)


def choose[T](question: str, choices: list[tuple[Title, T]], search: bool = False) -> T:
    """Let the user pick one of (title, value); the first one is the default.
    With search, typing filters the choices fuzzily (string titles only)."""
    # select by index: questionary replaces a None value with the title
    select = questionary.select(
        question,
        choices=[questionary.Choice(title, value=i) for i, (title, _) in enumerate(choices)],
        qmark="",
        # questionary indents other items by len(pointer); the invisible
        # U+FE0F makes that 2, matching the emoji's display width
        pointer="👉\ufe0f",
        use_search_filter=search,
        use_jk_keys=not search,
    )

    # a lone Esc is only handled after this wait for an escape sequence
    # (arrow keys etc.); the default is 0.5 s
    select.application.ttimeoutlen = ESC_TIMEOUT_SECONDS

    @select.application.key_bindings.add("escape", eager=True)
    def abort(event) -> None:
        log.debug("[USER] pressed Esc")
        event.app.exit(exception=KeyboardInterrupt())

    index: int = select.unsafe_ask()  # raises KeyboardInterrupt on Ctrl-C / Esc
    title, value = choices[index]
    text = title if isinstance(title, str) else "".join(t for _, t in title)
    log.debug(f"[USER] selected {text}")
    return value


def split_open_flag(
    command: str, args: list[str], max_positional: int, positional_usage: str = ""
) -> tuple[list[str], bool]:
    """Split subcommand args into positionals and the --open flag."""
    positional = [a for a in args if a != "--open"]
    if bad := [a for a in positional if a.startswith("-")]:
        raise AlError(f"{command}: unknown option(s) {' '.join(bad)} (allowed: --open)")
    if len(positional) != max_positional:
        raise AlError(f"usage: al {command} {positional_usage}[--open]")
    return positional, "--open" in args


def create_local_plugin(args: list[str]) -> None:
    """`al plugin create-local [--open]`: create ../.<folder> as an empty plugin."""
    _, open_it = split_open_flag("plugin create-local", args, 0)
    cwd = Path.cwd().resolve()
    plugin = local_plugin_dir(cwd)
    log.debug(f"[USER] plugin create-local {plugin}")
    scaffold_plugin(plugin, f"{cwd.name}{LOCAL_PLUGIN_SUFFIX}")
    if open_it:
        open_path(plugin)


def yaml_entry(value: str) -> str:
    """value as a YAML scalar, quoted only if it would not read back as is."""
    try:
        if yaml.safe_load(f"x: {value}") == {"x": value}:
            return value
    except yaml.YAMLError:
        pass
    return json.dumps(value)  # a JSON string is a valid YAML string


def append_add_plugins(config_path: Path, entry: str) -> None:
    """Append entry to add_plugins in config_path, editing the text so comments
    and layout are kept. Verifies the result and restores the file on error."""
    original = config_path.read_text()
    lines = original.splitlines()
    key = next(
        (i for i, line in enumerate(lines) if line.startswith("add_plugins:")), None
    )
    item = yaml_entry(entry)
    if key is None:
        lines += ["add_plugins:", f"  - {item}"]
    elif (rest := lines[key].removeprefix("add_plugins:").strip()) and not rest.startswith("#"):
        # flow list or single value: rewrite the line as a flow list
        values = string_list(config_path, "add_plugins", yaml.safe_load(lines[key])["add_plugins"])
        lines[key] = f"add_plugins: [{', '.join(yaml_entry(v) for v in values + [entry])}]"
    else:
        # block list: insert after its last item, with the same indentation
        last, indent = key, "  "
        for i in range(key + 1, len(lines)):
            if lines[i].strip() and not lines[i][0].isspace():
                break
            if lines[i].lstrip().startswith("- "):
                last, indent = i, lines[i][: len(lines[i]) - len(lines[i].lstrip())]
        lines.insert(last + 1, f"{indent}- {item}")
    config_path.write_text("\n".join(lines) + "\n")
    try:
        added = parse_yaml(config_path).get("add_plugins", [])
        if added[-1:] != [entry]:
            raise ConfigError(f"{config_path}: could not append '{entry}' to add_plugins")
    except AlError:
        config_path.write_text(original)
        raise
    log.debug(f"{config_path}: appended {entry} to add_plugins")


def config_entry(plugin: Path, config_path: Path) -> str:
    """The add_plugins entry for plugin: its path relative to the
    devenv.yaml (./ keeps it a path, not a bare name)."""
    relative = os.path.relpath(plugin, config_path.resolve().parent)
    return relative if "/" in relative else f"./{relative}"


def create_plugin(args: list[str]) -> None:
    """`al plugin create <name or path> [--open]`: create an empty plugin and
    append it to add_plugins of a selected devenv.yaml."""
    (entry,), open_it = split_open_flag("plugin create", args, 1, "<name or path> ")
    # also a bare name is created here, not in PLUGINS_DIR
    plugin = (Path.cwd().resolve() / Path(entry).expanduser()).resolve()
    log.debug(f"[USER] plugin create {entry} → {plugin}")
    check_new_plugin(plugin)  # before asking, so nothing is half done
    config_path = select_config(
        "Add the plugin to which config file?", skip="Don't add (only create)"
    )
    scaffold_plugin(plugin, plugin.name)
    if config_path is None:
        log.debug("[USER] skipped adding the plugin to a devenv.yaml")
    else:
        add_to_config(plugin, config_path)
    if open_it:
        open_path(plugin)


def add_to_config(plugin: Path, config_path: Path) -> None:
    item = config_entry(plugin, config_path)
    append_add_plugins(config_path, item)
    err_console.print(
        f"✅ [success]Added '{escape(item)}' to add_plugins in {escape(tilde(config_path))}[/success]"
    )


# (title, app for `open -a`; None: Finder)
OPEN_ACTIONS = (
    ("Open in Finder", None),
    ("Open in Visual Studio Code", "Visual Studio Code"),
    ("Open in Typora", "Typora"),
)


def active_plugins() -> Config:
    """The merged config of the current directory, local plugin included."""
    cwd = Path.cwd().resolve()
    config = load_config(find_configs(cwd, Path.home().resolve()))
    add_local_plugin_to(config, cwd)
    return config


def show_plugins(args: list[str]) -> None:
    """`al plugin show`: list the plugins active here; open a selected one."""
    if args:
        raise AlError("usage: al plugin show")
    config = active_plugins()
    if not config.plugins:
        err_console.print("[muted]No plugins active here.[/muted]")
        return
    plugin = choose(
        "Plugins active here:",
        [("Exit", None)]
        + [
            (tilde(p) + (" (local)" if p == config.local_plugin else ""), Path(p))
            for p in config.plugins
        ],
    )
    if plugin is None:
        return
    apps = dict(OPEN_ACTIONS)
    action = choose(tilde(plugin), [("Exit", None), *((t, t) for t in apps)])
    if action is not None:
        open_path(plugin, apps[action])


def plugin_name(plugin: Path) -> str:
    """The name from .claude-plugin/plugin.json, else the folder name."""
    try:
        manifest = json.loads((plugin / ".claude-plugin" / "plugin.json").read_text())
        if isinstance(manifest, dict) and isinstance(name := manifest.get("name"), str):
            return name
    except (OSError, json.JSONDecodeError) as e:
        log.debug(f"{plugin}: no readable plugin.json ({e})")
    return plugin.name


def plugin_skills(plugin: Path) -> list[tuple[str, Path]]:
    """(plugin:skill, skill dir) for each skills/<skill>/SKILL.md, by name.
    Without a skills/ folder, <skill>/SKILL.md directly in the plugin counts
    (a skills folder given as plugin dir, which Claude Code also loads)."""
    name = plugin_name(plugin)
    root = plugin / "skills" if (plugin / "skills").is_dir() else plugin
    return [
        (f"{name}:{skill.parent.name}", skill.parent)
        for skill in sorted(root.glob("*/SKILL.md"))
    ]


def show_skills(args: list[str]) -> None:
    """`al skills`: list the skills of the active plugins; open the selected
    skill folder in Visual Studio Code."""
    if args:
        raise AlError("usage: al skills")
    skills = [s for p in active_plugins().plugins for s in plugin_skills(Path(p))]
    log.debug(f"skills: {skills}")
    if not skills:
        err_console.print("[muted]No skills in the plugins active here.[/muted]")
        return
    skill = choose("Skills active here:", [("Exit", None), *skills], search=True)
    if skill is not None:
        open_path(skill, "Visual Studio Code")


def show_instructions(args: list[str]) -> None:
    """`al instructions`: list the instructions loaded here (plugin files, and
    the devenv.yaml files whose instructions take effect, deepest first; not
    the generated .devenv file); open the selected one in Typora."""
    if args:
        raise AlError("usage: al instructions")
    config = active_plugins()
    files = [
        (plugin_name(Path(p)), Path(p) / INSTRUCTIONS_FILE)
        for p in instruction_plugins(config.plugins)
    ]
    for source in reversed(dict.fromkeys(config.instruction_sources)):
        name = config_name(source)
        files.append((f"{name} ({tilde(source)})" if name else tilde(source), source))
    log.debug(f"instructions: {files}")
    if not files:
        err_console.print("[muted]No instructions files loaded here.[/muted]")
        return
    file = choose("Instructions loaded here:", [("Exit", None), *files], search=True)
    if file is not None:
        open_path(file, "Typora")


BYTES_PER_TOKEN = 4  # rough estimate for `al memory`


def human_size(size: int) -> str:
    """size in B / KB / MB (1024-based)."""
    if size < 1024:
        return f"{size} B"
    value = float(size)
    for unit in ("KB", "MB", "GB"):
        value /= 1024
        if value < 1024 or unit == "GB":
            return f"{value:.1f} {unit}"
    raise AssertionError("unreachable")


MEMORY_LINES = 200  # Claude loads only the first lines of auto-memory MEMORY.md
DEFAULT_CONFIG_DIRS = {"claude": "~/.claude", "copilot": "~/.copilot"}


def git_root(cwd: Path) -> Path:
    """The enclosing git work tree (a .git dir or file), else cwd."""
    return next((d for d in (cwd, *cwd.parents) if (d / ".git").exists()), cwd)


def md_files(directory: Path, pattern: str = "*.md") -> list[Path]:
    return sorted(directory.rglob(pattern)) if directory.is_dir() else []


def agent_config_dir(config: Config, agent: str) -> Path:
    """agent_env, else the agent's config-dir variable, else its default."""
    env_var = AGENTS[agent].env_var
    value = config.values.get("agent_env") or os.environ.get(env_var)
    return Path(value or DEFAULT_CONFIG_DIRS[agent]).expanduser()


def claude_files(config: Config, cwd: Path) -> tuple[list[Path], list[Path], Path]:
    """(project files, global files, auto-memory MEMORY.md) Claude loads by
    itself: CLAUDE.md, .claude/CLAUDE.md, CLAUDE.local.md and .claude/rules
    from cwd up to /, the config dir's CLAUDE.md and rules/."""
    local = [
        f
        for d in (cwd, *cwd.parents[:-1])
        for f in (
            d / "CLAUDE.md",
            d / ".claude" / "CLAUDE.md",
            d / "CLAUDE.local.md",
            *md_files(d / ".claude" / "rules"),
        )
    ]
    home = agent_config_dir(config, "claude")
    project = re.sub(r"[^A-Za-z0-9]", "-", str(git_root(cwd)))
    memory = home / "projects" / project / "memory" / "MEMORY.md"
    return local, [home / "CLAUDE.md", *md_files(home / "rules")], memory


def copilot_files(config: Config, cwd: Path) -> tuple[list[Path], list[Path]]:
    """(project files, global files) Copilot CLI loads by itself: AGENTS.md
    from cwd up to the repo root, CLAUDE.md / GEMINI.md and .github
    instructions at the repo root, copilot-instructions.md in COPILOT_HOME."""
    root = git_root(cwd)
    dirs = [cwd, *(d for d in cwd.parents if d.is_relative_to(root))]
    local = [d / "AGENTS.md" for d in dirs] + [
        root / "CLAUDE.md",
        root / "GEMINI.md",
        root / ".github" / "copilot-instructions.md",
        *md_files(root / ".github" / "instructions", "*.instructions.md"),
    ]
    home = agent_config_dir(config, "copilot")
    return local, [home / "copilot-instructions.md"]


def file_size(path: Path, max_lines: int | None = None) -> int | None:
    """Size in bytes (of the first max_lines lines); None if unreadable."""
    try:
        if max_lines is None:
            return path.stat().st_size if path.is_file() else None
        with path.open("rb") as f:
            return sum(len(line) for _, line in zip(range(max_lines), f))
    except OSError as e:
        log.debug(f"{path}: {e}")
        return None


def agent_memory_files(config: Config) -> list[tuple[str, Path, int]]:
    """(source, file, size) of the instructions/memory files the agent loads
    by itself (`al memory --all`)."""
    agent = config.values.get("agent", "")
    cwd = Path.cwd().resolve()
    if agent == "claude":
        local, global_, memory = claude_files(config, cwd)
        extra = [("global", memory, file_size(memory, MEMORY_LINES))]
    elif agent == "copilot":
        (local, global_), extra = copilot_files(config, cwd), []
    else:
        raise ConfigError(f"--all: unsupported or unset agent '{agent}'")
    found = [
        *(("local", f, file_size(f)) for f in local),
        *(("global", f, file_size(f)) for f in global_),
        *extra,
    ]
    return [(source, f, size) for source, f, size in found if size is not None]


def al_memory_files(config: Config) -> list[tuple[str, Path, int]]:
    """(source, file, size) of the instructions files al injects (the .devenv
    file as it would be rendered now, without writing it)."""
    files = [
        ("plugins", f, f.stat().st_size)
        for p in instruction_plugins(config.plugins)
        if (f := Path(p) / INSTRUCTIONS_FILE)
    ]
    if config.root is not None:
        content = render_devenv_instructions(config).encode()
        file = config.root / DEVENV_DIR / DEVENV_INSTRUCTIONS_FILE
        files.append(("plugins", file, len(content)))
    return files


def show_memory(args: list[str]) -> None:
    """`al memory [--all]`: list the instructions files al injects (with
    --all also those the agent loads by itself) with size and estimated
    tokens, plus a total."""
    if args not in ([], ["--all"]):
        raise AlError("usage: al memory [--all]")
    config = active_plugins()
    files = al_memory_files(config)
    if args:
        seen = {f.resolve() for _, f, _ in files}
        files += [e for e in agent_memory_files(config) if e[1].resolve() not in seen]
    log.debug(f"memory: {files}")
    if not files:
        err_console.print("[muted]No instructions files loaded here.[/muted]")
        return
    print_memory_table(files)


MEMORY_GROUPS = ("plugins", "local", "global")  # order in `al memory`


def print_memory_table(files: list[tuple[str, Path, int]]) -> None:
    """One section per group (MEMORY_GROUPS) with its files and subtotal,
    the grand total in the footer."""
    total = sum(size for _, _, size in files)
    table = Table(box=box.SIMPLE_HEAD, show_footer=True, padding=(0, 1))
    table.add_column("File", footer="Total", overflow="fold")
    table.add_column("Size", footer=human_size(total), justify="right", no_wrap=True)
    table.add_column(
        "~Tokens", footer=f"{total // BYTES_PER_TOKEN:,}", justify="right", no_wrap=True
    )
    cwd = Path.cwd().resolve()
    for group in MEMORY_GROUPS:
        entries = [(path, size) for g, path, size in files if g == group]
        if not entries:
            continue
        subtotal = sum(size for _, size in entries)
        table.add_row(
            f"[accent]{group}[/accent]",
            f"[muted]{human_size(subtotal)}[/muted]",
            f"[muted]{subtotal // BYTES_PER_TOKEN:,}[/muted]",
        )
        for path, size in entries:
            shown = path.relative_to(cwd) if path.is_relative_to(cwd) else tilde(path)
            table.add_row(
                f"  [path]{escape(str(shown))}[/path]",
                human_size(size),
                f"{size // BYTES_PER_TOKEN:,}",
            )
    console.print(table)


def claude_state_file(config: Config) -> Path:
    """Claude's state file holding per-project trust: <config dir>/.claude.json
    with agent_env / $CLAUDE_CONFIG_DIR, else ~/.claude.json."""
    value = config.values.get("agent_env") or os.environ.get(AGENTS["claude"].env_var)
    return (Path(value).expanduser() if value else Path.home()) / ".claude.json"


def trust_targets(config: Config, args: list[str]) -> list[Path]:
    """The git roots of the given paths, else of the dirs al adds with --add-dir
    (instruction plugins, .devenv)."""
    if args:
        dirs = [Path(a).expanduser().resolve() for a in args]
        if missing := [d for d in dirs if not d.is_dir()]:
            raise AlError(f"not a directory: {', '.join(map(tilde, missing))}")
    else:
        dirs = [Path(p) for p in instruction_plugins(config.plugins)]
        if config.root is not None:
            dirs.append(config.root / DEVENV_DIR)
    return list(dict.fromkeys(git_root(d.resolve()) for d in dirs))


def trust_dirs(args: list[str]) -> None:
    """`al trust [PATH...]`: mark the git roots of PATHs (default: the dirs al
    adds) as trusted in the Claude config dir that applies here, so the
    per-session --add-dir trust prompt no longer appears."""
    if any(a.startswith("-") for a in args):
        raise AlError("usage: al trust [PATH...]")
    config = active_plugins()
    if (agent := config.values.get("agent", "claude")) != "claude":
        raise AlError(f"al trust supports only claude (agent here: {agent})")
    targets = trust_targets(config, args)
    if not targets:
        err_console.print("[muted]No directories to trust here.[/muted]")
        return
    state_file = claude_state_file(config)
    try:
        state = json.loads(state_file.read_text()) if state_file.exists() else {}
    except (OSError, json.JSONDecodeError) as e:
        raise AlError(f"cannot read {tilde(state_file)}: {e}") from e
    projects = state.setdefault("projects", {})
    changed = False
    for target in targets:
        entry = projects.setdefault(str(target), {})
        if entry.get("hasTrustDialogAccepted") is True:
            console.print(f"[muted]already trusted[/muted] [path]{escape(tilde(target))}[/path]")
            continue
        entry["hasTrustDialogAccepted"] = True
        changed = True
        console.print(f"✅ trusted [path]{escape(tilde(target))}[/path]")
    if not changed:
        return
    tmp = state_file.with_name(state_file.name + ".al-tmp")
    tmp.write_text(json.dumps(state, indent=2) + "\n")
    tmp.chmod(0o600)
    tmp.replace(state_file)
    log.debug(f"wrote {state_file}")
    console.print(f"[muted]in {escape(tilde(state_file))}[/muted]")


# `al info`: label column width and the environment variables it shows
INFO_LABEL_WIDTH = 14
INFO_ENV_VARS = (
    "AL_DEBUG",
    NAME_ENV_VAR,
    *(a.env_var for a in AGENTS.values()),
    CLAUDE_MD_ENV_VAR,
    COPILOT_INSTRUCTIONS_ENV_VAR,
)
INFO_VALUE_KEYS = ("name", "agent", "agent_env", "gh_account")
Rows = list[tuple[str, str]]


def p_(path: str | Path) -> str:
    """A path for `al info` (~-shortened, styled)."""
    return f"[path]{escape(tilde(path))}[/path]"


def warning(message: str) -> str:
    return f"⚠ [warning]{escape(message)}[/warning]"


def muted(text: str) -> str:
    return f"[muted]{escape(text)}[/muted]"


def source(path: Path | None) -> str:
    return f"  [muted]← {escape(tilde(path))}[/muted]" if path else ""


def print_section(title: str, rows: Rows) -> None:
    console.print(f"\n[accent]{escape(title)}[/accent]")
    console.print(rows_table(rows, INFO_LABEL_WIDTH))


def gh_accounts() -> dict[str, str]:
    """host -> active user, from gh's hosts.yml (no network)."""
    directory = os.environ.get("GH_CONFIG_DIR") or "~/.config/gh"
    hosts = Path(directory).expanduser() / "hosts.yml"
    try:
        data = yaml.safe_load(hosts.read_text()) or {}
    except (OSError, yaml.YAMLError) as e:
        log.debug(f"{hosts}: {e}")
        return {}
    return {
        str(host): str(entry["user"])
        for host, entry in data.items()
        if isinstance(entry, dict) and entry.get("user")
    }


def binary_row(binary: str) -> str:
    found = shutil.which(binary)
    return p_(found) if found else warning("not found in PATH")


def info_global() -> Rows:
    """al's installation: script, plugins dir, agent binaries, gh, env."""
    plugins = (
        sorted(d.name for d in PLUGINS_DIR.iterdir() if d.is_dir())
        if PLUGINS_DIR.is_dir()
        else None
    )
    rows: Rows = [
        ("al", p_(Path(__file__).resolve())),
        ("plugins dir", p_(PLUGINS_DIR)),
        (
            "",
            warning("does not exist")
            if plugins is None
            else escape(", ".join(plugins)) or muted("(none)"),
        ),
    ]
    for agent in AGENTS.values():
        rows += [(b, binary_row(b)) for b in (agent.binary, agent.sandbox_binary)]
    rows.append(("gh", binary_row("gh")))
    rows += [("", f"{escape(h)}: [info]{escape(u)}[/info]") for h, u in gh_accounts().items()]
    for i, name in enumerate(INFO_ENV_VARS):
        value = os.environ.get(name)
        shown = escape(value) if value is not None else muted("(unset)")
        rows.append(("environment" if i == 0 else "", f"{escape(name)}={shown}"))
    return rows


def info_chain(configs: list[Path]) -> Rows:
    """Each devenv.yaml (shallowest first) with the keys it sets."""
    rows: Rows = []
    for path in configs:
        try:
            values = parse_yaml(path)
            keys = list(values)
        except ConfigError as e:
            rows.append((tilde(path), warning(str(e))))
            continue
        unknown = [k for k in keys if k not in KEYS] + unknown_sandbox_options(values)
        value = escape(", ".join(k for k in keys if k in KEYS)) or muted("(empty)")
        if unknown:
            value += "  " + warning(f"unknown key(s) {', '.join(unknown)}")
        rows.append((tilde(path), value))
    return rows or [("", warning(f"no {CONFIG_NAME} between here and home"))]


def info_values(config: Config) -> Rows:
    rows: Rows = []
    for key in INFO_VALUE_KEYS:
        value = config.values.get(key)
        if not value:
            rows.append((key, muted("(unset)")))
            continue
        shown = p_(value) if key == "agent_env" else f"[info]{escape(value)}[/info]"
        if key == "agent" and value not in AGENTS:
            shown += "  " + warning(f"unsupported (supported: {', '.join(AGENTS)})")
        if key == "agent_env" and not Path(value).is_dir():
            shown += "  " + warning("does not exist")
        rows.append((key, shown + source(config.value_sources.get(key))))
    return rows


def plugin_problems(plugin: Path, agent: str) -> list[str]:
    problems = []
    if uses_legacy_instructions(plugin):
        problems.append(LEGACY_WARNING)
    if (
        agent == "claude"
        and (plugin / INSTRUCTIONS_FILE).is_file()
        and not (plugin / "CLAUDE.md").is_file()
    ):
        problems.append(CLAUDE_MD_WARNING)
    return problems


def info_plugins(config: Config) -> Rows:
    rows: Rows = []
    agent = config.values.get("agent", "")
    for p in config.plugins:
        plugin = Path(p)
        local = "  [muted](local plugin)[/muted]" if p == config.local_plugin else ""
        rows.append((plugin_name(plugin), p_(plugin) + local + source(config.plugin_sources.get(p))))
        has = "✓" if (plugin / INSTRUCTIONS_FILE).is_file() else "–"
        rows.append(("", muted(f"instructions {has}  skills {len(plugin_skills(plugin))}")))
        rows += [("", warning(problem)) for problem in plugin_problems(plugin, agent)]
    if not rows:
        return [("", muted("(none)"))]
    return rows + [("", muted("→ al plugin show, al skills, al instructions"))]


def shown_args(args: list[str]) -> str:
    """Shell-quoted args with the home directory shortened to ~."""
    return escape(shlex.join(args).replace(str(Path.home().resolve()), "~"))


def info_args(config: Config) -> Rows:
    rows: Rows = [
        ("agent args", shown_args(config.args["agent_args"]) or muted("(none)")),
        ("sandbox args", shown_args(config.args["sandbox_agent_args"]) or muted("(none)")),
    ]
    for option, items in config.sandbox.items():
        for i, item in enumerate(items):
            shown = p_(item) if SANDBOX_OPTIONS[option] else escape(item)
            if SANDBOX_OPTIONS[option] and not Path(item).exists():
                shown += "  " + warning("does not exist")
            rows.append((f"sandbox {option}" if i == 0 else "", shown))
    return rows


def info_variables(config: Config) -> Rows:
    rows: Rows = []
    for title, entries in (("vars", config.vars), ("paths", config.paths)):
        for name, value in entries.items():
            shown = p_(value) if title == "paths" else escape(value)
            if title == "paths" and not Path(value).exists():
                shown += "  " + warning("does not exist")
            rows.append((name, shown + source(config.var_sources.get(name))))
    return rows or [("", muted("(none)"))]


def info_devenv(config: Config) -> Rows:
    """.devenv dir and whether its file matches the config (not written)."""
    assert config.root is not None
    file = config.root / DEVENV_DIR / DEVENV_INSTRUCTIONS_FILE
    content = render_devenv_instructions(config)
    if not file.is_file():
        state = warning("not written yet (al writes it on start)")
    elif file.read_text() != content:
        state = warning("stale (al rewrites it on start)")
    else:
        state = "[success]up to date[/success]"
    blocks = len(config.instructions)
    return [
        ("dir", p_(file.parent)),
        ("file", f"{escape(file.name)}  {human_size(len(content.encode()))}  {state}"),
        ("instructions", muted(f"{blocks} block(s) from {CONFIG_NAME}")),
        ("", muted("→ al memory")),
    ]


def info_trust(config: Config) -> Rows:
    """Trust state of the git root here and of the dirs al adds (claude)."""
    state_file = claude_state_file(config)
    try:
        state = json.loads(state_file.read_text()) if state_file.exists() else {}
    except (OSError, json.JSONDecodeError) as e:
        return [("", warning(f"cannot read {tilde(state_file)}: {e}"))]
    projects = state.get("projects", {})
    roots = [git_root(Path.cwd().resolve()), *trust_targets(config, [])]
    rows: Rows = [
        (
            "git root" if i == 0 else "added dir",
            p_(root) + "  "
            + ("[success]✓ trusted[/success]"
               if projects.get(str(root), {}).get("hasTrustDialogAccepted") is True
               else warning("not trusted (al trust)")),
        )
        for i, root in enumerate(dict.fromkeys(roots))
    ]
    return rows + [("", muted(f"in {tilde(state_file)}"))]


def info_launch(config: Config) -> Rows:
    """The command al would start and the al-related variables it gets."""
    launch = build_launch(config, False, [], warnings=False)
    command = shown_args(launch.command)
    if shutil.which(launch.command[0]) is None:
        command += "  " + warning("not found in PATH")
    env = [
        escape(f"{k}={launch.env[k]}") if k in launch.env else escape(k) + " " + muted("(removed)")
        for k in INFO_ENV_VARS[1:]
        if k in launch.env or k in os.environ
    ]
    rows: Rows = [("command", command)]
    return rows + [("env" if i == 0 else "", e) for i, e in enumerate(env)] or rows


def show_info(args: list[str]) -> None:
    """`al info`: overview of al's installation and the config that applies
    here, with inline warnings; writes nothing."""
    if args:
        raise AlError("usage: al info")
    cwd = Path.cwd().resolve()
    configs: list[Path] = []
    try:
        configs = find_configs(cwd, Path.home().resolve())
        config = load_config(configs, strict=False)
        add_local_plugin_to(config, cwd)
    except ConfigError as e:
        config, problem = None, str(e)
    console.print(header_panel(config or Config()))
    print_section("Global", info_global())
    print_section("Config chain (shallowest first)", info_chain(configs))
    if config is None:
        console.print(warning(problem))
        return
    print_section("Values", info_values(config))
    print_section("Plugins", info_plugins(config))
    print_section("Agent args", info_args(config))
    print_section("Vars and paths", info_variables(config))
    if config.root is None:
        return
    print_section(".devenv", info_devenv(config))
    if config.values.get("agent", "claude") == "claude":
        print_section("Trust", info_trust(config))
    if config.values.get("agent") in AGENTS:
        config.devenv_dir = str(config.root / DEVENV_DIR)
        print_section("Launch preview", info_launch(config))


PLUGIN_COMMANDS = {
    "create": create_plugin,
    "create-local": create_local_plugin,
    "show": show_plugins,
}


def plugin_command(args: list[str]) -> None:
    """`al plugin create|create-local ...`"""
    if not args or (command := PLUGIN_COMMANDS.get(args[0])) is None:
        raise AlError(
            "usage: al plugin create <name or path> [--open] | create-local [--open] | show"
        )
    command(args[1:])


def switch_gh_account(account: str) -> None:
    log.debug(f"switching gh account to {account}")
    if (
        subprocess.run(
            ["gh", "auth", "switch", "--user", account], check=False
        ).returncode
        != 0
    ):
        raise LaunchError(f"'gh auth switch --user {account}' failed")


@dataclass(frozen=True, slots=True)
class Launch:
    command: list[str]
    env: dict[str, str]
    env_var: str  # config-dir variable of the agent
    agent_env: str | None  # None: agent's default config dir
    instructions: list[str]  # dirs whose instructions are loaded (plugins, .devenv)


LEGACY_WARNING = (
    f"{LEGACY_INSTRUCTIONS_FILE} is not loaded, rename it to {INSTRUCTIONS_FILE} "
    "(and repoint the CLAUDE.md symlink)"
)
CLAUDE_MD_WARNING = (
    f"has {INSTRUCTIONS_FILE} but no CLAUDE.md "
    f"(symlink it: ln -s {INSTRUCTIONS_FILE} CLAUDE.md)"
)


def uses_legacy_instructions(plugin: Path) -> bool:
    return (plugin / LEGACY_INSTRUCTIONS_FILE).is_file() and not (
        plugin / INSTRUCTIONS_FILE
    ).is_file()


def warn(subject: str | Path, message: str) -> None:
    err_console.print(
        f"⚠️ [warning]{escape(tilde(subject))}: {message}[/warning]", highlight=False
    )


def instruction_plugins(plugins: list[str], warnings: bool = True) -> list[str]:
    """Plugin dirs that provide an instructions file; warns about plugins that
    still use the old AGENTS.md name."""
    for p in plugins:
        if warnings and uses_legacy_instructions(Path(p)):
            warn(p, LEGACY_WARNING)
    return [p for p in plugins if (Path(p) / INSTRUCTIONS_FILE).is_file()]


def inject_instructions(
    agent: str, dirs: list[str], env: dict[str, str], warnings: bool = True
) -> list[str]:
    """Make the agent load the instructions file of each dir; updates env, returns
    extra agent arguments."""
    if not dirs:
        return []
    if agent == "copilot":
        inherited = [
            d for d in env.get(COPILOT_INSTRUCTIONS_ENV_VAR, "").split(",") if d
        ]
        env[COPILOT_INSTRUCTIONS_ENV_VAR] = ",".join(inherited + dirs)
        log.debug(f"{COPILOT_INSTRUCTIONS_ENV_VAR}={env[COPILOT_INSTRUCTIONS_ENV_VAR]}")
        return []
    # claude: CLAUDE.md of added dirs is loaded only with this variable set
    env[CLAUDE_MD_ENV_VAR] = "1"
    for d in dirs:
        if warnings and not (Path(d) / "CLAUDE.md").is_file():
            warn(d, CLAUDE_MD_WARNING)
    # "=" form: --add-dir is variadic and would swallow a following prompt
    return [f"--add-dir={d}" for d in dirs]


def build_launch(
    config: Config, sandbox: bool, args: list[str], warnings: bool = True
) -> Launch:
    """The agent command and environment (the binary is not checked)."""
    values = config.values
    if not values.get("agent"):
        raise ConfigError(f"'agent' is not set in any {CONFIG_NAME}")
    name = values["agent"]
    if (agent := AGENTS.get(name)) is None:
        raise ConfigError(
            f"unsupported agent '{name}' (supported: {', '.join(AGENTS)})"
        )
    binary = agent.sandbox_binary if sandbox else agent.binary
    env = dict(os.environ)
    if agent_env := values.get("agent_env"):
        env[agent.env_var] = agent_env
    else:
        log.debug(f"agent_env not set, keeping {agent.env_var} from environment")
    # Drop an inherited value so a nested al without `name` shows no stale name
    env.pop(NAME_ENV_VAR, None)
    if env_name := values.get("name"):
        env[NAME_ENV_VAR] = env_name
    plugin_args = [arg for p in config.plugins for arg in ("--plugin-dir", p)]
    devenv_dirs = [config.devenv_dir] if config.devenv_dir else []
    instructions = instruction_plugins(config.plugins, warnings) + devenv_dirs
    plugin_args += inject_instructions(name, instructions, env, warnings)
    if sandbox:
        # sandbox flags first so sclaude/scopilot consume them; .devenv may lie
        # outside the sandbox's area (al writes it before exec, so read-only);
        # then the sandbox block from devenv.yaml
        plugin_args = [
            a
            for p in config.plugins + devenv_dirs
            for a in (
                "--allow-dir-rw" if p == config.local_plugin else "--allow-dir",
                p,
            )
        ] + sandbox_args(config) + plugin_args
    config_args = config.args["agent_args"]
    if sandbox:
        config_args = config_args + config.args["sandbox_agent_args"]
    return Launch(
        [binary, *plugin_args, *config_args, *args],
        env,
        agent.env_var,
        agent_env or None,
        instructions,
    )


def tilde(path: str | Path) -> str:
    """Display a path with the home directory shortened to ~."""
    path = Path(path)
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)


def header_panel(config: Config) -> Panel:
    """The environment's `name` (else "al") in a rounded box."""
    return Panel(
        f"[accent]{escape(name)}[/accent]"
        if (name := config.values.get("name"))
        else "[accent]al[/accent] — agent wrapper",
        box=box.ROUNDED,
        expand=False,
        padding=(0, 2),
    )


def rows_table(rows: list[tuple[str, str]], label_width: int = 0) -> Table:
    """label : value rows (markup in values); an empty label continues the
    previous row without a separator."""
    table = Table(box=None, show_header=False, padding=0)
    table.add_column(style="muted", no_wrap=True, min_width=label_width)
    table.add_column(style="muted")  # ": " separator
    table.add_column(overflow="fold")
    for label, value in rows:
        table.add_row(f"{label} " if label else "", ": " if label else "", value)
    return table


def show_summary(config: Config, launch: Launch) -> None:
    """Print a header panel and the resolved settings (to stderr, so the
    agent's stdout stays clean when piped)."""
    err_console.print(header_panel(config))
    rows = {
        # agent binary with its config dir (launch.env_var), if set
        "Agent": f"[info]{escape(launch.command[0])}[/info] "
        + (
            f"[muted]\\[[/muted][path]{escape(tilde(launch.agent_env))}[/path][muted]][/muted]"
            if launch.agent_env
            else "[muted](default config)[/muted]"
        ),
        "Plugins": ", ".join(f"[path]{escape(tilde(p))}[/path]" for p in config.plugins)
        or "[muted](none)[/muted]",
        "Instructions": ", ".join(
            f"[path]{escape(Path(p).name)}[/path]" for p in launch.instructions
        )
        or "[muted](none)[/muted]",
        "Arguments": escape(shlex.join(launch.command[1:])) or "[muted](none)[/muted]",
        "gh account": escape(config.values.get("gh_account") or "")
        or "[muted](unchanged)[/muted]",
    }
    err_console.print(rows_table(list(rows.items())))


def return_pressed_within(seconds: float) -> bool:
    """True if Return is pressed on the terminal within `seconds` (the line is
    consumed). In canonical mode stdin only becomes readable after Return."""
    if not sys.stdin.isatty():
        time.sleep(seconds)
        return False
    ready, _, _ = select.select([sys.stdin], [], [], seconds)
    if ready:
        sys.stdin.readline()
    return bool(ready)


def press_any_key_to_start() -> None:
    # unsafe_ask raises KeyboardInterrupt on Ctrl-C (ask() returns None
    # for both a key press and Ctrl-C)
    err_console.print()
    questionary.press_any_key_to_continue(
        "👉 Press any key to start (Ctrl-C to abort)…"
    ).unsafe_ask()


def wait_before_start(prompt: bool) -> None:
    """Wait for a key press (--prompt) or START_DELAY_SECONDS before starting
    the agent. Return during the delay switches to waiting for a key press."""
    if not prompt:
        prompt = return_pressed_within(START_DELAY_SECONDS)
        if prompt:
            log.debug("[USER] Pressed Return during start delay, waiting for key")
    if prompt:
        press_any_key_to_start()


def find_configs_or_fail() -> list[Path]:
    configs = find_configs(Path.cwd().resolve(), Path.home().resolve())
    if not configs:
        raise ConfigError(f"no {CONFIG_NAME} found between current directory and home")
    return configs


NAME_STYLE = "fg:ansicyan"
PATH_STYLE = "fg:ansibrightblack"  # grey


def config_name(path: Path) -> str:
    """The `name` of a devenv.yaml; empty if unset or the file is invalid."""
    try:
        name = parse_yaml(path).get("name", "")
    except AlError as e:
        log.debug(f"{path}: {e}")
        return ""
    return name if isinstance(name, str) else ""


def select_config(question: str, skip: str | None = None) -> Path | None:
    """Pick one of the devenv.yaml files that apply here (deepest first).
    With skip, a last choice with that title returns None (and no
    devenv.yaml is required)."""
    if skip is None:
        configs = find_configs_or_fail()
    else:
        configs = find_configs(Path.cwd().resolve(), Path.home().resolve())
    configs.reverse()
    log.debug(f"config files: {configs}")
    names = [config_name(path) for path in configs]
    width = max(map(len, names), default=0)
    choices: list[tuple[Title, Path | None]] = [
        (
            [(NAME_STYLE, f"{name:<{width}}  "), (PATH_STYLE, tilde(path))]
            if width
            else [(PATH_STYLE, tilde(path))],
            path,
        )
        for name, path in zip(names, configs)
    ]
    if skip is not None:
        choices.append((skip, None))
    return choose(question, choices)


CONFIG_TEMPLATE = """\
# Development environment config file
name:

# Agent configuration
agent:
agent_env:
agent_args:
add_agent_args:
plugins:
add_plugins:

# Instructions for the agent (Markdown; instructions replaces inherited text,
# add_instructions appends)
instructions:
add_instructions:

# Variables and paths for the agent (NAME: value; paths relative to this file)
vars:
paths:

# Agent sandbox configuration (only with --sandbox)
sandbox_agent_args:
add_sandbox_agent_args:
# sandbox: replaces the inherited block, add_sandbox: appends per option
# (allow-dir, allow-dir-rw: paths relative to this file; profile; open-network)
sandbox:
add_sandbox:

# Tool configuration
gh_account:
"""


def create_config(args: list[str]) -> None:
    """`al config create [--open]`: create ./devenv.yaml with empty keys."""
    _, open_it = split_open_flag("config create", args, 0)
    path = Path.cwd().resolve() / CONFIG_NAME
    if path.exists():
        raise AlError(f"{tilde(path)} already exists")
    log.debug(f"[USER] config create {path}")
    path.write_text(CONFIG_TEMPLATE)
    parse_yaml(path)  # the template must stay valid
    err_console.print(f"✅ [success]Created {escape(tilde(path))}[/success]")
    if open_it:
        open_path(path)


def config_command(args: list[str]) -> None:
    """`al config [create [--open]]`"""
    if not args:
        open_config()
    elif args[0] == "create":
        create_config(args[1:])
    else:
        raise AlError("usage: al config | al config create [--open]")


def open_config() -> None:
    """`al config`: pick one of the devenv.yaml files and open it."""
    path = select_config("Open which config file?")
    assert path is not None  # no skip choice
    open_path(path)


def run(sandbox: bool, prompt: bool, args: list[str]) -> NoReturn:
    configs = find_configs_or_fail()
    config = load_config(configs)
    add_local_plugin_to(config, Path.cwd().resolve())
    log.debug(f"merged config: {config}")
    config.devenv_dir = write_devenv_instructions(config)
    launch = build_launch(config, sandbox, args)
    if shutil.which(launch.command[0]) is None:
        raise LaunchError(f"'{launch.command[0]}' not found in PATH")
    show_summary(config, launch)
    wait_before_start(prompt)
    if account := config.values.get("gh_account"):
        switch_gh_account(account)
    log.debug(f"exec {launch.command}")
    os.execvpe(launch.command[0], launch.command, launch.env)


app = typer.Typer(add_completion=False, pretty_exceptions_enable=False)


@app.command(
    context_settings={"allow_extra_args": True, "ignore_unknown_options": True},
    help=HELP,
    options_metavar="[OPTIONS] [ARGS... | COMMAND]",
)
def main(
    ctx: typer.Context,
    sandbox: Annotated[
        bool,
        typer.Option(
            "--sandbox", help="Start sclaude / scopilot instead of claude / copilot."
        ),
    ] = False,
    prompt: Annotated[
        bool,
        typer.Option(
            "--prompt",
            help="Wait for a key press before starting (default: 1 s delay, Return pauses).",
        ),
    ] = False,
) -> None:
    try:
        # subcommands only as the very first argument; `al -- config` passes
        # "config" to the agent (click drops the "--" from ctx.args).
        if sys.argv[1:2] == ["config"]:
            config_command(sys.argv[2:])
        elif sys.argv[1:2] == ["plugin"]:
            plugin_command(sys.argv[2:])
        elif sys.argv[1:2] == ["skills"]:
            show_skills(sys.argv[2:])
        elif sys.argv[1:2] == ["instructions"]:
            show_instructions(sys.argv[2:])
        elif sys.argv[1:2] == ["memory"]:
            show_memory(sys.argv[2:])
        elif sys.argv[1:2] == ["trust"]:
            trust_dirs(sys.argv[2:])
        elif sys.argv[1:2] == ["info"]:
            show_info(sys.argv[2:])
        else:
            run(sandbox, prompt, ctx.args)
    except AlError as e:
        error(str(e))
        raise typer.Exit(1) from e
    except KeyboardInterrupt:
        err_console.print("⚠️ [warning]Aborted[/warning]")
        raise typer.Exit(130) from None


if __name__ == "__main__":
    install_rich_traceback()
    logging.basicConfig(
        level=logging.DEBUG if os.environ.get("AL_DEBUG") else logging.WARNING,
        format="%(message)s",
        handlers=[RichHandler(console=err_console, show_path=False)],
    )
    app()
