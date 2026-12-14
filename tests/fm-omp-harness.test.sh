#!/usr/bin/env bash
# tests/fm-omp-harness.test.sh - the portable regression for the omp (Oh My Pi)
# adapter: detection, session-lock identity, tmux liveness classification, the
# spawn launch line and worker posture overlay, pre-launch model validation, the
# per-task busy-state extension, the extension supervision model and ownership
# proof, and the two tracked primary extensions driven over a fake omp API.
#
# omp's identity, launch, and lifecycle checks are HARNESS-DEPENDENT: their
# verdicts come from what the vendor emits (a process name, a settings schema,
# an extension event). This suite pins the LOGIC with real processes, a fake
# omp binary, and a plain Node host, so CI enforces it with no omp installed;
# FM_OMP_LIVE_E2E=1 tests/fm-omp-primary-live-e2e.test.sh is the live guard that
# catches vendor drift against a real omp. Neither replaces the other.
#
# The load-bearing contracts:
#   1. omp publishes no marker; the anchored process name `omp` is the ancestry
#      evidence, and ompd/comp never identify.
#   2. FM_OMP_HARNESS=omp is a precedence override that needs a real omp
#      ancestor: it beats an inherited CLAUDECODE under omp and is inert when it
#      leaks into a worker whose ancestry holds no omp.
#   3. Every omp launch clears foreign markers, carries the tracked posture
#      overlay, --auto-approve, --cwd, and (for a crewmate) one -e pointing at
#      state/<id>.omp-ext.ts; a secondmate launch names that same busy -e and
#      nothing else, leaving its primary extensions to auto-discovery.
#   4. A <provider>/<id> model is validated only when `omp models --json` lists
#      that provider; an unlisted provider passes through with a notice.
#   5. Busy state: agent_start is busy, agent_end with willContinue stays busy,
#      a plain agent_end is idle, turn_end is a notification only.
#   6. The turn-end guard extension compels one continuation on exit 2 and
#      stands down when the payload already carries stop_hook_active.
#   7. The watch extension arms through fm_watch_arm_omp and delivers an
#      actionable close as one follow-up.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$ROOT/bin/fm-session-lock-lib.sh"

HARNESS="$ROOT/bin/fm-harness.sh"
TMP_ROOT=$(fm_test_tmproot fm-omp-harness)
fm_git_identity fmtest fmtest@example.invalid
export NODE_NO_WARNINGS=1

# A process whose kernel-recorded identity is the bare name `omp`: a SYMLINK to
# the system shell, never a copy (a copied platform binary fails macOS code
# signing). macOS reports the symlink name through `ps -o comm=`, which is the
# exact signal under test. Every `-c` body below ends in a no-op so bash does
# not exec-optimize the single command away and replace the named process.
# The `claude` shell gives a no-omp case its own nearest harness ancestor, so
# the verdict never depends on the harness that runs this suite.
make_named_shells() {  # <dir> -> echoes <bindir>
  local dir=$1 name
  mkdir -p "$dir"
  for name in omp ompd comp claude; do
    ln -sf /bin/bash "$dir/$name"
  done
  printf '%s' "$dir"
}

# --- 1. Detection --------------------------------------------------------------

test_detection_anchored_name_and_marker_precedence() {
  local bin blind_bin out
  bin=$(make_named_shells "$TMP_ROOT/named")
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    "$bin/omp" -c '"$1"; :' _ "$HARNESS")
  [ "$out" = omp ] || fail "a process named omp must detect as omp, got '$out'"
  for decoy in ompd comp; do
    # shellcheck disable=SC2016 # the quoted body expands inside the named shell
    out=$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
      "$bin/$decoy" -c '"$1"; :' _ "$HARNESS")
    [ "$out" != omp ] || fail "'$decoy' merely contains omp and must not detect as omp"
  done
  # The marker beats an inherited CLAUDECODE only under a real omp ancestor.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS CLAUDECODE=1 FM_OMP_HARNESS=omp \
    "$bin/omp" -c '"$1"; :' _ "$HARNESS")
  [ "$out" = omp ] || fail "FM_OMP_HARNESS under an omp ancestor must outrank an inherited CLAUDECODE, got '$out'"
  # ...and is inert when it leaks into a worker with no omp ancestor.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS CLAUDECODE=1 FM_OMP_HARNESS=omp \
    "$bin/claude" -c '"$1"; :' _ "$HARNESS")
  [ "$out" = claude ] || fail "a leaked FM_OMP_HARNESS without an omp ancestor must not relabel a claude worker, got '$out'"
  # Hide ancestry so a named parent cannot mask an incorrectly trusted marker.
  # With no ancestry to outrank them, the gemini and rovo markers that
  # harness_marker checks before CLAUDECODE must be cleared too, so an
  # inherited one cannot decide this case.
  blind_bin=$(fm_fakebin "$TMP_ROOT/blind-ancestry")
  fm_fake_blind_ancestry "$blind_bin"
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    -u GEMINI_CLI -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI \
    PATH="$blind_bin:$PATH" CLAUDECODE=1 FM_OMP_HARNESS=omp "$HARNESS")
  [ "$out" = claude ] || fail "a leaked FM_OMP_HARNESS with ancestry hidden must not override CLAUDECODE, got '$out'"
  pass "fm-harness: omp detects by its anchored name; the marker is a precedence override that needs real omp ancestry"
}

test_lock_identity_and_liveness_classification() {
  fm_harness_process_matches omp '' || fail "session-lock identity must accept the exact omp name"
  fm_harness_process_matches /usr/local/bin/omp 'omp --cwd /x' || fail "session-lock identity must accept an omp path"
  ! fm_harness_process_matches ompd '' || fail "session-lock identity must not accept ompd"
  ! fm_harness_process_matches comp '' || fail "session-lock identity must not accept comp"
  # shellcheck source=bin/fm-backend.sh
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source tmux || fail "fm_backend_source tmux failed"
  [ "$(fm_agent_process_classify_name omp)" = agent ] || fail "tmux liveness must classify omp as an agent"
  [ "$(fm_agent_process_classify_name /opt/omp/bin/omp)" = agent ] || fail "tmux liveness must classify an omp path as an agent"
  [ "$(fm_agent_process_classify_name ompd)" != agent ] || fail "tmux liveness must not classify ompd as an agent"
  [ "$(fm_agent_process_classify_name comp)" != agent ] || fail "tmux liveness must not classify comp as an agent"
  pass "session lock and tmux liveness: omp is anchored, decoys stay out"
}

# The bun global package install: `~/.bun/bin/omp` is a `#!/usr/bin/env bun`
# script, so the process is named `bun` and only the argument right after bun
# says omp. Shells named `bun` run script files laid out like that install.
make_bun_shapes() {  # <dir> -> echoes <dir>
  local dir=$1 script
  mkdir -p "$dir/bin" "$dir/scripts/Agent Tools/bin"
  ln -sf /bin/bash "$dir/bin/bun"
  ln -sf /bin/bash "$dir/bin/claude"
  for script in omp ompd comp prompt.sh "Agent Tools/bin/omp" "Agent Tools/bin/ompd"; do
    # shellcheck disable=SC2016 # the body expands inside the script that runs it
    printf '%s\n' 'printf "%s\n" "$$" > "$1"; shift; "$@"; :' > "$dir/scripts/$script"
  done
  printf '%s' "$dir"
}

# Runs <claude shell> -> <bun shell running a script> -> probe, and records what
# the probe saw. The claude shell is the nearest other harness, so a shape that
# is not omp resolves there instead of walking into the harness running this suite.
run_bun_shape() {  # <dir> <name> <script>: the script path is $dir/scripts/<script>
  local dir=$1 name=$2 script=$3 home
  home="$dir/home-$name"
  mkdir -p "$home/state"
  git init -q "$home"
  git -C "$home" commit -q --allow-empty -m init
  : > "$home/AGENTS.md"
  cat > "$dir/probe-$name.sh" <<SH
printf '%s\n' "\$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \\
  '$HARNESS')" > '$home/harness.out'
env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID FM_HOME='$home' '$ROOT/bin/fm-lock.sh' > '$home/lock.out' 2>&1
printf '%s\n' "\$?" > '$home/lock.rc'
SH
  # shellcheck disable=SC2016 # the quoted body expands inside the claude shell
  env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    "$dir/bin/claude" -c 'printf "%s\n" "$$" > "$1"; shift; "$@"; :' _ "$home/claude.pid" \
    "$dir/bin/bun" "$dir/scripts/$script" "$home/shape.pid" bash "$dir/probe-$name.sh"
  printf '%s' "$home"
}

test_bun_package_omp_is_identified_and_owns_the_lock() {
  local dir home shape
  dir=$(make_bun_shapes "$TMP_ROOT/bun-shapes")
  for shape in omp "Agent Tools/bin/omp"; do
    home=$(run_bun_shape "$dir" "pos-${shape//[\/ ]/_}" "$shape")
    [ "$(cat "$home/harness.out")" = omp ] || fail "bun running $shape must detect as omp, got '$(cat "$home/harness.out")'"
    [ "$(cat "$home/lock.rc")" = 0 ] || fail "bun running $shape must let the session lock be acquired: $(cat "$home/lock.out")"
    [ "$(sed -n 1p "$home/state/.lock")" = "$(cat "$home/shape.pid")" ] \
      || fail "the lock for bun running $shape must name the bun-run omp process, got '$(sed -n 1p "$home/state/.lock")'"
  done
  for shape in ompd comp prompt.sh "Agent Tools/bin/ompd"; do
    home=$(run_bun_shape "$dir" "neg-${shape//[\/ ]/_}" "$shape")
    [ "$(cat "$home/harness.out")" = claude ] || fail "bun running $shape must not detect as omp, got '$(cat "$home/harness.out")'"
    [ "$(sed -n 1p "$home/state/.lock")" = "$(cat "$home/claude.pid")" ] \
      || fail "the lock for bun running $shape must not name the bun process"
  done
  pass "fm-harness and fm-lock: a bun-run omp script owns the session; ompd, comp, and other scripts do not"
}

test_bun_package_omp_identity_unit_shapes() {
  fm_omp_process_matches bun 'bun /home/u/.bun/bin/omp' || fail "bun omp launcher must match"
  fm_omp_process_matches /opt/homebrew/bin/bun '/opt/homebrew/bin/bun /x/omp --cwd /y' || fail "omp then arguments must match"
  ! fm_omp_process_matches bun 'bun /x/ompd' || fail "ompd must not match"
  ! fm_omp_process_matches bun 'bun /x/comp' || fail "comp must not match"
  ! fm_omp_process_matches bun 'bun /x/script.js omp' || fail "a later omp argument must not match"
  local spaced="$TMP_ROOT/spaced omp/bin"
  mkdir -p "$spaced"
  : > "$spaced/omp"
  : > "$spaced/ompd"
  fm_omp_process_matches bun "bun $spaced/omp" || fail "a script path with spaces must match"
  fm_omp_process_matches bun "bun $spaced/omp --cwd /y" || fail "a spaced path then arguments must match"
  ! fm_omp_process_matches bun "bun $spaced/ompd" || fail "a spaced ompd path must not match"
  : > "$TMP_ROOT/other.js"
  ! fm_omp_process_matches bun "bun $TMP_ROOT/other.js $spaced/omp" || fail "an existing script followed by a spaced omp argument must not match"
  ! fm_omp_process_matches bun 'bun' || fail "bare bun must not match"
  ! fm_omp_process_matches node 'node /x/omp' || fail "only bun may run the omp script"
  pass "fm_omp_process_matches: the bun shape is anchored on the argument right after bun"
}

# --- 2. Launch ---------------------------------------------------------------

# A fake omp that answers `models --json` with a two-provider catalog and exits
# 0 for everything else (the launch itself is only recorded by the fake tmux).
make_fake_omp() {  # <fakebin>
  # A leading --profile <name> selects that profile's catalog, which also lists
  # one model of its own, so a catalog check read under the wrong profile shows.
  cat > "$1/omp" <<'SH'
#!/usr/bin/env bash
profile=
if [ "${1:-}" = --profile ]; then profile=$2; shift 2; fi
case "$1" in
  models)
    if [ -n "$profile" ]; then
      printf '%s\n' '{"models":[{"provider":"openai-codex","id":"gpt-6-astra","selector":"openai-codex/gpt-6-astra"},{"provider":"openai-codex","id":"gpt-6-'"$profile"'","selector":"openai-codex/gpt-6-'"$profile"'"}]}'
    else
      printf '%s\n' '{"models":[{"provider":"openai-codex","id":"gpt-6-astra","selector":"openai-codex/gpt-6-astra"},{"provider":"ollama","id":"qwen3:8b","selector":"ollama/qwen3:8b"}]}'
    fi
    ;;
