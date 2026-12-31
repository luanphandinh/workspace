#!/bin/sh
# Isolated Neovim performance benchmark runner and commit-vs-commit comparator.
# Never touches ~/.config/nvim, live herdr-core sessions, live tmux servers, or live Neovim state.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BENCH_LUA="$REPO_ROOT/tests/nvim-bench.lua"
HC_BIN="$(command -v herdr-core || echo "$HOME/.local/bin/herdr-core")"

MODE="single"
BASE_REF=""
ROUNDS="${ROUNDS:-2}"
OUT_JSON=""
CHECK="${BENCH_CHECK:-0}"
MAX_REGRESSION_PCT="${MAX_REGRESSION_PCT:-35}"
MIN_REGRESSION_MS="${MIN_REGRESSION_MS:-3.0}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --compare)
      MODE="compare"
      BASE_REF="${2:?--compare requires a git commit or ref}"
      shift 2
      ;;
    --rounds)
      ROUNDS="${2:?--rounds requires a number}"
      shift 2
      ;;
    --json)
      OUT_JSON="${2:?--json requires a path}"
      shift 2
      ;;
    --check)
      CHECK=1
      shift
      ;;
    -h|--help)
      echo "Usage:"
      echo "  $0 [--json <path>]"
      echo "  $0 --compare <base-commit> [--rounds N] [--check] [--json <path>]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [ ! -x "$HC_BIN" ]; then
  echo "herdr-core not found at $HC_BIN; install with \`make herdr-core\`" >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d /tmp/nb-XXXX)"
BASE_WORKTREE=""
CHURN_PID=""
ACTIVE_SESSIONS=""
RUN_SEQ=0

cleanup() {
  if [ -n "$CHURN_PID" ]; then
    kill "$CHURN_PID" >/dev/null 2>&1 || true
    wait "$CHURN_PID" >/dev/null 2>&1 || true
  fi
  for pair in $ACTIVE_SESSIONS; do
    sess="${pair%%:*}"
    st="${pair#*:}"
    HC_SESSION="$sess" XDG_STATE_HOME="$st" "$HC_BIN" server stop >/dev/null 2>&1 || true
  done
  if [ -n "$BASE_WORKTREE" ] && [ -d "$BASE_WORKTREE" ]; then
    git -C "$REPO_ROOT" worktree remove --force "$BASE_WORKTREE" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_ROOT" >/dev/null 2>&1 || { sleep 0.1; rm -rf "$TMP_ROOT" >/dev/null 2>&1 || true; }
}
trap cleanup EXIT INT TERM

# Starts a background FSEvents + .git/ churn worker scoped strictly to $1/ws-1 and $1/ws-2.
# It only produces churn while $1/churn.on exists.
start_churn_worker() {
  run_dir="$1"
  (
    i=0
    while [ -d "$run_dir" ]; do
      if [ -f "$run_dir/churn.on" ]; then
        i=$((i + 1))
        for w in ws-1 ws-2; do
          if [ -d "$run_dir/$w" ]; then
            f="$run_dir/$w/.bench_churn_$((i % 8)).tmp"
            printf 'churn %s\n' "$i" > "$f" 2>/dev/null || true
            mv "$f" "$f.moved" 2>/dev/null || true
            rm -f "$f.moved" 2>/dev/null || true
            printf '%s\n' "$i" > "$run_dir/$w/.git/BENCH_CHURN" 2>/dev/null || true
          fi
        done
      else
        sleep 0.02
      fi
    done
  ) &
  CHURN_PID=$!
}

stop_churn_worker() {
  if [ -n "$CHURN_PID" ]; then
    kill "$CHURN_PID" >/dev/null 2>&1 || true
    wait "$CHURN_PID" >/dev/null 2>&1 || true
    CHURN_PID=""
  fi
}

