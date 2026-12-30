# Claude instructions (this workspace)

This repo is the user's dotfiles / workspace tooling root: Neovim config, tmux, Alacritty, shared scripts under `bin/`, and reusable skills under `skills/`. Each subsystem has a Makefile target that installs it into the live location on the user's machine. The rule is: **edit in this repo, then run the matching Make target before considering the change complete** — otherwise the edit exists only in the repo, not in what the user actually uses.

## Generic workspace rule

- This repo must stay generic because it is workspace tooling meant to adapt to any company, team, or project.
- Do not mention company names, team names, project names, internal service names, codebase names, environment variable names, domain terms, product names, business entities, or workflow-specific identifiers in committed files.
- This rule applies to examples, diagrams, placeholder names, comments, docs, skill instructions, scripts, config, and final output that describes repo changes.
- Use neutral placeholders such as `<user-focus>`, `<service-a>`, `<repo-a>`, `<method-name>`, `<field-name>`, `<topic-name>`, `example-service`, or `example-repo`.
- Before editing or syncing this repo, scan new text for non-generic names and replace them with neutral placeholders.

## Sync Runtime Instructions

The runtime instruction files carry the **same instructions**, mirrored for different agent runtimes. Whenever you edit ONE of them, you MUST apply the **identical change** to the other in the same turn — no exceptions, no "I'll do the other one later". A reviewer should be able to `diff CLAUDE.md AGENTS.md` and see only the title-line difference (`# Claude instructions` vs. `# Agent instructions`). If the two files drift, agents on different runtimes will follow different rules — that's the bug this rule prevents.

## Neovim configuration

- Neovim config lives under `nvim/` in this repository. The `nvim-config` Makefile target first runs `workspace-bin` and `agents-config` (Claude Code, Codex, and Cursor settings and hooks), then copies the files that changed to `~/.config/nvim/` and restores the plugins that are not at `lazy-lock.json`.
- Before working on it, read `nvim/lua/luanphan/README.md`: where things are, what to reuse, the fastest test loop, and the rules that keep the editor fast.
- After editing any file under `nvim/**/*.lua`, run from the repository root:

```bash
make nvim-config
```

## Skills

- Reusable skills live under `skills/<skill-name>/SKILL.md`. The `skills-sync` target uses `npx skills` to install all local skills into all supported local agent skill directories.
- After adding or editing anything under `skills/**`, run:

```bash
make skills-sync
```

## Shared scripts (bin)

- CLI helpers live under `bin/` (e.g. `mkws`). Shared environment setup lives at `bin/shell/workspace-env.sh`; interactive shell setup lives at `bin/shell/workspace.sh`. The `workspace-bin` target copies `./bin/.` into `~/bin/`, ensures `~/.zprofile` sources the environment file, and ensures `~/.zshrc`, `~/.bashrc`, and `~/.profile` source the interactive file.
- After adding or editing anything under `bin/**`, run:

```bash
make workspace-bin
```

## Tmux / Alacritty / Kitty

- Configs live under `tmux/`, `alacritty/`, and `kitty/`. Use `make tmux-config`, `make alacritty-config`, or `make kitty-config` after edits to install them.

## Running tests

- Run the smallest test subset that covers the change. Run a full test suite only when the user explicitly asks for it.
- Run Neovim smoke tests through Make with `make nvim-test ONLY="<part of a test name>"`. Never run `nvim --headless "+luafile tests/nvim-smoke-test.lua"` by hand.
- Save test output to a temporary log. Check the exit status and a short summary, then read the relevant error and surrounding lines if a test fails.
- The Make target sets the isolation the tests depend on: the agent backend is forced to tmux and the recent-paths file is a temp file. Without it, test Neovims attach to the user's real herdr-core session, adopt the live terminals as their own panes, and a test that closes panes kills and removes them. This has destroyed every running agent session once.
- Anything that talks to herdr-core outside the Make target (a probe, a one-off script, a new test) must set its own `HC_SESSION`, stop that core when done, and delete its state folder. The default session is the user's live work: read it, never create, label, kill, or remove terminals in it unless the user asks for that exact action.
- The same holds for every other live resource: the user's tmux servers, saved-session folders under the Neovim state directory, and agent config. A test or probe gets its own socket, session, or temp folder.
- The usage row above the agents sidebar reads the agents' session logs and Cursor/Grok saved logins, and asks Cursor's service. `tests/nvim-smoke-test.lua` points `CODEX_HOME`, `GROK_HOME`, `NVIM_CURSOR_LOGIN_FILE`, `NVIM_CURSOR_API`, `NVIM_GROK_AUTH_FILE`, `NVIM_GROK_API`, and `NVIM_GROK_USAGE_CMD` at empty places of its own; a probe that opens the agents panel outside the Make target sets the same variables.
- The smoke tests load the installed config under `~/.config/nvim/`, not this repo: run `make nvim-config` after an edit and before `make nvim-test`, or the tests exercise the old code.
- Before any test or probe command, check what it will touch if an environment variable is missing, and prefer a guard inside the test file over remembering to pass the variable.

## Test quality

- Do not add tests that only grep static repository files to prove that fixed strings are present.
- Static assertions against configuration files are not meaningful smoke tests in this workspace.
- Prefer real behavior tests: execute the target CLI against fixtures, parse configuration with the real tool or an official parser, run Neovim headless for editor behavior, run tmux behavior through a fake or real tmux boundary, or evaluate/build Nix outputs.
- If a change cannot be tested meaningfully, skip the test and state that no meaningful automated test was added.

## General

- Prefer editing in this repo, then running the install target — never edit installed copies or symlinks under `~/.config/`, `~/bin/`, or agent skill directories directly, since they're overwritten or relinked on the next sync.
- `make help` lists every target with its description.