esac
exit 0
SH
  chmod +x "$1/omp"
}

make_spawn_case() {  # <name> <harness> <id>
  local name=$1 harness=$2 id=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake" claude)
  make_fake_omp "$fakebin"
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  : > "$case_dir/launch.log"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$case_dir/launch.log"
}

read_case_record() {
  # shellcheck disable=SC2034 # CASE_DIR is part of the shared record shape
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

run_scout_spawn() {  # <home> <wt> <fakebin> <launch-log> <spawn-args...>
  local home=$1 wt=$2 fakebin=$3 launchlog=$4
  shift 4
  FM_FAKE_LAUNCH_LOG="$launchlog" fm_test_run_spawn "$home" "$wt" "$fakebin" "$@" --scout
}

test_spawn_launch_line_and_worker_wiring() {
  local rec id=omp-launch-q1 out status launch state
  rec=$(make_spawn_case launch omp "$id")
  read_case_record "$rec"
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model openai-codex/gpt-6-astra --effort medium)
  status=$?
  expect_code 0 "$status" "omp scout spawn should succeed: $out"
  assert_contains "$out" "spawned $id harness=omp" "spawn did not report the omp harness"
  state="$HOME_DIR/state"
  assert_grep "harness=omp" "$state/$id.meta" "meta missing harness=omp"
  assert_grep "model=openai-codex/gpt-6-astra" "$state/$id.meta" "meta missing the pinned model"
  assert_grep "effort=medium" "$state/$id.meta" "meta missing the pinned effort"
  assert_present "$state/$id.omp-ext.ts" "omp spawn did not write the per-task extension"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u GEMINI_CLI -u CURSOR_AGENT -u CURSOR_INVOKED_AS FM_OMP_HARNESS=omp OMP_SKIP_SETUP=1 '$FAKEBIN_DIR/omp'" \
    "omp launch did not clear foreign markers and establish its own at the launch boundary"
  assert_contains "$launch" "--config '$ROOT/.omp/fm-worker-overlay.yml' --auto-approve --cwd '$WT_DIR'" \
    "omp launch did not carry the tracked posture overlay, --auto-approve, and the pinned working directory"
  assert_contains "$launch" "--model 'openai-codex/gpt-6-astra' --thinking 'medium' -e '$state/$id.omp-ext.ts'" \
    "omp launch did not pass the model, thinking level, and the state-resident worker extension"
  assert_contains "$launch" "encode launch-brief < '$HOME_DIR/data/$id/launch-brief.md'" "omp launch lost the canonical typed launch-brief envelope"
  case "$launch" in
    *"-e '$state/$id.omp-ext.ts' \"\$("*) ;;
    *) fail "omp launch must keep exactly one positional brief after the extension flag: $launch" ;;
  esac
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy fm-spawn" ] \
    || fail "omp spawn must seed the busy-state contract"
  pass "fm-spawn: the omp launch line clears markers, pins posture, and wires the state-resident extension"
}

test_spawn_model_validation_scoped_to_listed_providers() {
  local rec id out status
  rec=$(make_spawn_case model-refused omp omp-model-refused-q2)
  read_case_record "$rec"
  id=omp-model-refused-q2
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model openai-codex/gpt-nope)
  status=$?
  expect_code 1 "$status" "a model absent from a listed provider must refuse"
  assert_contains "$out" "is not listed by 'omp models --json' although provider 'openai-codex' is" "refusal did not name the listing evidence"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn must publish no record"

  rec=$(make_spawn_case model-bridge omp omp-model-bridge-q3)
  read_case_record "$rec"
  id=omp-model-bridge-q3
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model claude-bridge/claude-opus-4-8)
  status=$?
  expect_code 0 "$status" "an extension-registered provider must pass through: $out"
  assert_contains "$out" "notice: omp provider 'claude-bridge' is not in 'omp models --json'" "pass-through did not state its reason"
  assert_contains "$(cat "$LAUNCH_LOG")" "--model 'claude-bridge/claude-opus-4-8'" "pass-through model did not reach the launch line"

  rec=$(make_spawn_case model-fuzzy omp omp-model-fuzzy-q4)
  read_case_record "$rec"
  id=omp-model-fuzzy-q4
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp --model astra)
  status=$?
  expect_code 0 "$status" "a bare fuzzy pattern is omp's own matcher's job: $out"
  pass "fm-spawn: omp model validation is scoped to providers the listing can prove"
}

test_secondmate_launch_relies_on_discovery() {
  # A seeded secondmate home, launched for real through fm-spawn on omp: the
  # launch must carry the posture overlay and pin --cwd to the home. Its only
  # -e is the state-resident busy extension: omp auto-discovers the home's
  # tracked .omp/extensions, and a file named both ways loads twice.
  local world home fakebin launchlog out status launch
  world="$TMP_ROOT/secondmate"
  home="$world/sm"
  mkdir -p "$world/home/state" "$world/home/data" "$world/home/config" "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'sm\n' > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$home/.gitignore"
  git -C "$home" init -q -b main
  fakebin=$(make_spawn_fakebin "$world/fake" claude)
  make_fake_omp "$fakebin"
  launchlog="$world/launch.log"
  : > "$launchlog"
  # FM_BACKEND=tmux pins the fake tmux even where the developer shell carries a
  # live Herdr environment; without it auto-detection would spawn a real pane.
  out=$(PATH="$fakebin:$PATH" TMUX='fake,1,0' FM_BACKEND=tmux CLAUDECODE=1 \
    FM_ROOT_OVERRIDE='' FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$launchlog" \
    "$ROOT/bin/fm-spawn.sh" sm "$home" omp --secondmate 2>&1)
  status=$?
  expect_code 0 "$status" "omp secondmate spawn should succeed: $out"
  assert_grep "harness=omp" "$world/home/state/sm.meta" "secondmate meta missing harness=omp"
  launch=$(cat "$launchlog")
  [ "$(printf '%s\n' "$launch" | grep -o ' -e ' | wc -l | tr -d ' ')" = 1 ] \
    || fail "an omp secondmate launch must name exactly one -e: omp auto-discovers .omp/extensions and a file named both ways loads twice: $launch"
  assert_contains "$launch" "-e '$world/home/state/sm.omp-ext.ts'" "an omp secondmate launch must load the parent-home busy extension: $launch"
  assert_contains "$launch" "--config '$ROOT/.omp/fm-worker-overlay.yml' --auto-approve --cwd '$home'" "secondmate launch lost the posture overlay or the pinned home directory: $launch"
  assert_contains "$launch" "FM_OMP_HARNESS=omp OMP_SKIP_SETUP=1 '$fakebin/omp'" "secondmate launch lost the omp marker or executable"
  assert_contains "$launch" "FM_SUPERVISION_MODEL=extension" "an omp secondmate must run the extension supervision model"
  assert_present "$world/home/state/sm.omp-ext.ts" "a secondmate must receive the per-task busy extension"
  pass "fm-spawn: a real omp secondmate launch loads only the busy -e and auto-discovers its primary extensions"
}

test_secondmate_config_pinned_model_is_validated() {
  # The same seeded secondmate home, but the harness and model come from the
  # primary's config/secondmate-harness rather than the command line: the
  # durable pin lands on MODEL after the harness case arm, so an unlisted id
  # under a listed provider must still be refused before endpoint creation.
  local world home fakebin launchlog out status
  world="$TMP_ROOT/secondmate-config-model"
  home="$world/sm"
  mkdir -p "$world/home/state" "$world/home/data" "$world/home/config" "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'sm\n' > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$home/.gitignore"
  git -C "$home" init -q -b main
  printf 'omp openai-codex/gpt-nope\n' > "$world/home/config/secondmate-harness"
  fakebin=$(make_spawn_fakebin "$world/fake" claude)
  make_fake_omp "$fakebin"
  launchlog="$world/launch.log"
  : > "$launchlog"
  out=$(PATH="$fakebin:$PATH" TMUX='fake,1,0' FM_BACKEND=tmux CLAUDECODE=1 \
    FM_ROOT_OVERRIDE='' FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$launchlog" \
    "$ROOT/bin/fm-spawn.sh" sm "$home" --secondmate 2>&1)
  status=$?
  expect_code 1 "$status" "a config-pinned unlisted omp model must refuse the secondmate spawn: $out"
  assert_contains "$out" "omp model 'openai-codex/gpt-nope' is not listed by 'omp models --json' although provider 'openai-codex' is" \
    "the refusal did not name the config-pinned model under its listed provider: $out"
  assert_absent "$world/home/state/sm.meta" "a refused secondmate spawn must publish no sm.meta"
  [ ! -s "$launchlog" ] || fail "a refused secondmate spawn must record no launch: $(cat "$launchlog")"
  pass "fm-spawn: the config/secondmate-harness model pin is validated against the omp catalog before launch"
}

make_omp_secondmate_world() {  # <name> -> echoes <world>; seeded home at <world>/sm, fakebin at <world>/fake/fakebin
  local world=$TMP_ROOT/$1 home fakebin
  home="$world/sm"
  mkdir -p "$world/home/state" "$world/home/data" "$world/home/config" "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'sm\n' > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$home/.gitignore"
  git -C "$home" init -q -b main
  fakebin=$(make_spawn_fakebin "$world/fake" claude)
  make_fake_omp "$fakebin"
  : > "$world/launch.log"
  printf '%s\n' "$world"
}

run_omp_secondmate_spawn() {  # <world> <spawn-args...>
  local world=$1
  shift
  # FM_BACKEND=tmux pins the fake tmux, as in the discovery case above.
  PATH="$world/fake/fakebin:$PATH" TMUX='fake,1,0' FM_BACKEND=tmux CLAUDECODE=1 \
    FM_ROOT_OVERRIDE='' FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$world/launch.log" \
    "$ROOT/bin/fm-spawn.sh" sm "$world/sm" "$@" 2>&1
}

test_secondmate_omp_profile_pin() {
  # A pinned local omp secondmate launches under its own omp profile: the flag
  # follows the executable, the catalog check reads that profile (the model
  # below is listed only there), and the record and spawned line carry it.
  local world fakebin out status launch
  world=$(make_omp_secondmate_world secondmate-omp-profile)
  fakebin="$world/fake/fakebin"
  mkdir -p "$world/home/config/secondmate-accounts/sm"
  printf 'speak4\n' > "$world/home/config/secondmate-accounts/sm/omp-profile"
  out=$(run_omp_secondmate_spawn "$world" omp --secondmate --model openai-codex/gpt-6-speak4)
  status=$?
  expect_code 0 "$status" "a pinned omp secondmate spawn should succeed under its profile's catalog: $out"
  launch=$(cat "$world/launch.log")
  assert_contains "$launch" "OMP_SKIP_SETUP=1 '$fakebin/omp' --profile 'speak4' --config '$ROOT/.omp/fm-worker-overlay.yml' --auto-approve --cwd '$world/sm'" \
    "a pinned omp secondmate launch must carry --profile right after the executable: $launch"
  [ "$(printf '%s\n' "$launch" | grep -o -- '--profile' | wc -l | tr -d ' ')" = 1 ] \
    || fail "a pinned omp secondmate launch must name --profile exactly once: $launch"
  assert_grep 'omp_profile=speak4' "$world/home/state/sm.meta" "the task record must carry the omp profile pin"
  assert_contains "$out" " omp_profile=speak4" "the spawned line must report the omp profile pin: $out"
  pass "fm-spawn: a pinned local omp secondmate launches with --profile and validates its model under that profile"
}

test_secondmate_omp_profile_absent_or_foreign_adds_nothing() {
  # No pin for this mate - none at all, then only another mate's - adds no flag
  # and no record field, and the default catalog stays the one consulted.
  local world out status launch variant
  for variant in absent foreign; do
    world=$(make_omp_secondmate_world "secondmate-omp-profile-$variant")
    if [ "$variant" = foreign ]; then
      mkdir -p "$world/home/config/secondmate-accounts/other"
      printf 'speak4\n' > "$world/home/config/secondmate-accounts/other/omp-profile"
    fi
    out=$(run_omp_secondmate_spawn "$world" omp --secondmate)
    status=$?
    expect_code 0 "$status" "an unpinned ($variant) omp secondmate spawn should succeed: $out"
    launch=$(cat "$world/launch.log")
    [ -n "$launch" ] || fail "the $variant case recorded no launch, so its absence assertions would be vacuous"
    assert_not_contains "$launch" "--profile" "an unpinned ($variant) omp secondmate launch must carry no --profile: $launch"
    assert_contains "$launch" "OMP_SKIP_SETUP=1 '$world/fake/fakebin/omp' --config" "an unpinned ($variant) launch must keep the executable directly before --config: $launch"
    if grep -q '^omp_profile=' "$world/home/state/sm.meta"; then
      fail "an unpinned ($variant) omp secondmate must record no omp_profile: $(cat "$world/home/state/sm.meta")"
    fi
    assert_not_contains "$out" "omp_profile=" "an unpinned ($variant) spawned line must report no omp profile: $out"
  done
  pass "fm-spawn: an absent pin, or only another secondmate's pin, leaves the omp launch unchanged"
}

test_secondmate_omp_profile_malformed_refuses() {
  # A malformed pin, including a name omp rejects as a Windows reserved device
  # name, refuses before any record or launch, naming the file.
  local world out status pin n=0
  for pin in 'Speak4; rm -rf /' aux nul.x com7; do
    n=$((n + 1))
    world=$(make_omp_secondmate_world "secondmate-omp-profile-bad-$n")
    mkdir -p "$world/home/config/secondmate-accounts/sm"
    printf '%s\n' "$pin" > "$world/home/config/secondmate-accounts/sm/omp-profile"
    out=$(run_omp_secondmate_spawn "$world" omp --secondmate)
    status=$?
    expect_code 1 "$status" "a malformed omp profile pin ($pin) must refuse the spawn: $out"
    assert_contains "$out" "$world/home/config/secondmate-accounts/sm/omp-profile must hold one omp profile name" \
      "the refusal must name the malformed pin file ($pin): $out"
    assert_absent "$world/home/state/sm.meta" "a refused spawn ($pin) must publish no sm.meta"
    [ ! -s "$world/launch.log" ] || fail "a refused spawn ($pin) must record no launch: $(cat "$world/launch.log")"
  done
  pass "fm-spawn: a malformed or reserved omp profile pin refuses before any record or launch"
}

# --- 3. Busy state -------------------------------------------------------------

drive_omp_ext() {  # <ext-path> <mode>
  EXT_PATH="$1" MODE="$2" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.EXT_PATH).href);
const handlers = {};
mod.default({ on: (name, fn) => { handlers[name] = fn; } });
// ctx.isIdle() reads false at a natural TUI agent_end on omp; the extension
// must go idle on a plain agent_end regardless of it.
const ctx = { isIdle: () => false };
switch (process.env.MODE) {
  case "handlers": console.log(Object.keys(handlers).sort().join(" ")); break;
  case "agent-start": await handlers["agent_start"]({ type: "agent_start" }, ctx); break;
  case "end-continuing": await handlers["agent_end"]({ type: "agent_end", willContinue: true }, ctx); break;
  case "end-final": await handlers["agent_end"]({ type: "agent_end" }, ctx); break;
  case "turn-end": await handlers["turn_end"]({ type: "turn_end", turnIndex: 0 }, ctx); break;
  default: throw new Error("unknown mode " + process.env.MODE);
}
if (process.env.MODE === "turn-end") {
  await new Promise((resolve) => setTimeout(resolve, 200));
}
EOF
}