# Prepares an isolated XDG_CONFIG_HOME (and XDG_DATA_HOME if lockfile differs) for a repo tree.
prepare_side() {
  name="$1"
  src_nvim="$2"
  needs_own_data="$3"
  cfg_dir="$TMP_ROOT/cfg-$name"
  mkdir -p "$cfg_dir/nvim"
  if command -v rsync >/dev/null 2>&1; then
    rsync -rlp --checksum --delete "$src_nvim/" "$cfg_dir/nvim/"
  else
    cp -pR "$src_nvim/." "$cfg_dir/nvim/"
  fi

  data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
  if [ "$needs_own_data" = "1" ]; then
    data_dir="$TMP_ROOT/data-$name"
    mkdir -p "$data_dir/nvim"
    if [ -d "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/lazy" ]; then
      cp -a "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/lazy" "$data_dir/nvim/lazy"
    fi
    XDG_CONFIG_HOME="$cfg_dir" XDG_DATA_HOME="$data_dir" XDG_STATE_HOME="$TMP_ROOT/sync-state-$name" \
      nvim --headless "+lua require('luanphan.lazy_sync')('restore')" +qa >/dev/null 2>&1 || true
  fi
  printf '%s|%s\n' "$cfg_dir" "$data_dir"
}

run_one() {
  label="$1"
  cfg_dir="$2"
  data_dir="$3"
  out_file="$4"

  RUN_SEQ=$((RUN_SEQ + 1))
  # Keep run/state/session names short: macOS Unix socket paths are limited to 103 bytes.
  run_dir="$TMP_ROOT/r$RUN_SEQ"
  state_dir="$run_dir/s"
  cache_dir="$run_dir/c"
  session="b$RUN_SEQ"
  mkdir -p "$state_dir" "$cache_dir" "$run_dir/codex" "$run_dir/grok"
  ACTIVE_SESSIONS="$ACTIVE_SESSIONS $session:$state_dir"

  # 1) Measure warm startup (1 compile warmup + 5 timed runs sharing the same isolated cache).
  startup_times="$run_dir/startup.txt"
  : > "$startup_times"
  loaded_plugins="0"
  for n in 0 1 2 3 4 5; do
    st_log="$run_dir/st-$n.log"
    out="$(
      XDG_CONFIG_HOME="$cfg_dir" XDG_DATA_HOME="$data_dir" \
      XDG_STATE_HOME="$state_dir" XDG_CACHE_HOME="$cache_dir" \
      NVIM_GLOBAL_SETTINGS_FILE="$run_dir/global-settings.toml" \
      NVIM_KEYBINDINGS_FILE="$run_dir/keybindings.toml" \
      NVIM_RECENT_PATHS_FILE="$run_dir/recent-paths.json" \
      CODEX_HOME="$run_dir/codex" GROK_HOME="$run_dir/grok" \
      NVIM_CURSOR_LOGIN_FILE="$run_dir/c.json" NVIM_CURSOR_API="http://127.0.0.1:1" \
      NVIM_GROK_AUTH_FILE="$run_dir/g.json" NVIM_GROK_API="http://127.0.0.1:1" NVIM_GROK_USAGE_CMD="" \
      NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost" \
      nvim --headless --startuptime "$st_log" \
        "+lua print('LOADED_PLUGINS=' .. #vim.tbl_filter(function(p) return p._.loaded end, vim.tbl_values(require('lazy.core.config').plugins)))" \
        +qa 2>&1 || true
    )"
    if [ "$n" -gt 0 ]; then
      ms="$(awk '/NVIM STARTED|init\.lua$/ { v = $1 } END { print v+0 }' "$st_log")"
      echo "$ms" >> "$startup_times"
      lp="$(printf '%s\n' "$out" | sed -n 's/^LOADED_PLUGINS=//p' | tail -n 1)"
      if [ -n "$lp" ]; then loaded_plugins="$lp"; fi
    fi
  done

  # 2) Run full interactive scenarios with FSEvents churn worker standing by.
  start_churn_worker "$run_dir"
  bench_raw="$run_dir/bench.json"
  nvim_log="$run_dir/nvim.log"
  if ! NVIM_BENCH_ISOLATED=1 BENCH_ROOT="$run_dir" HC_BIN="$HC_BIN" NVIM_BENCH_OUT="$bench_raw" \
    XDG_CONFIG_HOME="$cfg_dir" XDG_DATA_HOME="$data_dir" \
    XDG_STATE_HOME="$state_dir" XDG_CACHE_HOME="$cache_dir" \
    NVIM_GLOBAL_SETTINGS_FILE="$run_dir/global-settings.toml" \
    NVIM_KEYBINDINGS_FILE="$run_dir/keybindings.toml" \
    NVIM_RECENT_PATHS_FILE="$run_dir/recent-paths.json" \
    LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION="$session" HC_SESSION="$session" \
    CODEX_HOME="$run_dir/codex" GROK_HOME="$run_dir/grok" \
    NVIM_CURSOR_LOGIN_FILE="$run_dir/c.json" NVIM_CURSOR_API="http://127.0.0.1:1" \
    NVIM_GROK_AUTH_FILE="$run_dir/g.json" NVIM_GROK_API="http://127.0.0.1:1" NVIM_GROK_USAGE_CMD="" \
    NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost" \
    nvim --headless "+luafile $BENCH_LUA" "+qa!" >"$nvim_log" 2>&1; then
    echo "Benchmark failed ($label):" >&2
    cat "$nvim_log" >&2
    exit 1
  fi
  if [ ! -s "$bench_raw" ]; then
    echo "Benchmark produced no output ($label):" >&2
    cat "$nvim_log" >&2
    exit 1
  fi

  stop_churn_worker
  HC_SESSION="$session" XDG_STATE_HOME="$state_dir" "$HC_BIN" server stop >/dev/null 2>&1 || true

  # Merge startup stats into the scenario JSON.
  python3 - "$bench_raw" "$startup_times" "$loaded_plugins" "$out_file" <<'PY'
import json, math, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
with open(sys.argv[2]) as f:
    vals = sorted(float(line.strip()) for line in f if line.strip())
def pct(s, p):
    if not s: return 0.0
    return round(s[max(0, min(len(s) - 1, math.ceil(len(s) * p) - 1))], 2)
data["scenarios"]["startup_warm"] = {
    "runs": len(vals),
    "min_ms": round(vals[0], 2) if vals else 0.0,
    "p50_ms": pct(vals, 0.50),
    "p95_ms": pct(vals, 0.95),
    "max_ms": round(vals[-1], 2) if vals else 0.0,
    "sync_spawns": 0,
    "async_spawns": 0,
    "loaded_plugins": int(sys.argv[3] or 0),
}
with open(sys.argv[4], "w") as f:
    json.dump(data, f, indent=2)
PY
}

