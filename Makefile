UNAME := $(shell uname)
export PATH := $(HOME)/.local/share/mise/shims:$(HOME)/.local/bin:$(HOME)/bin:$(HOME)/.nix-profile/bin:$(HOME)/.local/state/nix/profile/bin:/nix/var/nix/profiles/default/bin:$(HOME)/go/bin:$(PATH):/opt/homebrew/bin:/usr/local/bin
ifneq (,$(findstring Linux,$(UNAME)))
	default_shell_install := sh ./scripts/configure-default-zsh.sh
else
	default_shell_install := true
endif

is_wsl := $(shell test -r /proc/sys/kernel/osrelease && grep -qi microsoft /proc/sys/kernel/osrelease && echo 1 || echo 0)
alacritty_config_dir := $(HOME)/.config/alacritty
kitty_config_dir := $(HOME)/.config/kitty
codex_config_file := $(HOME)/.codex/config.toml
workspace_codex_config_file := ./codex/config.toml
claude_settings_file := $(HOME)/.claude/settings.json
workspace_claude_settings_file := ./claude/settings.json
cursor_config_dir := $(HOME)/.cursor
grok_config_file := $(HOME)/.grok/config.toml
workspace_grok_config_file := ./grok/config.toml
ifeq ($(is_wsl),1)
windows_appdata := $(shell cmd.exe /C echo %APPDATA% 2>/dev/null | tr -d '\r')
alacritty_config_dir := $(shell wslpath -u '$(windows_appdata)')/alacritty
endif

lazy_command ?= restore
# $(call mirror,<folder here>,<installed folder>): makes the installed folder a copy of the one here.
# rsync leaves a file that did not change alone: a program that runs from the installed folder never
# finds one missing, and Neovim keeps the Lua it compiled. Without rsync the folder is emptied first.
mirror = mkdir -p $(2) && if command -v rsync >/dev/null 2>&1; then rsync -rlp --checksum --delete $(1)/ $(2)/; \
	else find $(2) -mindepth 1 -maxdepth 1 -exec rm -rf {} + && cp -pR $(1)/. $(2)/; fi
shortcut_names ?=

ifneq ($(IS_CI_WORKSPACE),1)
	desktop_setup := ardia hammerspoon-config
endif

.PHONY: help setup setup-runtime nix-install homebrew-install update upgrade-deps setup-deps apps macos-keyboard macos-shortcuts default-shell fonts-install nvim nvim-config nvim-lock nvim-test agent-clis verify-agent-clis herdr-core agents-config codex-config claude-config cursor-config grok-config tmux tmux-config alacritty alacritty-config kitty kitty-config neovide neovide-config scripts skills-sync workspace-bin cleanup test mkws-test skills-hub-test skills-sync-test install-agent-clis-test install-herdr-core-test install-homebrew-test cmds-hub-test codex-config-test claude-config-test cursor-config-test grok-config-test claude-launch-test grok-launch-test workspace-shell-test mcursor-persist-test epoch-tools-test base64-tools-test tunnel-test tunnel-status-test wsync-test go-remote-test go-wrapper-test nix-test
help:
	@fgrep -h "##" $(MAKEFILE_LIST) | fgrep -v fgrep | sed -e 's/\\$$//' | sed -e 's/##/\n\t/'

setup:  ## Install workspace tools, configs, and terminal agent CLIs.
setup: setup-deps
	$(MAKE) setup-runtime
	@echo "setup: done. Open a new terminal (or run: exec \$$SHELL -l) so this shell picks up nix, mise and Homebrew on PATH."

setup-runtime: ## Install workspace configs and terminal agent CLIs after deps are available
setup-runtime: default-shell fonts-install workspace-bin agents-config nvim-config tmux-config alacritty-config kitty-config neovide-config macos-keyboard $(desktop_setup) cleanup agent-clis herdr-core skills-sync

nix-install: ## Install Nix if missing (single-user on Linux, daemon on macOS)
	sh ./scripts/install-nix.sh

homebrew-install: ## Install Homebrew on macOS if missing (desktop apps are casks); skipped elsewhere
	sh ./scripts/install-homebrew.sh