test_busy_extension_lifecycle() {
  local rec id=omp-busy-q5 out state ext
  rec=$(make_spawn_case busy omp "$id")
  read_case_record "$rec"
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness omp)
  expect_code 0 $? "omp spawn should succeed: $out"
  state="$HOME_DIR/state"
  ext="$state/$id.omp-ext.ts"
  assert_present "$ext" "omp spawn did not write the per-task extension"
  out=$(drive_omp_ext "$ext" handlers) || fail "handler listing failed: $out"
  case " $out " in
    *" agent_settled "*) fail "the omp extension must not listen for agent_settled (omp has no such event)" ;;
  esac
  for handler in agent_start agent_end turn_end; do
    case " $out " in
      *" $handler "*) ;;
      *) fail "the omp extension must register $handler, got '$out'" ;;
    esac
  done

  rm -f "$state/$id.turn-ended"
  out=$(drive_omp_ext "$ext" turn-end) || fail "turn_end drive failed: $out"
  [ -f "$state/$id.turn-ended" ] || fail "turn_end no longer touches the notification marker"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy fm-spawn" ] || fail "turn_end must stay a notification, not a state edge"

  out=$(drive_omp_ext "$ext" agent-start) || fail "agent_start drive failed: $out"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy omp-ext" ] || fail "agent_start must classify 'busy omp-ext'"

  out=$(drive_omp_ext "$ext" end-continuing) || fail "continuing agent_end drive failed: $out"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "busy omp-ext" ] || fail "agent_end with willContinue must stay busy (a session_stop continuation is coming)"

  out=$(drive_omp_ext "$ext" end-final) || fail "final agent_end drive failed: $out"
  [ "$(fm_busy_classify tmux fake:w omp "$id" "$state")" = "idle omp-ext" ] || fail "a plain agent_end must classify 'idle omp-ext'"

  # A record from another harness's writer is never trusted for omp.
  fm_busy_source_trusted omp pi-ext && fail "omp must not trust the Pi extension's records"
  fm_busy_source_trusted omp omp-ext || fail "omp must trust its own extension's records"
  pass "omp extension: agent_start busy, willContinue stays busy, plain agent_end idle, turn_end a notification"
}

# --- 4. Control, composer, supervision model -----------------------------------

test_control_composer_and_model_tables() {
  [ "$(fm_control_exit_command omp)" = /quit ] || fail "omp exit command must be /quit"
  [ "$(fm_control_interrupt_key omp)" = Escape ] || fail "omp interrupt key must be Escape"
  [ "$(fm_control_interrupt_repeat omp)" = 1 ] || fail "omp interrupts on a single press"
  [ -z "$(fm_control_interrupt_clear_key omp)" ] || fail "omp leaves its composer empty and needs no clear key"
  [ "$(fm_control_harness_wiring_paths omp /wt /st id1)" = "/st/id1.omp-ext.ts" ] || fail "omp wiring path must be the state-resident extension"
  printf 'Working…\n' | fm_busy_lines_match omp || fail "omp busy regex must match the TUI ellipsis form"
  printf 'Working...\n' | fm_busy_lines_match omp && fail "omp busy regex must not match the three-dot form no supervised pane renders"
  printf ' ⠧ 11s  · gpt-6-astra\n' | fm_busy_lines_match omp || fail "omp busy regex must match the braille spinner plus elapsed cell"
  printf ' ⣾ 3s  · gpt-6-astra\n' | fm_busy_lines_match omp || fail "omp busy regex must match the status-set spinner frames, not only the activity set"
  printf ' 󰵗  · gpt-6-astra · 36.7%%/41K\n' | fm_busy_lines_match omp && fail "an idle omp status row must not read busy"
  printf 'esc to interrupt\n' | fm_busy_lines_match omp && fail "omp must not borrow Claude's footer"
  local bin out
  bin=$(make_named_shells "$TMP_ROOT/named-model")
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u CLAUDECODE -u FM_OMP_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u FM_SUPERVISION_MODEL \
    "$bin/omp" -c '. "$1"; fm_supervision_model' _ "$ROOT/bin/fm-wake-lib.sh")
  [ "$out" = extension ] || fail "an omp primary must run the extension supervision model, got '$out'"
  pass "control, composer, and supervision-model tables carry omp's verified values"
}

# --- 5. Ownership proof --------------------------------------------------------