if [ "$MODE" = "single" ]; then
  spec="$(prepare_side head "$REPO_ROOT/nvim" 0)"
  head_cfg="${spec%|*}"
  head_data="${spec#*|}"
  res_json="$TMP_ROOT/single.json"
  run_one single "$head_cfg" "$head_data" "$res_json"
  if [ -n "$OUT_JSON" ]; then cp "$res_json" "$OUT_JSON"; fi
  python3 - "$res_json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
order = [
    ("startup_warm", "Startup (warm)"),
    ("agents_show_15", "Agents show (15 panes)"),
    ("agents_hide_15", "Agents hide (15 panes)"),
    ("agents_show_15_churn", "Agents show (15 panes + FSEvents churn)"),
    ("workspace_cmd12_closed", "Switch workspace Cmd+1/2 (tree closed)"),
    ("workspace_cmd12_tree_open", "Switch workspace Cmd+1/2 (tree open)"),
    ("workspace_direct_switch", "Switch workspace direct (tree open)"),
    ("git_diff_cold", "Git diff <leader>gd (25 dirty files, cold)"),
    ("git_diff_warm", "Git diff <leader>gd (25 dirty files, warm)"),
    ("nav_jumps_cold_churn", "Jump <C-o> first visit (FSEvents churn)"),
    ("nav_jumps_warm_churn", "Jump <C-o>/<C-i> warm (FSEvents churn)"),
    ("nav_scroll_and_wins_churn", "Scroll & split nav (FSEvents churn)"),
    ("pane_state_list_250", "Saved sessions list (250 files, warm)"),
    ("agents_raise_hidden_250", "Agents bar:raise hidden (250 saved)"),
]
print("| Scenario | p50 | p95 | max | Sync spawns | Async spawns |")
print("| --- | ---: | ---: | ---: | ---: | ---: |")
for key, label in order:
    s = d["scenarios"].get(key)
    if not s: continue
    extra = f" ({s['loaded_plugins']} plugins)" if "loaded_plugins" in s else ""
    print(f"| {label}{extra} | {s['p50_ms']:.2f} ms | {s['p95_ms']:.2f} ms | {s['max_ms']:.2f} ms | {s['sync_spawns']} | {s['async_spawns']} |")