update: upgrade-deps ## Update Nix dependencies, workspace runtime, and Neovim plugin lockfile.
	$(MAKE) lazy_command=sync setup-runtime
	$(MAKE) nvim-lock

upgrade-deps: nix-install ## Update Nix dependency lockfile and install the updated dependency profile.
	. ./scripts/nix-profile.sh && nix --extra-experimental-features 'nix-command flakes' flake update
	$(MAKE) setup-deps

# `profile upgrade` reads the folder the profile was installed from. When that is another checkout, this
# one replaces it; it is built first, so a failed build leaves the installed tools alone.
setup-deps: ## Setup deps
setup-deps: nix-install homebrew-install
	test -f flake.lock
	. ./scripts/nix-profile.sh && \
		nix() { command nix --extra-experimental-features 'nix-command flakes' "$$@"; } && \
		installed=$$(nix profile list | awk '/^Name:/ { found = /workspace-deps/ } found && /^Original flake URL:/ { print $$NF }') && \
		if [ "$$installed" = "path:$(CURDIR)" ]; then \
			nix profile upgrade --no-update-lock-file workspace-deps; \
		else \
			nix build --no-link --no-update-lock-file "path:$(CURDIR)#workspace-deps" && \
			if [ -n "$$installed" ]; then nix profile remove workspace-deps; fi && \
			nix profile add --no-update-lock-file "path:$(CURDIR)#workspace-deps"; \
		fi && \
		if ! command -v mise >/dev/null 2>&1; then \
			echo "setup-deps: mise is not on PATH after installing the Nix profile ($$PATH)" >&2; \
			exit 1; \
		fi && \
		mise use --global node@22 && \
		mise reshim

apps: ## Install macOS GUI apps via Homebrew cask
apps: homebrew-install ardia hammerspoon
ifeq ($(UNAME),Darwin)
	@if ! command -v brew >/dev/null 2>&1; then \
		echo "apps: Homebrew is required on macOS" >&2; \
		exit 1; \
	fi
	@for app in maccy thebrowsercompany-dia stats codexbar monitorcontrol; do brew install --cask "$$app" || true; done
	@if command -v codexbar >/dev/null 2>&1; then \
		codexbar config enable --provider codex; \
		codexbar config enable --provider cursor; \
	fi
else
	@echo "apps: skipped; macOS-only"
endif

.PHONY: ardia hammerspoon hammerspoon-install hammerspoon-config
ardia: homebrew-install ## Install the browser when absent; keep an existing installation
ifeq ($(UNAME),Darwin)
	@if [ -d /Applications/Ardia.app ] || [ -d "$(HOME)/Applications/Ardia.app" ]; then \
		echo "Browser already installed; keeping its current version"; \
	else \
		brew install --cask ardia-browser/tap/ardia; \
	fi
else
	@echo "Browser installation skipped; macOS-only"
endif

hammerspoon: hammerspoon-config ## Install desktop automation and its configuration

hammerspoon-install: homebrew-install ## Install the desktop automation app
ifeq ($(UNAME),Darwin)
	brew install --cask hammerspoon
else
	@echo "Desktop automation installation skipped; macOS-only"
endif

hammerspoon-config: hammerspoon-install ## Install and load desktop shortcuts and sidebar mouse controls
ifeq ($(UNAME),Darwin)
	mkdir -p "$(HOME)/.hammerspoon"
	cp ./hammerspoon/init.lua "$(HOME)/.hammerspoon/init.lua"
	@if pgrep -x Hammerspoon >/dev/null; then \
		hs -c 'hs.timer.doAfter(0.2, hs.reload)'; \
	else \
		open -g -a Hammerspoon; \
	fi
else
	@echo "Desktop automation configuration skipped; macOS-only"
endif