# Stand up the durable evidence a live omp session leaves behind: both tracked
# extensions under the case root and one marker per extension recording that
# build plus the session pid in state/.lock.
record_omp_session() {  # <root> <home> <session-pid> [omit] [drift]
  local root=$1 home=$2 session_pid=$3 omit=${4:-} drift=${5:-} pair source marker version
  mkdir -p "$root/.omp/extensions" "$home/state"
  for pair in \
    "fm-primary-omp-watch.ts:.omp-watch-extension-loaded:watch" \
    "fm-primary-turnend-guard.ts:.omp-turnend-extension-loaded:turnend"; do
    source=${pair%%:*}
    marker=${pair#*:}; marker=${marker%%:*}
    printf '// %s\n' "${pair##*:}" > "$root/.omp/extensions/$source"
    [ "$omit" = "${pair##*:}" ] && continue
    if [ "$drift" = "${pair##*:}" ]; then
      version="sha256:0000000000000000000000000000000000000000000000000000000000000000"
    else
      version=$(bash -c '. "$1"; fm_pi_extension_version "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$root/.omp/extensions/$source") || return 1
    fi
    printf '%s\n%s\n' "$version" "$session_pid" > "$home/state/$marker"
  done
  printf '%s\n' "$session_pid" > "$home/state/.lock"
}

owns() {  # <root> <home>
  bash -c '. "$1"; fm_omp_extension_owns_supervision "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$2/state" "$1"
}

test_ownership_proof_is_omp_keyed() {
  local root home pid
  sleep 60 &
  pid=$!
  root="$TMP_ROOT/own/root"; home="$TMP_ROOT/own/home"
  record_omp_session "$root" "$home" "$pid" || fail "could not record the omp session"
  owns "$root" "$home" || fail "a live session that loaded both omp extensions must own supervision"
  bash -c '. "$1"; fm_pi_extension_owns_supervision "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root" \
    && fail "omp markers must never satisfy the Pi proof"
  bash -c '. "$1"; fm_extension_owns_supervision "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root" \
    || fail "the shared extension proof must accept the omp pair"

  root="$TMP_ROOT/own-drift/root"; home="$TMP_ROOT/own-drift/home"
  record_omp_session "$root" "$home" "$pid" "" watch || fail "could not record the drifted session"
  owns "$root" "$home" && fail "a session that loaded an older watch build must not own supervision"
  root="$TMP_ROOT/own-omit/root"; home="$TMP_ROOT/own-omit/home"
  record_omp_session "$root" "$home" "$pid" turnend || fail "could not record the partial session"
  owns "$root" "$home" && fail "a session missing the turn-end guard extension must not own supervision"
  root="$TMP_ROOT/own-dead/root"; home="$TMP_ROOT/own-dead/home"
  record_omp_session "$root" "$home" "$pid" || fail "could not record the dead session"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  owns "$root" "$home" && fail "a dead session must not own supervision"

  # The pull-guard verdict tolerates the extension's own hand-off only with the proof.
  sleep 60 &
  pid=$!
  root="$TMP_ROOT/own-verdict/root"; home="$TMP_ROOT/own-verdict/home"
  record_omp_session "$root" "$home" "$pid" || fail "could not record the verdict session"
  touch "$home/state/.last-watcher-beat"
  local verdict
  verdict=$(FM_SUPERVISION_MODEL=extension FM_HOME="$home" bash -c '
    . "$1"; fm_watcher_supervision_verdict "$2" "$3" 999 "$4" "$5"; printf "%s %s" "$FM_WATCHER_VERDICT_OK" "$FM_WATCHER_VERDICT_REASON"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root/bin/fm-watch.sh" "$home" "$root")
  [ "${verdict%% *}" = true ] || fail "an unheld lock with a fresh beacon and the omp proof must be healthy, got '$verdict'"
  rm -f "$home/state/.omp-turnend-extension-loaded"
  verdict=$(FM_SUPERVISION_MODEL=extension FM_HOME="$home" bash -c '
    . "$1"; fm_watcher_supervision_verdict "$2" "$3" 999 "$4" "$5"; printf "%s %s" "$FM_WATCHER_VERDICT_OK" "$FM_WATCHER_VERDICT_REASON"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$root/bin/fm-watch.sh" "$home" "$root")
  [ "$verdict" = "false no-watcher" ] || fail "without the proof the same hand-off must alarm as no-watcher, got '$verdict'"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "fm-wake-lib: the omp ownership proof is keyed on its own extensions and gates the hand-off tolerance"
}

# --- 6. The tracked primary extensions over a fake omp API ----------------------

install_omp_extension_fixture() {  # <repo>
  local repo=$1
  mkdir -p "$repo/.omp/extensions" "$repo/.pi/extensions/lib" "$repo/bin" "$repo/node_modules/typebox"
  cp "$ROOT/.omp/extensions/fm-primary-turnend-guard.ts" "$ROOT/.omp/extensions/fm-primary-omp-watch.ts" "$ROOT/.omp/extensions/fm-primary-omp-mirror.ts" "$repo/.omp/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$ROOT/.pi/extensions/lib/fm-orca-chat-send.ts" "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$repo/.pi/extensions/lib/"
  cp "$ROOT/bin/fm-operational-input.sh" "$ROOT/bin/fm-supervision-engine-lib.sh" "$repo/bin/"
  chmod +x "$repo/bin/fm-operational-input.sh"
  printf '{"name":"typebox","type":"module","exports":"./index.js"}\n' > "$repo/node_modules/typebox/package.json"
  printf 'export const Type = { Object(p) { return { type: "object", properties: p }; } };\n' > "$repo/node_modules/typebox/index.js"
}

test_turnend_guard_extension_compels_one_continuation() {
  local repo home out status
  repo="$TMP_ROOT/guard/repo"; home="$TMP_ROOT/guard/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
payload=$(cat); printf '%s\n' "$payload" >> "${FM_GUARD_LOG:?}"
case "$payload" in *'"stop_hook_active":true'*) exit 0 ;; esac
printf 'guard says: repair with fm_watch_arm_omp\n' >&2; exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
case "$*" in *fm-watch-arm.sh*'&'*) printf 'fm watcher-arm seatbelt: blocked\n' >&2; exit 2 ;; esac; exit 0
SH
  # The delegation guard stub records each tool it is asked about and denies it.
  cat > "$repo/bin/fm-subagent-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_SUBAGENT_LOG:?}"
printf '{"systemMessage":"[subagent-dispatch] stub deny"}\n' >&2; exit 2
SH
  printf 'paseo_agent_id=0f3a9c1e-1111-4222-8333-444455556666\n' > "$home/state/fm-worker.meta"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-cd-pretool-check.sh"
  # shellcheck disable=SC2016 # $2 expands in the generated script
  printf '#!/usr/bin/env bash\nprintf "OMP DIGEST source=%%s\\n" "$2"\n' > "$repo/bin/fm-sessionstart-run.sh"
  chmod +x "$repo/bin/"*.sh
  out=$(FM_GUARD_LOG="$TMP_ROOT/guard/guard.log" FM_SUBAGENT_LOG="$TMP_ROOT/guard/subagent.log" FM_HOME="$home" EXT="$repo/.omp/extensions/fm-primary-turnend-guard.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { readFileSync, existsSync } from "node:fs";
const handlers = new Map();
const pi = { on(e, h) { handlers.set(e, h); }, sendMessage() {} };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
for (const name of ["session_start", "before_agent_start", "session_compact", "session_shutdown", "tool_call", "session_stop"]) {
  if (!handlers.has(name)) throw new Error(`${name} handler was not registered`);
}
if (handlers.has("agent_settled")) throw new Error("omp guard must not listen for agent_settled");
const ctx = { sessionManager: { getSessionId: () => "s1" } };
handlers.get("session_start")({ type: "session_start" }, ctx);
const first = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "hi" }, ctx);
if (!first?.message?.content?.includes("FIRSTMATE_OP: v1 session-start: OMP DIGEST source=startup")) throw new Error(`first start did not deliver a startup digest: ${JSON.stringify(first)}`);
if (first.message.display !== false || first.message.customType !== "firstmate-sessionstart-nudge") throw new Error("digest message lost its persistent shape");
// Re-activating the same session id (a Paseo reconnect) delivers no digest.
handlers.get("session_start")({ type: "session_start" }, ctx);
const react = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "hi" }, ctx);
if (react !== undefined) throw new Error(`same-session re-activation re-delivered a digest: ${JSON.stringify(react)}`);
// A start for a different session id is a replacement and maps to clear.
const ctx2 = { sessionManager: { getSessionId: () => "s2" } };
handlers.get("session_start")({ type: "session_start" }, ctx2);
const second = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "hi" }, ctx2);
if (!second?.message?.content?.includes("source=clear")) throw new Error(`in-process replacement did not map to clear: ${JSON.stringify(second)}`);
const allowed = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "ls" } }, {});
if (allowed.block) throw new Error("an ordinary command was blocked");
const blocked = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "bin/fm-watch-arm.sh &" } }, {});
if (blocked.block !== true || !blocked.reason.includes("seatbelt")) throw new Error(`backgrounded arm was not blocked: ${JSON.stringify(blocked)}`);
// omp's in-process shell: a bare bash/sh (or env ... bash) on a bin/fm-* script is refused; by path, absolute shell, syntax check, and non-bin scripts stand.
for (const command of [
  "bash bin/fm-session-start.sh",
  "sh bin/fm-harness.sh",
  "bash -x ./bin/fm-harness.sh",
  "env FM_HOME=/x bash bin/fm-session-start.sh",
  "env -u FM_TASK_ID -i bash bin/fm-wake-drain.sh",
  "FM_HOME=/x bash /home/me/firstmate/bin/fm-lock.sh --check",
  "cd /tmp && bash 'bin/fm-session-start.sh' | tail -3",
]) {
  const r = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command } }, {});
  if (r.block !== true || !r.reason.includes("by path")) throw new Error(`in-process shell form was not refused: ${command} -> ${JSON.stringify(r)}`);
}
for (const command of [
  "bin/fm-session-start.sh",
  "/usr/bin/bash bin/fm-session-start.sh",
  "env FM_HOME=/x /usr/bin/bash bin/fm-session-start.sh",
  "bash -n bin/fm-spawn.sh",
  "bash tests/fm-brief.test.sh",
  "bash -c 'echo hi'",
  "echo bash bin/fm-x.sh",
  "grep -n bash bin/fm-spawn.sh",
]) {
  const r = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command } }, {});
  if (r.block) throw new Error(`a permitted form was refused: ${command} -> ${JSON.stringify(r)}`);
}
// Delegation guard: only calls that could start untracked work reach the guard script.
const guardLog = process.env.FM_SUBAGENT_LOG;
const call = (toolName, input) => handlers.get("tool_call")({ type: "tool_call", toolName, input }, {});
for (const [toolName, input] of [
  ["task", { tasks: [{ agent: "task", task: "edit it" }] }],
  ["task", { tasks: [{ agent: "scout", task: "look" }, { agent: "cavecrew-builder", task: "edit" }] }],
  ["task", { tasks: [{ task: "no agent named means the default editing agent" }] }],
  ["task", { agent: "sonic", tasks: [{ task: "inherits the top-level type" }] }],
  ["mcp__paseo__create_agent", { title: "t" }],
  ["create_agent", { title: "t" }],
  ["_create_schedule", { cron: "* * * * *" }],
  ["create_heartbeat", { cron: "* * * * *" }],
  ["create_workspace", { isolation: "worktree" }],
  ["run_schedule_once", { id: "s" }],
  ["send_agent_prompt", { agentId: "99999999-aaaa-bbbb-cccc-dddddddddddd", prompt: "hi" }],
  ["send_agent_prompt", { agentId: "0f3a9c1", prompt: "prefix too short to be trusted" }],
]) {
  const r = await call(toolName, input);
  if (r.block !== true || r.reason !== "[subagent-dispatch] stub deny") throw new Error(`delegation call was not refused with the guard text: ${toolName} ${JSON.stringify(input)} -> ${JSON.stringify(r)}`);
}
for (const [toolName, input] of [
  ["task", { tasks: [{ agent: "scout", task: "a" }, { agent: "reviewer", task: "b" }, { agent: "security-reviewer", task: "c" }] }],
  ["task", { tasks: [{ agent: "cavecrew-investigator", task: "a" }, { agent: "cavecrew-reviewer", task: "b" }] }],
  ["task", { agent: "scout", tasks: [{ task: "inherits the read-only top-level type" }] }],
  ["read", { path: "x" }],
  ["edit", { path: "x" }],
  ["get_agent_status", { agentId: "x" }],
  ["list_agents", {}],
  ["get_agent_activity", { agentId: "x" }],
  ["list_schedules", {}],
  ["pause_schedule", { id: "s" }],
  ["delete_schedule", { id: "s" }],
  ["kill_agent", { agentId: "x" }],
  ["archive_agent", { agentId: "x" }],
  ["mcp__paseo__list_agents", {}],
  ["mcp__other__create_agent", { title: "another server's tool is not Paseo's" }],
  ["send_agent_prompt", { agentId: "0f3a9c1e-1111-4222-8333-444455556666", prompt: "reach the worker" }],
  ["mcp__paseo__send_agent_prompt", { agentId: "0f3a9c1e", prompt: "prefix of a recorded worker" }],
]) {
  const r = await call(toolName, input);
  if (r.block) throw new Error(`a permitted call was refused: ${toolName} ${JSON.stringify(input)} -> ${JSON.stringify(r)}`);
}
const asked = readFileSync(guardLog, "utf8").trim().split("\n");
if (asked.length !== 12 || !asked.includes("--claude --tool create_workspace") || !asked.includes("--claude --tool task")) throw new Error(`guard script was asked ${asked.length} times: ${asked.join("|")}`);
const r1 = await handlers.get("session_stop")({ type: "session_stop", stop_hook_active: false }, {});
if (r1?.continue !== true) throw new Error(`guard exit 2 did not compel a continuation: ${JSON.stringify(r1)}`);
if (!r1.additionalContext.startsWith("⁣FIRSTMATE_OP: v1 turn-end-guard: ")) throw new Error(`continuation context is not typed operational input: ${r1.additionalContext}`);
if (!r1.additionalContext.includes("TURN WOULD END BLIND") || !r1.additionalContext.includes("repair with fm_watch_arm_omp")) throw new Error("continuation dropped the guard text");
const r2 = await handlers.get("session_stop")({ type: "session_stop", stop_hook_active: true }, {});
if (r2 !== undefined) throw new Error(`the flagged second stop must stand down, got ${JSON.stringify(r2)}`);
const payloads = readFileSync(process.env.FM_GUARD_LOG, "utf8").trim().split("\n");
if (payloads.join("|") !== '{"stop_hook_active":false}|{"stop_hook_active":true}') throw new Error(`guard payloads were ${payloads.join("|")}`);
if (!existsSync(`${process.env.FM_HOME}/state/.omp-turnend-extension-loaded`)) throw new Error("loaded marker was not written");
await handlers.get("session_shutdown")({}, {});
EOF
)
  status=$?
  expect_code 0 "$status" "omp turn-end guard extension contract: $out"
  [ -z "$out" ] || fail "omp guard extension test printed output: $out"
  pass ".omp turn-end guard: digest delivery, seatbelt block, in-process bash refusal, delegation guard, one compelled continuation, flagged stop stands down"
}

test_watch_extension_arms_and_delivers() {
  local repo home out status
  repo="$TMP_ROOT/watch/repo"; home="$TMP_ROOT/watch/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  # The first arm child closes with one actionable reason; every successor
  # stays up, so exactly one wake exists to consume.
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
if [ ! -e "${FM_HOME:?}/state/.e2e-fired" ]; then
  : > "$FM_HOME/state/.e2e-fired"
  sleep 1
  printf 'signal: omp-e2e done\n'
  exit 0
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, existsSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; let command = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand(n, o) { if (n === "fm-watch-arm-omp") command = o.handler; },
  registerTool(t) { tool = t; },
  // omp sendUserMessage returns synchronously, not a promise.
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
if (!tool || tool.name !== "fm_watch_arm_omp") throw new Error("fm_watch_arm_omp was not registered");
if (!command) throw new Error("/fm-watch-arm-omp was not registered");
if (tool.parameters?.type !== "object") throw new Error("tool parameters must be an empty object schema");
const result = await tool.execute();
if (!/^watcher: started omp extension arm child 1;/.test(result.content[0].text)) throw new Error(`unexpected arm result: ${result.content[0].text}`);
const marker = readFileSync(`${process.env.FM_HOME}/state/.omp-watch-extension-loaded`, "utf8").split("\n");
if (marker[1] !== String(process.pid)) throw new Error("loaded marker must record the session pid");
const again = await tool.execute();
if (!/^watcher: unchanged - omp extension already owns an arm child/.test(again.content[0].text)) throw new Error(`redundant arm was not an ownership no-op: ${again.content[0].text}`);
await new Promise((r) => setTimeout(r, 2500));
if (sent.length !== 1) throw new Error(`expected one follow-up wake, saw ${sent.length}: ${JSON.stringify(sent)}`);
if (!sent[0].m.startsWith("⁣FIRSTMATE_OP: v1 watcher: FIRSTMATE WATCHER WAKE: signal: omp-e2e done")) throw new Error(`unexpected wake text: ${sent[0].m}`);
if (sent[0].o?.deliverAs !== "followUp") throw new Error("wake must be delivered as a follow-up");
// The wake is consumed when omp starts the next run with that exact prompt.
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[0].m }, {});
await handlers.get("session_shutdown")({}, {});
if (existsSync(`${process.env.FM_HOME}/state/extensions/omp-primary-watch/session-replacement-actionable.json`)) throw new Error("a consumed wake must not ride the replacement handoff");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension contract: $out"
  [ -z "$out" ] || fail "omp watch extension test printed output: $out"
  pass ".omp watch extension: fm_watch_arm_omp arms once, repeats as a no-op, and delivers an actionable close as one follow-up"
}