w = d.get("watchers", {})
print(f"\nActive `uv.fs_event` watchers: after tree open = **{w.get('after_tree_open', 0)}**, during nav + churn = **{w.get('during_nav_churn', 0)}**")
PY
  exit 0
fi

# Compare mode: checkout BASE_REF into a temporary worktree and run interleaved A/B rounds.
BASE_SHA="$(git -C "$REPO_ROOT" rev-parse --short "$BASE_REF")"
HEAD_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
BASE_WORKTREE="$TMP_ROOT/base-wt"
git -C "$REPO_ROOT" worktree add --detach --quiet "$BASE_WORKTREE" "$BASE_REF"

lock_diff=0
if ! cmp -s "$BASE_WORKTREE/nvim/lazy-lock.json" "$REPO_ROOT/nvim/lazy-lock.json" 2>/dev/null; then
  lock_diff=1
fi

base_spec="$(prepare_side base "$BASE_WORKTREE/nvim" "$lock_diff")"
head_spec="$(prepare_side head "$REPO_ROOT/nvim" "$lock_diff")"
base_cfg="${base_spec%|*}"
base_data="${base_spec#*|}"
head_cfg="${head_spec%|*}"
head_data="${head_spec#*|}"

base_files=""
head_files=""
r=1
while [ "$r" -le "$ROUNDS" ]; do
  bf="$TMP_ROOT/base-$r.json"
  hf="$TMP_ROOT/head-$r.json"
  run_one "base-$r" "$base_cfg" "$base_data" "$bf"
  run_one "head-$r" "$head_cfg" "$head_data" "$hf"
  base_files="$base_files $bf"
  head_files="$head_files $hf"
  r=$((r + 1))
done

report_md="$TMP_ROOT/report.md"
python3 - "$BASE_SHA" "$HEAD_SHA" "$CHECK" "$MAX_REGRESSION_PCT" "$MIN_REGRESSION_MS" "$OUT_JSON" "$report_md" -- $base_files :: $head_files <<'PY'
import json, statistics, sys

base_sha, head_sha = sys.argv[1], sys.argv[2]
check = sys.argv[3] == "1"
max_pct = float(sys.argv[4])
min_ms = float(sys.argv[5])
out_json = sys.argv[6]
report_md = sys.argv[7]
rest = sys.argv[9:]
sep = rest.index("::")
base_paths, head_paths = rest[:sep], rest[sep + 1:]

def load_agg(paths):
    runs = [json.load(open(p)) for p in paths]
    agg = {"scenarios": {}, "watchers": {}}
    keys = set()
    for r in runs:
        keys.update(r["scenarios"].keys())
    for k in keys:
        vals = [r["scenarios"][k] for r in runs if k in r["scenarios"]]
        entry = {
            "p50_ms": round(statistics.median(v["p50_ms"] for v in vals), 2),
            "p95_ms": round(statistics.median(v["p95_ms"] for v in vals), 2),
            "max_ms": round(statistics.median(v["max_ms"] for v in vals), 2),
            "sync_spawns": int(statistics.median(v["sync_spawns"] for v in vals)),
            "async_spawns": int(statistics.median(v["async_spawns"] for v in vals)),
        }
        if "loaded_plugins" in vals[0]:
            entry["loaded_plugins"] = int(statistics.median(v["loaded_plugins"] for v in vals))
        agg["scenarios"][k] = entry
    for wk in ("after_tree_open", "during_nav_churn"):
        agg["watchers"][wk] = int(statistics.median(r.get("watchers", {}).get(wk, 0) for r in runs))
    return agg