macos-keyboard: ## Configure keyboard repeat, Caps Lock, and trackpad tap to click
ifeq ($(UNAME),Darwin)
	@defaults write -g KeyRepeat -int 2
	@defaults write -g InitialKeyRepeat -int 10
	@defaults write com.apple.AppleMultitouchTrackpad Clicking -bool true
	@defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad Clicking -bool true
	@defaults write -g com.apple.mouse.tapBehavior -int 1
	@defaults -currentHost write -g com.apple.mouse.tapBehavior -int 1
	@/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
	@mkdir -p "$(HOME)/Library/LaunchAgents"
	@cp ./macos/local.workspace.keyboard-remap.plist "$(HOME)/Library/LaunchAgents/local.workspace.keyboard-remap.plist"
	@launchctl bootout "gui/$$(id -u)" "$(HOME)/Library/LaunchAgents/local.workspace.keyboard-remap.plist" >/dev/null 2>&1 || true
	@launchctl bootstrap "gui/$$(id -u)" "$(HOME)/Library/LaunchAgents/local.workspace.keyboard-remap.plist"
else
	@echo "macos-keyboard: skipped; macOS-only"
endif

macos-shortcuts: workspace-bin ## Build and open the local Shortcut imports
ifeq ($(UNAME),Darwin)
	@rm -rf ./tmp/macos-shortcuts
	@mkdir -p ./tmp/macos-shortcuts
	@set -e; \
	if [ -n "$(shortcut_names)" ]; then \
		set --; \
		for name in $(shortcut_names); do set -- "$$@" "./macos/shortcuts/$$name.wflow"; done; \
	else \
		set -- ./macos/shortcuts/*.wflow; \
	fi; \
	for workflow in "$$@"; do \
		test -f "$$workflow"; \
		name=$$(basename "$$workflow" .wflow); \
		plutil -lint "$$workflow"; \
		shortcuts sign --mode anyone --input "$$workflow" --output "./tmp/macos-shortcuts/$$name.shortcut"; \
	done
	@open ./tmp/macos-shortcuts/*.shortcut
else
	@echo "macos-shortcuts: skipped; macOS-only"
endif

default-shell: ## Configure zsh on Linux when already running as an administrator
	@$(default_shell_install)

fonts-install: ## Register Nix-installed terminal fonts with the OS
	sh ./scripts/install-nix-fonts.sh

nvim: ## Install neovim + all plugins
nvim: setup-deps nvim-config cleanup

nvim-config: ## Install neovim configuration, theme + extension + plugins, ~/bin scripts, and agent settings
nvim-config: workspace-bin agents-config
	$(call mirror,./nvim,~/.config/nvim)
	nvim --headless "+lua require('luanphan.lazy_sync')('$(lazy_command)'); require('luanphan.global_settings').ensure_config()" +qa

nvim-lock: ## Refresh nvim/lazy-lock.json from the installed Neovim config.
	cp ~/.config/nvim/lazy-lock.json ./nvim/lazy-lock.json

nvim-test: verify-agent-clis ## Run headless Neovim smoke tests in JOBS parallel Neovims (auto from CPU count, 1 for ONLY; ONLY="<part of a test name>" runs a subset)
	@if [ -z "$(ONLY)" ]; then \
		send_out=$$(mktemp /tmp/agent-send-XXXXXX); \
		(nvim --headless -u NONE -i NONE "+luafile tests/nvim-agent-send-test.lua" >"$$send_out" 2>&1) & \
		send_pid=$$!; \
		ONLY="$(ONLY)" JOBS="$(JOBS)" sh ./tests/run-nvim-smoke-tests.sh; \
		smoke_status=$$?; \
		wait "$$send_pid"; \
		send_status=$$?; \
		cat "$$send_out"; \
		rm -f "$$send_out"; \
		[ "$$smoke_status" -eq 0 ] && [ "$$send_status" -eq 0 ]; \
	else \
		ONLY="$(ONLY)" JOBS="$(JOBS)" sh ./tests/run-nvim-smoke-tests.sh; \
	fi

nvim-bench: ## Run isolated Neovim performance benchmark (agents, workspace switch, git diff, nav under FSEvents churn)
	sh ./tests/run-nvim-bench.sh

nvim-bench-compare: ## Compare Neovim performance against a git commit (BASE=<commit>, ROUNDS=2, BENCH_CHECK=1)
	@test -n "$(BASE)" || { echo "Usage: make nvim-bench-compare BASE=<git-commit> [ROUNDS=2] [BENCH_CHECK=1]" >&2; exit 2; }
	ROUNDS="$(if $(ROUNDS),$(ROUNDS),2)" BENCH_CHECK="$(if $(BENCH_CHECK),$(BENCH_CHECK),0)" sh ./tests/run-nvim-bench.sh --compare "$(BASE)"

agent-clis: ## Install terminal agent CLIs used by Neovim
	chmod +x ./scripts/install-agent-clis.sh
	./scripts/install-agent-clis.sh install

verify-agent-clis: ## Verify terminal agent CLIs used by Neovim
	chmod +x ./scripts/install-agent-clis.sh
	./scripts/install-agent-clis.sh verify

herdr-core: ## Install herdr-core (hc), which runs the Neovim agent terminals, if missing
	sh ./scripts/install-herdr-core.sh install

agents-config: claude-config codex-config cursor-config grok-config ## Install Claude Code, Codex, Cursor, and Grok settings and hooks used by the editor

codex-config: workspace-bin ## Merge workspace Codex config into the real Codex config
	merge_toml "$(codex_config_file)" "$(workspace_codex_config_file)"

claude-config: workspace-bin ## Merge workspace Claude Code settings into the real Claude Code settings
	merge_json "$(claude_settings_file)" "$(workspace_claude_settings_file)"

# Cursor runs the editor plugin's prompt hook only when the user's own hooks file has a prompt hook too.
cursor-config: workspace-bin ## Merge workspace Cursor settings and prompt hook into the real Cursor config
	merge_json "$(cursor_config_dir)/cli-config.json" ./cursor/cli-config.json
	merge_json "$(cursor_config_dir)/hooks.json" ./cursor/hooks.json

grok-config: workspace-bin ## Merge workspace Grok config into the real Grok config
	merge_toml "$(grok_config_file)" "$(workspace_grok_config_file)"

tmux: ## Install tmux + configurations + plugins
tmux: setup-deps tmux-config cleanup

tmux-config: workspace-bin ## Install tmux-config
	@if ! tmux has-session 2>/dev/null; then \
		env -u NO_COLOR tmux new-session -d -x 80 -y 24; \
	fi
	test -d ~/.config/tmux/plugins/tpm || git clone https://github.com/tmux-plugins/tpm ~/.config/tmux/plugins/tpm
	cp ./tmux/.tmux.conf ~/.tmux.conf
	tmux source ~/.tmux.conf
	~/.config/tmux/plugins/tpm/scripts/install_plugins.sh

alacritty: ## install alacritty and all config
alacritty: alacritty-config

alacritty-config: ## Install alacritty + config + theme
	test -d "$(alacritty_config_dir)" || mkdir -p "$(alacritty_config_dir)"
	cp -r ./alacritty/. "$(alacritty_config_dir)/"

kitty: ## Install kitty and config
kitty: kitty-config

.PHONY: kitty-install
kitty-install: homebrew-install ## Install the terminal with the platform package manager
ifeq ($(UNAME),Darwin)
	@if ! command -v brew >/dev/null 2>&1; then \
		echo "Homebrew is required on macOS" >&2; \
		exit 1; \
	fi
	brew install --cask kitty
else
kitty-install: setup-deps
endif

kitty-config: ## Install kitty config
kitty-config: kitty-install
	test -d "$(kitty_config_dir)" || mkdir -p "$(kitty_config_dir)"
	cp -r ./kitty/. "$(kitty_config_dir)/"
	kitten themes --dump-theme 'Gruvbox Dark' > "$(kitty_config_dir)/current-theme.conf"

neovide: ## Install Neovide and its configuration on macOS
neovide: setup-deps fonts-install neovide-config

neovide-config: ## Install Neovide configuration on macOS
ifeq ($(UNAME),Darwin)
	test -d ~/.config/neovide || mkdir -p ~/.config/neovide
	cp ./neovide/config.toml ~/.config/neovide/config.toml
else
	@echo "neovide-config: skipped; macOS-only"
endif

scripts: ## chmod +x for all scripts
	chmod -R +x ./scripts

skills-sync: ## Install local and external skills to all supported AI agents
	chmod +x ./scripts/sync-skills.sh
	./scripts/sync-skills.sh

workspace-bin: ## Install ./bin scripts and workspace shell setup
	$(call mirror,./bin,~/bin)
	find ~/bin -type f -exec chmod +x {} +
	@sh ./bin/workspace-shell-sync
	@sh ./bin/tmux-refresh-idle-zshrc

TEST_JOBS ?= 8
test: ## Run smoke tests in parallel (override with TEST_JOBS=N)
	$(MAKE) --no-print-directory -j$(TEST_JOBS) test-all

.PHONY: test-all
test-all: mkws-test skills-hub-test skills-sync-test install-agent-clis-test install-herdr-core-test install-homebrew-test cmds-hub-test codex-config-test claude-config-test cursor-config-test grok-config-test claude-launch-test grok-launch-test workspace-shell-test mcursor-persist-test epoch-tools-test base64-tools-test tunnel-test tunnel-status-test wsync-test go-remote-test go-wrapper-test nix-test nix-install-test

.PHONY: nix-install-test
nix-install-test: ## Verify Nix installation modes and privilege handling
	sh ./tests/install-nix-smoke-test.sh

mkws-test: ## Run mkws/meta-hub smoke tests
	sh ./tests/mkws-smoke-test.sh

skills-hub-test: ## Run skills-hub smoke tests
	sh ./tests/skills-hub-smoke-test.sh

skills-sync-test: ## Verify global skill synchronization commands
	sh ./tests/sync-skills-smoke-test.sh

install-agent-clis-test: ## Verify terminal agent CLI installation behavior
	sh ./tests/install-agent-clis-smoke-test.sh

install-herdr-core-test: ## Verify herdr-core installation behavior
	sh ./tests/install-herdr-core-smoke-test.sh

install-homebrew-test: ## Verify Homebrew installation behavior
	sh ./tests/install-homebrew-smoke-test.sh

cmds-hub-test: ## Run cmds-hub smoke tests
	sh ./tests/cmds-hub-smoke-test.sh

codex-config-test: ## Run Codex config smoke tests
	sh ./tests/codex-config-smoke-test.sh

cursor-config-test: ## Run Cursor config merge smoke tests
	sh ./tests/cursor-config-smoke-test.sh

grok-config-test: ## Run Grok config merge smoke tests
	sh ./tests/grok-config-smoke-test.sh

claude-config-test: ## Run Claude Code settings merge smoke tests
	sh ./tests/claude-config-smoke-test.sh

claude-launch-test: ## Run the editor's Claude Code launch script smoke tests
	sh ./tests/claude-launch-smoke-test.sh

grok-launch-test: ## Run the editor's Grok launch script smoke tests
	sh ./tests/grok-launch-smoke-test.sh

mcursor-persist-test: ## Run native Cursor persist wrapper smoke tests
	sh ./tests/mcursor-persist-smoke-test.sh

epoch-tools-test: ## Run epoch conversion command smoke tests
	sh ./tests/epoch-tools-smoke-test.sh

base64-tools-test: ## Run Base64 conversion command smoke tests
	sh ./tests/base64-tools-smoke-test.sh

tunnel-status-test: ## Run smoke tests of the tunnel's status in Neovim
	sh ./tests/tunnel-status-smoke-test.sh

tunnel-test: ## Run workspace tunnel smoke tests
	sh ./tests/tunnel-smoke-test.sh

wsync-test: ## Run guarded Mutagen workspace sync smoke tests
	sh ./tests/wsync-smoke-test.sh

go-remote-test: ## Run automatic remote Go test routing smoke tests
	sh ./tests/go-remote-test-smoke-test.sh

go-wrapper-test: ## Run Go wrapper toolchain-selection smoke tests
	sh ./tests/go-wrapper-smoke-test.sh

workspace-shell-test: ## Run workspace shell and npm global-install smoke tests
	sh ./tests/workspace-shell-smoke-test.sh
	bash ./tests/npm-global-smoke-test.sh

nix-test: ## Run Nix smoke tests
	sh ./tests/nix-smoke-test.sh

cleanup: ## Clean up ./tmp folder
	rm -rf ./tmp