# Under Orca's native chat (`omp acp` with Orca's chat environment) a wake is
# handed to Orca as a queued user message over its runtime socket instead of an
# omp follow-up, which idle ACP would park; a stale fence is retried once, an
# unrecognized reply falls back to a follow-up that names the failure, and a
# terminal omp in the same environment keeps the follow-up path.
test_watch_extension_delivers_through_orca_chat() {  # <accept|stale|broken|terminal>
  local mode=$1 repo home out status
  repo="$TMP_ROOT/watch-orca-$mode/repo"; home="$TMP_ROOT/watch-orca-$mode/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/orca"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
if [ ! -e "${FM_HOME:?}/state/.e2e-fired" ]; then
  : > "$FM_HOME/state/.e2e-fired"
  sleep 1
  printf 'signal: omp-e2e done\n'
  exit 0
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(MODE="$mode" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=omp_test_chat ORCA_USER_DATA_PATH="$home/orca" \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { createHash } from "node:crypto";
import { createServer } from "node:net";
import { writeFileSync, existsSync, mkdtempSync, rmSync } from "node:fs";
const mode = process.env.MODE;
const dataDir = process.env.ORCA_USER_DATA_PATH;
// A unix socket path is capped near 104 bytes, so it lives in a short /tmp dir.
const socketDir = mkdtempSync("/tmp/fm-orca-");
const socketPath = `${socketDir}/runtime.sock`;
const requests = [];
function reply(n) {
  if (mode === "broken") return { ok: true, value: { unexpected: true } };
  if (mode === "stale" && n === 1) return { ok: false, refusal: { code: "agent_session_checkpoint_stale", currentFence: 7 } };
  return { ok: true, fence: 7, value: { clientMessageId: "m1", submission: { dispatchState: "pending" } } };
}
const server = createServer((socket) => {
  let buffered = "";
  socket.setEncoding("utf8");
  socket.on("data", (chunk) => {
    buffered += chunk;
    for (let i = buffered.indexOf("\n"); i >= 0; i = buffered.indexOf("\n")) {
      const request = JSON.parse(buffered.slice(0, i));
      buffered = buffered.slice(i + 1);
      requests.push(request);
      socket.write(`${JSON.stringify({ _keepalive: true })}\n`);
      socket.write(`${JSON.stringify({ id: request.id, ok: true, result: reply(requests.length) })}\n`);
    }
  });
});
await new Promise((resolveListen) => server.listen(socketPath, resolveListen));
writeFileSync(`${dataDir}/orca-runtime.json`, JSON.stringify({ runtimeId: "rt", authToken: "tok", transports: [{ kind: "unix", endpoint: socketPath }] }));
// omp's ACP mode runs as `omp acp`; a terminal omp does not.
process.argv[2] = mode === "terminal" ? "--cwd" : "acp";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
await new Promise((r) => setTimeout(r, 2500));
const wakePrefix = "⁣FIRSTMATE_OP: v1 watcher: FIRSTMATE WATCHER WAKE: signal: omp-e2e done";
function canonical(v) {
  if (v === null || typeof v !== "object") return JSON.stringify(v);
  if (Array.isArray(v)) return `[${v.map(canonical).join(",")}]`;
  return `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canonical(v[k])}`).join(",")}}`;
}
if (mode === "accept" || mode === "stale") {
  const want = mode === "stale" ? 2 : 1;
  if (requests.length !== want) throw new Error(`expected ${want} Orca requests, saw ${requests.length}; follow-ups: ${JSON.stringify(sent)}`);
  if (sent.length !== 0) throw new Error(`an Orca-delivered wake must not also be queued as a follow-up: ${JSON.stringify(sent)}`);
  const last = requests[want - 1];
  const p = last.params;
  if (last.method !== "agentSession.send" || last.authToken !== "tok") throw new Error(`wrong Orca request: ${JSON.stringify(last)}`);
  if (p.delivery !== "queue-if-active") throw new Error("a wake must queue behind a running turn, never steer into it");
  if (p.envelope.sessionId !== "omp_test_chat") throw new Error("the wake must target the chat this omp serves");
  if (!/^\d{13}-[0-9a-f]{32}$/.test(p.envelope.clientOperationId)) throw new Error(`bad operation id ${p.envelope.clientOperationId}`);
  const wantFence = mode === "stale" ? 7 : null;
  if (p.envelope.expectedRuntimeFence !== wantFence) throw new Error(`expected fence ${wantFence}, sent ${p.envelope.expectedRuntimeFence}`);
  if (mode === "stale" && requests[0].params.envelope.expectedRuntimeFence !== null) throw new Error("the first send must not guess a fence");
  const digest = createHash("sha256").update(canonical({ method: "agentSession.send", sessionId: "omp_test_chat", fields: { body: p.body, delivery: p.delivery } })).digest("hex");
  if (p.envelope.payloadFingerprint !== digest) throw new Error("payload fingerprint does not match Orca's canonical digest");
  const text = p.body.blocks[0].text;
  if (p.body.kind !== "message" || p.body.role !== "user" || !text.startsWith(wakePrefix)) throw new Error(`unexpected body ${JSON.stringify(p.body)}`);
  // Orca's prompt starts the turn with that exact text, which consumes the wake.
  await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: text }, {});
  await handlers.get("session_shutdown")({}, {});
  if (existsSync(`${process.env.FM_HOME}/state/extensions/omp-primary-watch/session-replacement-actionable.json`)) throw new Error("a consumed Orca wake must not ride the replacement handoff");
} else {
  if (requests.length !== (mode === "broken" ? 1 : 0)) throw new Error(`unexpected Orca request count ${requests.length}`);
  if (sent.length !== 1 || sent[0].o?.deliverAs !== "followUp" || !sent[0].m.startsWith(wakePrefix)) throw new Error(`expected one follow-up wake: ${JSON.stringify(sent)}`);
  const failed = sent[0].m.includes("watcher: FAILED - Orca chat wake delivery failed: unrecognized agentSession.send reply");
  if (mode === "broken" && !failed) throw new Error(`the fallback must name the Orca failure: ${sent[0].m}`);
  if (mode === "terminal" && failed) throw new Error("a terminal omp must not report an Orca failure");
}
server.close();
rmSync(socketDir, { recursive: true, force: true });
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension Orca chat delivery ($mode): $out"
  [ -z "$out" ] || fail "omp watch extension Orca test ($mode) printed output: $out"
  case "$mode" in
    accept) pass ".omp watch extension: under Orca chat a wake is a queued Orca user message with Orca's fingerprint, not a parked follow-up" ;;
    stale) pass ".omp watch extension: a stale Orca fence is retried once with the fence Orca reports" ;;
    broken) pass ".omp watch extension: an unrecognized Orca reply falls back to a follow-up that names the failure" ;;
    terminal) pass ".omp watch extension: a terminal omp with Orca's chat environment keeps the follow-up path" ;;
  esac
}

# Under Paseo's omp provider (`omp --mode rpc-ui` with PASEO_AGENT_ID) a wake
# is a hidden custom message that starts a run of its own: one raised while
# main streams is parked until the run ends, wakes parked together go as one
# message holding each in full, and one raised while main is idle goes at once.
test_watch_extension_delivers_hidden_paseo_wakes() {
  local repo home out status
  repo="$TMP_ROOT/watch-paseo/repo"; home="$TMP_ROOT/watch-paseo/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  # The first two arm children close at once; the third closes on .go-3.
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
n=0
for f in "${FM_HOME:?}"/state/.fire-*; do [ -e "$f" ] && n=$((n + 1)); done
if [ "$n" -lt 2 ]; then
  : > "$FM_HOME/state/.fire-$((n + 1))"
  sleep 0.5
  printf 'signal: paseo-task-%s done\n' "$((n + 1))"
  exit 0
fi
if [ "$n" -eq 2 ]; then
  i=0
  while [ "$i" -lt 300 ] && [ ! -e "$FM_HOME/state/.go-3" ]; do sleep 0.1; i=$((i + 1)); done
  if [ -e "$FM_HOME/state/.go-3" ]; then
    : > "$FM_HOME/state/.fire-3"
    printf 'signal: paseo-task-3 done\n'
    exit 0
  fi
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PASEO_AGENT_ID=00000000-0000-4000-8000-0000000000a1 FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 \
    FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, existsSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
// Paseo's provider runs omp in rpc-ui mode.
process.argv.push("--mode", "rpc-ui");
const handlers = new Map(); let tool = null; const hidden = []; const visible = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { visible.push({ m, o }); return undefined; },
  sendMessage(m, o) { hidden.push({ m, o }); return undefined; },
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let idle = false;
const ctx = { isIdle: () => idle };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await handlers.get("session_start")({ type: "session_start" }, ctx);
await handlers.get("agent_start")({ type: "agent_start" }, ctx);
await tool.execute();
await sleep(3500);
if (hidden.length !== 0 || visible.length !== 0) throw new Error(`a wake reached a streaming main: ${JSON.stringify({ hidden, visible })}`);
idle = true;
await handlers.get("agent_end")({ type: "agent_end" }, ctx);
await sleep(800);
if (visible.length !== 0) throw new Error(`a Paseo-hosted wake must not be a visible follow-up: ${JSON.stringify(visible)}`);
if (hidden.length !== 1) throw new Error(`expected the two parked wakes as one hidden message, saw ${hidden.length}: ${JSON.stringify(hidden)}`);
const first = hidden[0];
if (first.m.customType !== "firstmate-watcher-wake" || first.m.display !== false) throw new Error(`the wake lost its hidden shape: ${JSON.stringify(first.m)}`);
if (first.o?.deliverAs !== "followUp" || first.o?.triggerTurn !== true) throw new Error(`the wake must start its own run: ${JSON.stringify(first.o)}`);
// Each wake keeps its whole text, drain instruction included, in raise order.
const wake = (n) => `⁣FIRSTMATE_OP: v1 watcher: FIRSTMATE WATCHER WAKE: signal: paseo-task-${n} done`;
const drain = "Run bin/fm-wake-drain.sh first and handle the queued wake.";
const at2 = first.m.content.indexOf(`\n\n${wake(2)}`);
if (!first.m.content.startsWith(wake(1)) || at2 < 0 || !first.m.content.slice(0, at2).includes(drain) || !first.m.content.slice(at2).includes(drain)) {
  throw new Error(`the parked wakes must arrive in order and in full: ${first.m.content}`);
}
// omp starts the hidden run: its custom message_start consumes both wakes.
await handlers.get("agent_start")({ type: "agent_start" }, ctx);
await handlers.get("message_start")({ type: "message_start", message: { role: "custom", customType: "firstmate-watcher-wake", content: first.m.content } }, ctx);
await handlers.get("agent_end")({ type: "agent_end" }, ctx);
writeFileSync(`${process.env.FM_HOME}/state/.go-3`, "");
await sleep(2000);
if (hidden.length !== 2) throw new Error(`a wake to an idle main must go at once, saw ${hidden.length}`);
if (!hidden[1].m.content.startsWith(wake(3)) || !hidden[1].m.content.includes(drain) || /paseo-task-[12]/.test(hidden[1].m.content)) {
  throw new Error(`the idle wake must arrive alone and in full: ${hidden[1].m.content}`);
}
await handlers.get("message_start")({ type: "message_start", message: { role: "custom", customType: "firstmate-watcher-wake", content: hidden[1].m.content } }, ctx);
await handlers.get("session_shutdown")({}, {});
if (existsSync(`${process.env.FM_HOME}/state/extensions/omp-primary-watch/session-replacement-actionable.json`)) throw new Error("consumed hidden wakes must not ride the replacement handoff");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension Paseo delivery: $out"
  [ -z "$out" ] || fail "omp watch extension Paseo test printed output: $out"
  pass ".omp watch extension: under Paseo a wake is a hidden message that waits for main to go idle, batching wakes parked in one run"
}

# A task sub-agent runs in the primary's process and cwd, so it binds this same
# module. Its start and end must leave the primary's monitoring untouched, and a
# retired generation in the lock-owning session must be repairable in place.
test_watch_extension_survives_subagent_session() {
  local repo home out status
  repo="$TMP_ROOT/watch-subagent/repo"; home="$TMP_ROOT/watch-subagent/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  printf '#!/usr/bin/env bash\nprintf "watcher: started pid=%%s (beacon 0s)\\n" "$$"\nsleep 30\n' > "$repo/bin/fm-watch-arm.sh"
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
function bind(mod) {
  const s = { handlers: new Map(), tool: null };
  mod.default({
    on(e, h) { s.handlers.set(e, h); },
    registerCommand() {},
    registerTool(t) { s.tool = t; },
    sendUserMessage() { return undefined; },
  });
  return s;
}
const text = async (s) => (await s.tool.execute()).content[0].text;
const mod = await import(pathToFileURL(process.env.EXT).href);
const primary = bind(mod);
await primary.handlers.get("session_start")({ type: "session_start" }, {});
const armed = await text(primary);
if (!/^watcher: unchanged - omp extension already owns an arm child/.test(armed)) throw new Error(`primary start did not arm: ${armed}`);
// A task sub-agent binds the same module, starts, and ends.
const sub = bind(mod);
await sub.handlers.get("session_start")({ type: "session_start" }, {});
const subArm = await text(sub);
if (!subArm.startsWith("watcher: not armed - this omp session is a sub-agent")) throw new Error(`sub-agent claimed monitoring: ${subArm}`);
await sub.handlers.get("session_shutdown")({}, {});
const after = await text(primary);
if (!/^watcher: unchanged - omp extension already owns an arm child/.test(after)) throw new Error(`primary lost monitoring after a sub-agent: ${after}`);
// A retired generation in the lock-owning session repairs instead of refusing.
await primary.handlers.get("session_shutdown")({}, {});
const repaired = await text(primary);
if (!/^watcher: started omp extension arm child 1;/.test(repaired)) throw new Error(`retired lock owner did not repair: ${repaired}`);
await primary.handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension sub-agent isolation: $out"
  [ -z "$out" ] || fail "omp watch sub-agent test printed output: $out"
  pass ".omp watch extension: a task sub-agent never claims or retires monitoring, and a retired lock owner repairs"
}

# An opted-in home spawns the supervision host in the arm's place; its streamed
# status line drives readiness and the handling handoff, and a handed-back
# wake is delivered with every host line and the away note.
test_watch_extension_runs_the_supervision_host() {  # [away|quiet]
  local kind=${1:-away} repo home log out status f
  repo="$TMP_ROOT/watch-host-$kind/repo"; home="$TMP_ROOT/watch-host-$kind/home"; log="$TMP_ROOT/watch-host-$kind/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/supervision-host"
  if [ "$kind" = quiet ]; then
    # Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
    # QUIET): the extension asks the record owner, so the same handback carries
    # no away note.
    for f in fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh; do cp "$ROOT/bin/$f" "$repo/bin/$f"; done
    FM_HOME="$home" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
      || fail "fixture: could not record quiet mode"
  else
    : > "$home/state/.afk-contract"
  fi
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then
  printf 'confirmed generation=%s watcher=%s\n' "$2" "$4" >> "${FM_ARM_LOG:?}"
  exit 0
fi
printf 'plain-arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
exit 1
SH
  cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s args=%s primary=%s predecessor=%s\n' "$$" "$*" "${FM_SUPERVISION_HOST_PRIMARY:-}" \
  "${FM_WATCH_PREDECESSOR_ARM_PID:-none}" >> "${FM_ARM_LOG:?}"
if [ "$(grep -c '^host=' "$FM_ARM_LOG")" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  sleep 1
  printf 'signal: omp-host done\nsupervision-host: the away session could not take this wake: fixture; this wake is yours\nsupervision-host: outcome 1 for demo [captain]: fixture\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=gen-2\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    RECORD_KIND="$kind" EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 60 && sent.length < 1; i += 1) await new Promise((r) => setTimeout(r, 100));
const rows = readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n");
if (rows.some((row) => row.startsWith("plain-arm="))) throw new Error(`an opted-in home ran the plain arm: ${rows.join(" | ")}`);
const hosts = rows.filter((row) => row.startsWith("host="));
if (hosts.length !== 2) throw new Error(`expected the host and one successor host, got: ${rows.join(" | ")}`);
if (!hosts.every((row) => / args=park --restart primary=omp /.test(row))) throw new Error(`the host must run as 'park --restart' with the omp pin: ${hosts.join(" | ")}`);
if (!/predecessor=[0-9]+$/.test(hosts[1])) throw new Error(`the successor host did not receive the closed host as its predecessor: ${hosts[1]}`);
if (!rows.includes(`confirmed generation=gen-2 watcher=${hosts[1].replace(/^host=([0-9]+).*/, "$1")}`)) {
  throw new Error(`the handling handoff was not confirmed against the successor host's cycle: ${rows.join(" | ")}`);
}
if (sent.length !== 1) throw new Error(`expected one follow-up wake, saw ${sent.length}: ${JSON.stringify(sent)}`);
for (const needle of [
  "signal: omp-host done",
  "supervision-host: the away session could not take this wake: fixture; this wake is yours",
  "supervision-host: outcome 1 for demo [captain]: fixture",
]) {
  if (!sent[0].m.includes(needle)) throw new Error(`the follow-up lacks '${needle}': ${sent[0].m}`);
}
const awayNote = sent[0].m.includes("not from the captain: it is not a return");
if (process.env.RECORD_KIND === "quiet" ? awayNote : !awayNote) {
  throw new Error(`the away note must appear exactly under an away record (${process.env.RECORD_KIND}): ${sent[0].m}`);
}
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[0].m }, {});
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension host mode ($kind record): $out"
  [ -z "$out" ] || fail "omp watch extension host test printed output: $out"
  pass ".omp watch extension: an opted-in home runs the supervision host and relays every host line ($kind record)"
}