base = load_agg(base_paths)
head = load_agg(head_paths)

if out_json:
    with open(out_json, "w") as f:
        json.dump({"base_sha": base_sha, "head_sha": head_sha, "rounds": len(base_paths), "base": base, "head": head}, f, indent=2)

order = [
    ("startup_warm", "Startup (warm)"),
    ("agents_show_15", "Agents show (15 panes)"),
    ("agents_hide_15", "Agents hide (15 panes)"),
    ("agents_show_15_churn", "Agents show (15 panes + churn)"),
    ("workspace_cmd12_closed", "Switch workspace Cmd+1/2 (tree closed)"),
    ("workspace_cmd12_tree_open", "Switch workspace Cmd+1/2 (tree open)"),
    ("workspace_direct_switch", "Switch workspace direct (tree open)"),
    ("git_diff_cold", "Git diff <leader>gd (25 files, cold)"),
    ("git_diff_warm", "Git diff <leader>gd (25 files, warm)"),
    ("nav_jumps_cold_churn", "Jump <C-o> first visit (churn)"),
    ("nav_jumps_warm_churn", "Jump <C-o>/<C-i> warm (churn)"),
    ("nav_scroll_and_wins_churn", "Scroll & split nav (churn)"),
    ("pane_state_list_250", "Saved sessions list (250 files, warm)"),
    ("agents_raise_hidden_250", "Agents bar:raise hidden (250 saved)"),
]

lines = [
    f"### Neovim Performance Benchmark: `{base_sha}` (base) vs `{head_sha}` (head) — {len(base_paths)} interleaved round(s)",
    "",
    f"| Scenario | Base `{base_sha}` p50 | Head `{head_sha}` p50 | Delta | Sync spawns (base → head) |",
    "| --- | ---: | ---: | ---: | ---: |",
]

failures = []
for key, label in order:
    b, h = base["scenarios"].get(key), head["scenarios"].get(key)
    if not b or not h:
        continue
    diff = h["p50_ms"] - b["p50_ms"]
    pct = (diff / b["p50_ms"] * 100.0) if b["p50_ms"] > 0 else 0.0
    sign = "+" if diff >= 0 else ""
    delta_str = f"{sign}{diff:.2f} ms ({sign}{pct:.1f}%)"
    lines.append(
        f"| {label} | {b['p50_ms']:.2f} ms | {h['p50_ms']:.2f} ms | {delta_str} | {b['sync_spawns']} → {h['sync_spawns']} |"
    )
    if h["sync_spawns"] > b["sync_spawns"]:
        failures.append(f"{label}: sync spawns regressed ({b['sync_spawns']} → {h['sync_spawns']})")
    if diff > min_ms and pct > max_pct:
        failures.append(f"{label}: p50 regressed {b['p50_ms']:.2f} ms → {h['p50_ms']:.2f} ms (+{pct:.1f}%)")

bw, hw = base["watchers"], head["watchers"]
lines.append("")
lines.append(
    f"Active `uv.fs_event` watchers — tree open: `{bw['after_tree_open']} → {hw['after_tree_open']}`, "
    f"nav + churn: `{bw['during_nav_churn']} → {hw['during_nav_churn']}`"
)
if hw["after_tree_open"] > bw["after_tree_open"]:
    failures.append(f"fs_event watchers after tree open regressed ({bw['after_tree_open']} → {hw['after_tree_open']})")
if hw["during_nav_churn"] > bw["during_nav_churn"]:
    failures.append(f"fs_event watchers during nav + churn regressed ({bw['during_nav_churn']} → {hw['during_nav_churn']})")

if failures:
    lines.append("")
    lines.append("Regressions detected:")
    for item in failures:
        lines.append(f"- {item}")

report = "\n".join(lines) + "\n"
with open(report_md, "w") as f:
    f.write(report)
print(report, end="")

if check and failures:
    sys.exit(1)
PY

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "$report_md" >> "$GITHUB_STEP_SUMMARY"
fi
