#!/usr/bin/env python3
"""Enable Cursor's terminal title status and its prompt hook while preserving its other settings."""

import json
import os
import re
from pathlib import Path
from tempfile import NamedTemporaryFile


def write_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(data, output, indent=2)
            output.write("\n")
            output.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def show_status_in_title():
    root = os.environ.get("CURSOR_CONFIG_DIR", "").strip()
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    directory = Path(root) if root else Path(xdg) / "cursor" if xdg else Path.home() / ".cursor"
    path = directory / "cli-config.json"
    config = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {"version": 1}
    display = config.setdefault("display", {})
    if display.get("showStatusIndicators") is not True:
        display["showStatusIndicators"] = True
        write_json(path, config)


# Cursor's terminal program runs a plugin's hooks for a prompt only when the user's own hooks file
# has a hook for prompts too. So the plugin's hook, which reports the model, is registered there.
# The program appends the event to the command as a here-document: the command stays one command.
HOOK = "luanphan/agents/plugins/cursor/hooks/record-session"
COMMAND = '"${XDG_CONFIG_HOME:-$HOME/.config}/nvim/lua/' + HOOK + '"'


def report_model_on_prompt():
    path = Path.home() / ".cursor" / "hooks.json"
    text = path.read_text(encoding="utf-8") if path.exists() else '{"version": 1, "hooks": {}}'
    try:
        config = json.loads(text)
    except ValueError:
        print(f"cursor: {path} is not valid JSON; the prompt hook was not added")
        return
    hooks = config.setdefault("hooks", {}) if isinstance(config, dict) else None
    if not isinstance(hooks, dict) or not isinstance(hooks.setdefault("beforeSubmitPrompt", []), list):
        print(f"cursor: {path} has an unexpected layout; the prompt hook was not added")
        return
    entries = hooks["beforeSubmitPrompt"]
    others = [entry for entry in entries if not (isinstance(entry, dict) and HOOK in str(entry.get("command", "")))]
    wanted = others + [{"command": COMMAND}]
    if entries != wanted or "version" not in config:
        hooks["beforeSubmitPrompt"] = wanted
        config.setdefault("version", 1)
        write_json(path, config)
        text = path.read_text(encoding="utf-8")
    # The terminal program drops "//" and the rest of its line before it reads the file.
    try:
        json.loads(re.sub(r"/\*[\s\S]*?\*/", "", re.sub(r"//.*$", "", text, flags=re.M)))
    except ValueError:
        print(f'cursor: {path} has "//" inside a value; the terminal program ignores the whole file, the prompt hook included')


if __name__ == "__main__":
    show_status_in_title()
    report_model_on_prompt()