# The omp owner stays file-gated: a home without config/supervision-host, or
# one opted out by config/supervision-host-off, spawns the plain arm and never the host.
test_watch_extension_keeps_the_arm_without_the_file_or_with_off() {
  local line label repo home log out status
  for line in - off; do
    label=${line#-}; label=${label:-absent}
    repo="$TMP_ROOT/watch-host-gate-$label/repo"; home="$TMP_ROOT/watch-host-gate-$label/home"; log="$TMP_ROOT/watch-host-gate-$label/arm.log"
    install_omp_extension_fixture "$repo"
    mkdir -p "$home/state" "$home/config"
    [ "$line" = - ] || : > "$home/config/supervision-host-off"
    cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
printf 'plain-arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
sleep 30
SH
    cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
sleep 30
SH
    chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
    out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" \
      EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { existsSync, writeFileSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null;
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage() { return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 60 && !existsSync(process.env.FM_ARM_LOG); i += 1) await new Promise((r) => setTimeout(r, 100));
const rows = existsSync(process.env.FM_ARM_LOG) ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n") : [];
if (rows.length === 0 || !rows.every((row) => row.startsWith("plain-arm="))) {
  throw new Error(`a home that does not run the host must spawn only the plain arm: ${rows.join(" | ")}`);
}
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
    status=$?
    expect_code 0 "$status" "omp watch extension gate ($label): $out"
    [ -z "$out" ] || fail "omp watch extension gate test printed output ($label): $out"
  done
  pass ".omp watch extension: a home without config/supervision-host or with an off file keeps the plain arm"
}

# A host cycle boundary can close with only a "supervision-host:" line; left
# unconsumed across a session replacement it rides the persisted handoff and
# the successor session loads and replays it.
test_watch_extension_replays_a_host_only_boundary_across_replacement() {
  local repo home log out status
  repo="$TMP_ROOT/watch-host-handoff/repo"; home="$TMP_ROOT/watch-host-handoff/home"; log="$TMP_ROOT/watch-host-handoff/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/supervision-host"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
exit 1
SH
  cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "$$" >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=gen-%s\n' "$$" "$$"
if [ "$(grep -c '^host=' "$FM_ARM_LOG")" -eq 1 ]; then
  sleep 1
  printf 'supervision-host: outcome 1 for demo [captain]: fixture boundary\n'
  exit 0
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handoff = `${process.env.FM_HOME}/state/extensions/omp-primary-watch/session-replacement-actionable.json`;
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 60 && sent.length < 1; i += 1) await new Promise((r) => setTimeout(r, 100));
if (sent.length !== 1) throw new Error(`expected one boundary follow-up, saw ${sent.length}: ${JSON.stringify(sent)}`);
const boundary = "supervision-host: outcome 1 for demo [captain]: fixture boundary";
if (!sent[0].m.includes(boundary)) throw new Error(`the follow-up lacks the boundary line: ${sent[0].m}`);
// The session is replaced before omp consumes the boundary follow-up.
await handlers.get("session_shutdown")({}, {});
const stored = JSON.parse(readFileSync(handoff, "utf8"));
if (stored.pending.length !== 1 || !stored.pending[0].message.includes(boundary)) {
  throw new Error(`the unconsumed boundary did not ride the handoff: ${JSON.stringify(stored)}`);
}
await handlers.get("session_start")({ type: "session_start" }, {});
for (let i = 0; i < 60 && sent.length < 2; i += 1) await new Promise((r) => setTimeout(r, 100));
const replays = sent.slice(1);
if (replays.some((item) => item.m.includes("watcher: FAILED"))) throw new Error(`the successor failed to load the handoff: ${JSON.stringify(replays)}`);
if (replays.length !== 1 || !replays[0].m.includes(boundary)) throw new Error(`the successor did not replay the boundary: ${JSON.stringify(replays)}`);
await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: replays[0].m }, {});
await handlers.get("session_shutdown")({}, {});
if (existsSync(handoff)) throw new Error("a consumed replay must not ride the replacement handoff again");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension host-only handoff: $out"
  [ -z "$out" ] || fail "omp watch extension host-only handoff test printed output: $out"
  pass ".omp watch extension: a host-only boundary rides the replacement handoff and replays in the successor session"
}

# A host whose exit reaches the extension in separate stream chunks is
# delivered once at its close: a successor host whose status and signal lines
# land while the previous wake is still being delivered, with its outcome lines
# after a pause, reaches main as one follow-up carrying both.
test_watch_extension_delivers_a_split_host_close_whole() {
  local repo home log out status
  repo="$TMP_ROOT/watch-host-split/repo"; home="$TMP_ROOT/watch-host-split/home"; log="$TMP_ROOT/watch-host-split/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/supervision-host"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
exit 1
SH
  cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "$$" >> "${FM_ARM_LOG:?}"
started="watcher: started pid=$$ (beacon fresh) recovery-generation=gen-$$"
case "$(grep -c '^host=' "$FM_ARM_LOG")" in
  1)
    printf '%s\n' "$started"
    sleep 1
    printf 'signal: omp-host first\n'
    exit 0
    ;;
  2)
    printf '%s\nsignal: omp-host second\n' "$started"
    sleep 1
    printf 'supervision-host: outcome 2 for demo [captain]: fixture split\n'
    exit 0
    ;;
esac
printf '%s\n' "$started"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (let i = 0; i < 80 && sent.length < 2; i += 1) await new Promise((r) => setTimeout(r, 100));
const second = sent.filter((item) => item.m.includes("signal: omp-host second"));
if (second.length !== 1) throw new Error(`expected one follow-up for the split close, saw ${second.length}: ${JSON.stringify(sent)}`);
if (!second[0].m.includes("supervision-host: outcome 2 for demo [captain]: fixture split")) {
  throw new Error(`the split close was delivered without its outcome line: ${second[0].m}`);
}
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension split host close: $out"
  [ -z "$out" ] || fail "omp watch extension split host close test printed output: $out"
  pass ".omp watch extension: a host close split across stream chunks reaches main as one whole follow-up"
}

# omp merges queued follow-ups into one prompt or one text part joined by a
# blank line. Replayed wakes it consumed that way must each leave the handoff;
# text that does not carry a wake's full content must leave it untouched.
test_watch_extension_consumes_wakes_merged_into_one_message() {
  local scenario repo home out status
  for scenario in merged-prompt merged-part single partial identical-once identical-both duplicate-events no-match; do
    repo="$TMP_ROOT/watch-merged-$scenario/repo"; home="$TMP_ROOT/watch-merged-$scenario/home"
    install_omp_extension_fixture "$repo"
    mkdir -p "$home/state"
    cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
sleep 30
SH
    chmod +x "$repo/bin/fm-watch-arm.sh"
    out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 SCENARIO="$scenario" \
      EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { mkdirSync, writeFileSync, readFileSync, existsSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const dir = `${process.env.FM_HOME}/state/extensions/omp-primary-watch`;
const handoff = `${dir}/session-replacement-actionable.json`;
// Each scenario: the pending wakes seeded into the handoff, the events omp
// raises after replaying them (text built from the replayed follow-ups), and
// the wake messages that must still ride the handoff afterwards.
const all = (r) => r.map((x) => x.m).join("\n\n");
const scenarios = {
  "merged-prompt": { seed: ["a", "b", "c"], events: [["before_agent_start", all]], left: [] },
  "merged-part": { seed: ["a", "b", "c"], events: [["message_start", all]], left: [] },
  single: { seed: ["a", "b", "c"], events: [["before_agent_start", (r) => r[1].m]], left: ["a", "c"] },
  partial: { seed: ["a", "b", "c"], events: [["message_start", (r) => `${r[2].m}\n\n${r[0].m}`]], left: ["b"] },
  "identical-once": { seed: ["a", "a"], events: [["before_agent_start", (r) => r[0].m]], left: ["a"] },
  "identical-both": { seed: ["a", "a"], events: [["before_agent_start", all]], left: [] },
  "duplicate-events": { seed: ["a", "b"], events: [["before_agent_start", all], ["message_start", all]], left: [] },
  "no-match": {
    seed: ["a", "b"],
    events: [
      ["before_agent_start", () => "hi"],
      ["message_start", (r) => r[0].m.slice(1)],
      ["message_start", () => "signal: omp-merge-a"],
      ["before_agent_start", (r) => r[0].m.slice(0, -1)],
    ],
    left: ["a", "b"],
  },
};
const scenario = scenarios[process.env.SCENARIO];
const seeded = scenario.seed.map((id, i) => ({ version: 1, token: `1-1-${i + 1}`, message: `signal: omp-merge-${id}`, predecessorArmPid: "" }));
mkdirSync(dir, { recursive: true });
writeFileSync(handoff, `${JSON.stringify({ version: 2, pending: seeded })}\n`);
const handlers = new Map(); const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool() {},
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await handlers.get("session_start")({ type: "session_start" }, {});
for (let i = 0; i < 60 && sent.length < seeded.length; i += 1) await new Promise((r) => setTimeout(r, 100));
if (sent.length !== seeded.length) throw new Error(`expected ${seeded.length} replays, saw ${sent.length}: ${JSON.stringify(sent)}`);
for (const [event, build] of scenario.events) {
  const text = build(sent);
  const payload = event === "before_agent_start"
    ? { type: event, prompt: text }
    : { type: event, message: { role: "user", content: [{ type: "text", text }] } };
  await handlers.get(event)(payload, {});
}
await handlers.get("session_shutdown")({}, {});
if (sent.length !== seeded.length) throw new Error(`consumption must not send more follow-ups: ${JSON.stringify(sent.slice(seeded.length))}`);
const left = existsSync(handoff) ? JSON.parse(readFileSync(handoff, "utf8")).pending.map((p) => p.message.replace("signal: omp-merge-", "")) : [];
if (left.join(",") !== scenario.left.join(",")) throw new Error(`${process.env.SCENARIO}: handoff kept [${left}], expected [${scenario.left}]`);
process.exit(0);
EOF
)
    status=$?
    expect_code 0 "$status" "omp watch extension merged wakes ($scenario): $out"
    [ -z "$out" ] || fail "omp watch extension merged wakes test printed output ($scenario): $out"
  done
  pass ".omp watch extension: every wake omp merged into one message is consumed, and a message without a wake's full text consumes nothing"
}

# The mirror extension's stub writer records each stdin payload, one JSON line
# per call, after a short delay so an out-of-order queue would show.
install_mirror_writer_stub() {  # <repo>
  cat > "$1/bin/fm-host-mirror.sh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "hook omp" ] || exit 64
sleep 0.15
{ cat; printf '\n'; } >> "${FM_MIRROR_LOG:?}"
SH
  chmod +x "$1/bin/fm-host-mirror.sh"
}

# Drive the mirror extension over a fake omp API. $1 names the scenario the
# node body below runs; the body gets `bind`, `say`, `rows`, and `sleep`.
run_mirror_scenario() {  # <name> <paseo|terminal> <lock-wait-ms>
  local name=$1 host=$2 repo home log
  repo="$TMP_ROOT/mirror-$name/repo"; home="$TMP_ROOT/mirror-$name/home"; log="$TMP_ROOT/mirror-$name/mirror.log"
  install_omp_extension_fixture "$repo"
  install_mirror_writer_stub "$repo"
  mkdir -p "$home/state"
  : > "$log"
  local env_paseo=()
  [ "$host" = paseo ] && env_paseo=(PASEO_AGENT_ID=00000000-0000-4000-8000-0000000000b1 PASEO_ARGV_MODE=rpc-ui)
  env "${env_paseo[@]}" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_MIRROR_LOG="$log" FM_OMP_MIRROR_LOCK_WAIT_MS="${3:-5000}" \
    EXT="$repo/.omp/extensions/fm-primary-omp-mirror.ts" MIRROR_LOG="$log" node --input-type=module 2>&1
}

mirror_prelude() { cat <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync } from "node:fs";
if (process.env.PASEO_ARGV_MODE) process.argv.push("--mode", process.env.PASEO_ARGV_MODE);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const own = () => writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const rows = () => readFileSync(process.env.MIRROR_LOG, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
const handlers = new Map();
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default({ on(e, h) { handlers.set(e, h); } });
const main = { agent: { kind: "main" } };
const input = (text, ctx = main, source = "rpc") => handlers.get("input")({ type: "input", text, source }, ctx);
const stop = (message, ctx = main, extra = {}) => handlers.get("session_stop")({ type: "session_stop", session_id: "S", turn_id: "T1", last_assistant_message: message, ...extra }, ctx);
const marker = (kind, id, body, extra = "") => `${body}\n\n<paseo-message kind="${kind}" message-id="${id}"${extra} length="${body.length}"/>`;
EOF
}

test_mirror_extension_on_paseo_records_only_the_captain() {
  local out status
  out=$({ mirror_prelude; cat <<'EOF'
own();
const sub = { agent: { kind: "sub" } };
const unmarked = await input("plain captain text");
if (unmarked !== undefined) throw new Error(`input must return nothing: ${JSON.stringify(unmarked)}`);
await input(marker("user-message", "u1", "marked captain"));
await input(marker("agent-message", "a1", "from another agent", ' source-agent-id="x"'));
await input(marker("agent-notification", "n1", "agent finished", ' source-agent-id="x" event="finished"'));
await input(marker("change-request-update", "c1", "pr updated", ' source-url="https://example.invalid/pr/1"'));
await input(marker("schedule", "z1", "scheduled fire"));
await input("text with a <paseo-message kind=\"agent-message\" broken marker");
await input("tail\n\n<paseo-message kind=\"user-message\" message-id=\"b1\" length=\"999\"/>");
await input(`${marker("agent-message", "a2", "peer")}\n\n${marker("user-message", "u2", "second captain")}`);
await input("typed from the composer", main, "interactive");
await input("extension-sourced text", main, "extension");
await input("sub-agent text", sub);
const result = await stop({ role: "assistant", content: [
  { type: "thinking", thinking: "private" },
  { type: "text", text: "first part" },
  { type: "toolCall", name: "bash" },
  { type: "text", text: "second part" },
] });
if (result !== undefined) throw new Error(`session_stop must return nothing: ${JSON.stringify(result)}`);
await stop({ role: "assistant", content: [{ type: "text", text: "sub reply" }] }, sub);
await stop({ role: "assistant", content: [{ type: "thinking", thinking: "only thinking" }] });
await sleep(1800);
const got = rows().map((r) => `${r.hook_event_name}|${r.id}|${r.text}`);
const want = [
  "input||plain captain text",
  "input|u1|marked captain",
  "input|u2|second captain",
  "input||typed from the composer",
  "session_stop|S:T1|first part\nsecond part",
];
if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error(`mirrored entries differ:\n${JSON.stringify(got)}\n${JSON.stringify(want)}`);
process.exit(0);
EOF
  } | run_mirror_scenario paseo paseo)
  status=$?
  expect_code 0 "$status" "omp mirror extension on Paseo: $out"
  [ -z "$out" ] || fail "omp mirror extension test printed output: $out"
  pass ".omp mirror extension: on Paseo only unmarked and user-message prompts reach the mirror, with the reply's text blocks, in order, and nothing is returned"
}

test_mirror_extension_on_a_terminal_records_text_verbatim() {
  local out status
  out=$({ mirror_prelude; cat <<'EOF'
own();
const text = marker("agent-message", "a1", "looks like a marker");
await input(text, main, "interactive");
await stop("plain string reply");
await sleep(800);
const got = rows();
if (got.length !== 2 || got[0].text !== text || got[0].id !== "" || got[1].text !== "plain string reply") {
  throw new Error(`a terminal omp must record text verbatim: ${JSON.stringify(got)}`);
}
process.exit(0);
EOF
  } | run_mirror_scenario terminal terminal)
  status=$?
  expect_code 0 "$status" "omp mirror extension in a terminal: $out"
  [ -z "$out" ] || fail "omp mirror extension terminal test printed output: $out"
  pass ".omp mirror extension: a terminal omp records marker-looking text verbatim"
}

test_mirror_extension_waits_for_the_lock_then_lands_in_order_or_drops() {
  local out status
  out=$({ mirror_prelude; cat <<'EOF'
// Raised before this process owns the lock: held, then landed in order.
await input("first before lock");
await stop("reply before lock");
await input("second before lock");
await sleep(600);
if (rows().length !== 0) throw new Error(`an entry was written before the lock was owned: ${JSON.stringify(rows())}`);
own();
await sleep(1800);
const got = rows().map((r) => r.text);
const want = ["first before lock", "reply before lock", "second before lock"];
if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error(`held entries must land once, in order: ${JSON.stringify(got)}`);
process.exit(0);
EOF
  } | run_mirror_scenario lock terminal 8000)
  status=$?
  expect_code 0 "$status" "omp mirror extension lock wait: $out"
  [ -z "$out" ] || fail "omp mirror lock-wait test printed output: $out"
  out=$({ mirror_prelude; cat <<'EOF'
// Never owned within the bound: dropped, and a later owned entry still lands.
await input("lost to the bound");
await sleep(1500);
own();
await input("kept after ownership");
await sleep(1000);
const got = rows().map((r) => r.text);
if (JSON.stringify(got) !== JSON.stringify(["kept after ownership"])) throw new Error(`the bounded wait must drop only the stale entry: ${JSON.stringify(got)}`);
process.exit(0);
EOF
  } | run_mirror_scenario lock-bound terminal 700)
  status=$?
  expect_code 0 "$status" "omp mirror extension lock bound: $out"
  [ -z "$out" ] || fail "omp mirror lock-bound test printed output: $out"
  pass ".omp mirror extension: entries raised before lock ownership land once, in order, after it, and are dropped after the bound"
}

test_mirror_extension_is_inert_for_a_task_worker() {
  local repo home log out status
  repo="$TMP_ROOT/mirror-task/repo"; home="$TMP_ROOT/mirror-task/home"; log="$TMP_ROOT/mirror-task/mirror.log"
  install_omp_extension_fixture "$repo"
  install_mirror_writer_stub "$repo"
  mkdir -p "$home/state"; : > "$log"
  out=$(FM_TASK_ID=some-task FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_MIRROR_LOG="$log" \
    EXT="$repo/.omp/extensions/fm-primary-omp-mirror.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync, readFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map();
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default({ on(e, h) { handlers.set(e, h); } });
if (handlers.size !== 0) throw new Error(`a task worker must register no handler: ${[...handlers.keys()]}`);
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp mirror extension in a task worker: $out"
  [ -z "$out" ] || fail "omp mirror task test printed output: $out"
  [ ! -s "$log" ] || fail "a task worker wrote the mirror"
  pass ".omp mirror extension: a task worker (FM_TASK_ID) registers nothing"
}

# Host mode and Paseo together: a branch-outcome close from the supervision
# host reaches an idle Paseo-hosted main as one hidden message that starts its own run.
test_watch_extension_delivers_a_host_branch_outcome_as_a_hidden_wake() {
  local repo home log out status
  repo="$TMP_ROOT/watch-host-paseo/repo"; home="$TMP_ROOT/watch-host-paseo/home"; log="$TMP_ROOT/watch-host-paseo/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/supervision-host"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'plain-arm=%s\n' "$$" >> "${FM_ARM_LOG:?}"
exit 1
SH
  cat > "$repo/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "$$" >> "${FM_ARM_LOG:?}"
if [ "$(grep -c '^host=' "$FM_ARM_LOG")" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  sleep 3
  printf 'signal: omp-host done\nsupervision-host: branch-outcome: 1 captain outcome recorded; drain BRANCH OUTCOMES\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=gen-2\n' "$$"
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh" "$repo/bin/fm-supervision-host.sh"
  out=$(PASEO_AGENT_ID=00000000-0000-4000-8000-0000000000c1 FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" \
    FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
process.argv.push("--mode", "rpc-ui");
const handlers = new Map(); let tool = null; const hidden = []; const visible = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { visible.push({ m, o }); return undefined; },
  sendMessage(m, o) { hidden.push({ m, o }); return undefined; },
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let idle = false;
const ctx = { isIdle: () => idle };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await handlers.get("session_start")({ type: "session_start" }, ctx);
await handlers.get("agent_start")({ type: "agent_start" }, ctx);
await tool.execute();
await sleep(5000);
if (hidden.length !== 0 || visible.length !== 0) throw new Error(`a host close reached a streaming main: ${JSON.stringify({ hidden, visible })}`);
idle = true;
await handlers.get("agent_end")({ type: "agent_end" }, ctx);
await sleep(800);
if (visible.length !== 0) throw new Error(`a Paseo-hosted host close must not be a visible follow-up: ${JSON.stringify(visible)}`);
if (hidden.length !== 1) throw new Error(`expected one hidden message, saw ${hidden.length}: ${JSON.stringify(hidden)}`);
const wake = hidden[0];
if (wake.m.customType !== "firstmate-watcher-wake" || wake.m.display !== false) throw new Error(`lost the hidden shape: ${JSON.stringify(wake.m)}`);
if (wake.o?.deliverAs !== "followUp" || wake.o?.triggerTurn !== true) throw new Error(`the close must start its own run: ${JSON.stringify(wake.o)}`);
for (const needle of ["signal: omp-host done", "supervision-host: branch-outcome: 1 captain outcome recorded"]) {
  if (!wake.m.content.includes(needle)) throw new Error(`the hidden wake lacks '${needle}': ${wake.m.content}`);
}
await handlers.get("message_start")({ type: "message_start", message: { role: "custom", customType: "firstmate-watcher-wake", content: wake.m.content } }, ctx);
await handlers.get("session_shutdown")({}, {});
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension host + Paseo: $out"
  [ -z "$out" ] || fail "omp host + Paseo test printed output: $out"
  pass ".omp watch extension: a supervision-host branch-outcome close reaches an idle Paseo-hosted main as one hidden run-starting message"
}

# --- 6b. Process-start autostart -------------------------------------------------
#
# A new omp process whose home records a direct report takes the session lock
# and starts the watcher at its first session_start, with no model turn, and
# does nothing else in any other state. Each scenario is its own node process
# because "first session_start of the process" is process state. The default
# variant stands a stub in for bin/fm-lock.sh; the real variant runs the real
# lock script beneath a node process named omp, so the lock owner it records
# must be the process the extension itself checks ownership against.

run_autostart_scenario() {  # <scenario> [fake|real]
  local scenario=$1 variant=${2:-fake} repo home log out status runner=node other="" f
  repo="$TMP_ROOT/autostart-$scenario-$variant/repo"; home="$TMP_ROOT/autostart-$scenario-$variant/home"
  log="$TMP_ROOT/autostart-$scenario-$variant/arm.log"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then exit 0; fi
printf 'arm-run\n' >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-%s\n' "$$" "$(grep -c '^arm-run' "$FM_ARM_LOG")"
if [ "$(grep -c '^arm-run' "$FM_ARM_LOG")" -eq 1 ] && [ "${FM_FAKE_ARM_WAKE:-0}" = 1 ]; then
  sleep 1
  printf 'signal: omp-autostart done\n'
  exit 0
fi
sleep 30
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  if [ "$variant" = real ]; then
    for f in "$ROOT"/bin/*; do
      [ -e "$repo/bin/${f##*/}" ] || ln -s "$f" "$repo/bin/${f##*/}"
    done
    mkdir -p "$TMP_ROOT/autostart-named"
    ln -sf "$(command -v node)" "$TMP_ROOT/autostart-named/omp"
    runner="$TMP_ROOT/autostart-named/omp"
  else
    cat > "$repo/bin/fm-lock.sh" <<'SH'
#!/usr/bin/env bash
printf 'lock-run\n' >> "${FM_ARM_LOG:?}"
[ "${FM_FAKE_LOCK_REFUSE:-0}" = 1 ] && exit 1
printf '%s\n' "$PPID" > "${FM_HOME:?}/state/.lock"
SH
    chmod +x "$repo/bin/fm-lock.sh"
  fi
  case "$scenario" in
    idle|later) ;;
    *) : > "$home/state/worker.meta" ;;
  esac
  case "$scenario" in
    held)
      sleep 60 &
      other=$!
      printf '%s\n' "$other" > "$home/state/.lock"
      ;;
    unverifiable) printf 'not-a-pid\n' > "$home/state/.lock" ;;
    stale)
      sleep 0 &
      other=$!
      wait "$other"
      printf '%s\n' "$other" > "$home/state/.lock"
      ;;
    afk) : > "$home/state/.afk" ;;
  esac
  out=$(env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" \
    FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
    FM_FAKE_ARM_WAKE=1 FM_FAKE_LOCK_REFUSE="$([ "$scenario" = refused ] && echo 1 || echo 0)" \
    SCENARIO="$scenario" VARIANT="$variant" EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" "$runner" --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
const { FM_HOME: home, FM_ARM_LOG: log, SCENARIO: scenario, VARIANT: variant } = process.env;
const lockFile = `${home}/state/.lock`;
const rows = () => (existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean) : []);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async (done, ms = 8000) => {
  for (let waited = 0; waited < ms; waited += 50) {
    if (done()) return true;
    await sleep(50);
  }
  return false;
};
const handlers = new Map(); let tool = null; const sent = [];
const pi = {
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; },
};
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const start = () => handlers.get("session_start")({ type: "session_start" }, {});
// Long enough for a wrongly started lock script and arm to have run.
const settle = () => sleep(700);
const expectRows = (want, why) => {
  const got = rows().join(",");
  if (got !== want) throw new Error(`${why}: expected [${want}], saw [${got}]`);
};
const lockOwner = () => readFileSync(lockFile, "utf8").split("\n")[0];
if (scenario === "fresh" || scenario === "stale") {
  const staleLock = scenario === "stale" ? lockOwner() : "";
  await start();
  if (!(await until(() => rows().includes("arm-run")))) throw new Error(`no autostart: ${rows()}`);
  if (lockOwner() !== String(process.pid)) throw new Error(`the lock must name this process, saw ${lockOwner()}`);
  if (staleLock && lockOwner() === staleLock) throw new Error("a dead owner's lock was not reclaimed");
  if (variant === "real") {
    if (rows()[0] !== "arm-run") throw new Error(`the real lock script must precede the arm: ${rows()}`);
    if (existsSync(`${home}/state/.session-start-complete`)) throw new Error("taking the lock must not record a completed startup");
  } else if (rows()[0] !== "lock-run") {
    throw new Error(`the lock must be taken before the arm: ${rows()}`);
  }
  // Main's first turn finds the watcher already armed: its one call is the ownership no-op.
  const again = (await tool.execute()).content[0].text;
  if (!/^watcher: unchanged - omp extension already owns an arm child/.test(again)) throw new Error(`first-turn arm was not a no-op: ${again}`);
  // A wake raised before any captain message reaches main as one follow-up.
  if (!(await until(() => sent.length === 1))) throw new Error(`the wake never reached main: ${JSON.stringify(sent)}`);
  if (!sent[0].m.includes("FIRSTMATE WATCHER WAKE: signal: omp-autostart done")) throw new Error(`unexpected wake: ${sent[0].m}`);
  if (sent[0].o?.deliverAs !== "followUp") throw new Error("the wake must be an ordinary follow-up");
  await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: sent[0].m }, {});
  await handlers.get("session_shutdown")({}, {});
} else if (scenario === "idle") {
  await start();
  await settle();
  expectRows("", "an idle restart started the lock script or the watcher");
  if (existsSync(lockFile)) throw new Error("an idle restart took the lock");
  // The first-turn path is unchanged: main takes the lock, then its one call arms.
  writeFileSync(lockFile, `${process.pid}\n`);
  const first = (await tool.execute()).content[0].text;
  if (!/^watcher: started omp extension arm child 1;/.test(first)) throw new Error(`first-turn arm did not start: ${first}`);
  await handlers.get("session_shutdown")({}, {});
} else if (scenario === "held" || scenario === "unverifiable" || scenario === "afk" || scenario === "refused") {
  const before = existsSync(lockFile) ? readFileSync(lockFile, "utf8") : "";
  await start();
  await settle();
  expectRows(scenario === "refused" ? "lock-run" : "", `${scenario} must not autostart a watcher`);
  if ((existsSync(lockFile) ? readFileSync(lockFile, "utf8") : "") !== before) throw new Error(`${scenario} changed the lock`);
} else if (scenario === "later") {
  await start();
  await settle();
  expectRows("", "an idle first start autostarted");
  writeFileSync(`${home}/state/worker.meta`, "");
  await start();
  await settle();
  expectRows("", "a reconnect's session_start autostarted");
  await handlers.get("session_shutdown")({}, {});
  await start();
  await settle();
  expectRows("", "a replacement session's session_start autostarted");
  if (existsSync(lockFile)) throw new Error("a later session_start took the lock");
} else {
  throw new Error(`unknown scenario ${scenario}`);
}
process.exit(0);
EOF
)
  status=$?
  [ -z "$other" ] || kill "$other" 2>/dev/null || true
  expect_code 0 "$status" "omp watch autostart ($scenario, $variant): $out"
  [ -z "$out" ] || fail "omp watch autostart ($scenario, $variant) printed output: $out"
}

test_watch_extension_autostarts_when_workers_run() {
  run_autostart_scenario fresh fake
  run_autostart_scenario stale fake
  pass ".omp watch extension: a new process with a recorded worker takes the lock and arms at session_start, and its wake reaches main with no captain message"
}

test_watch_extension_autostart_takes_the_real_lock_as_this_process() {
  run_autostart_scenario fresh real
  run_autostart_scenario stale real
  pass ".omp watch extension: the real bin/fm-lock.sh, run as the process's child, records the omp process as owner and leaves startup incomplete"
}

test_watch_extension_autostart_stands_down_when_unsafe_or_idle() {
  local scenario
  for scenario in idle held unverifiable afk refused later; do
    run_autostart_scenario "$scenario" fake
  done
  pass ".omp watch extension: no worker, a live or unreadable lock holder, an away daemon, a refused lock, or a later session_start leaves the first-turn path alone"
}

test_detection_anchored_name_and_marker_precedence
test_lock_identity_and_liveness_classification
test_bun_package_omp_identity_unit_shapes
test_bun_package_omp_is_identified_and_owns_the_lock
test_spawn_launch_line_and_worker_wiring
test_spawn_model_validation_scoped_to_listed_providers
test_secondmate_launch_relies_on_discovery
test_secondmate_config_pinned_model_is_validated
test_secondmate_omp_profile_pin
test_secondmate_omp_profile_absent_or_foreign_adds_nothing
test_secondmate_omp_profile_malformed_refuses
test_busy_extension_lifecycle
test_control_composer_and_model_tables
test_ownership_proof_is_omp_keyed
test_turnend_guard_extension_compels_one_continuation
test_watch_extension_arms_and_delivers
test_watch_extension_delivers_through_orca_chat accept
test_watch_extension_delivers_through_orca_chat stale
test_watch_extension_delivers_through_orca_chat broken
test_watch_extension_delivers_through_orca_chat terminal
test_watch_extension_delivers_hidden_paseo_wakes
test_watch_extension_survives_subagent_session
test_watch_extension_autostarts_when_workers_run
test_watch_extension_autostart_takes_the_real_lock_as_this_process
test_watch_extension_autostart_stands_down_when_unsafe_or_idle
test_watch_extension_runs_the_supervision_host
test_watch_extension_runs_the_supervision_host quiet
test_watch_extension_keeps_the_arm_without_the_file_or_with_off
test_watch_extension_replays_a_host_only_boundary_across_replacement
test_watch_extension_delivers_a_split_host_close_whole
test_watch_extension_consumes_wakes_merged_into_one_message
test_mirror_extension_on_paseo_records_only_the_captain
test_mirror_extension_on_a_terminal_records_text_verbatim
test_mirror_extension_waits_for_the_lock_then_lands_in_order_or_drops
test_mirror_extension_is_inert_for_a_task_worker
test_watch_extension_delivers_a_host_branch_outcome_as_a_hidden_wake
