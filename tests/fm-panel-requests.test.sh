#!/usr/bin/env bash
# Panel requests reach firstmate through the watcher's real wake queue and the
# drain's PANEL REQUESTS section on an isolated home with no worker running.
# No endpoint, harness process, model call, or remote host is needed.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-panel-requests)
export FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"
mkdir -p "$FM_STATE_OVERRIDE" "$FM_CONFIG_OVERRIDE"
# Keep the supervision host's BRANCH OUTCOMES section out of this drain.
: > "$FM_CONFIG_OVERRIDE/supervision-host-off"
# shellcheck source=bin/fm-watch.sh
. "$ROOT/bin/fm-watch.sh"

DIR="$STATE/panel-requests"

count_wakes() {
  if [ -f "$FM_WAKE_QUEUE" ]; then grep -c 'panel-request:' "$FM_WAKE_QUEUE" || true; else printf 0; fi
}

drain() { "$ROOT/bin/fm-wake-drain.sh" "$@" 2>&1; }

OUT=

test_empty_channel() {
  panel_requests_tick
  [ -d "$DIR/handled" ] || fail "watcher did not create the panel request channel"
  [ "$(count_wakes)" = 0 ] && [ -z "$PANEL_REQUEST_WAKE" ] || fail "empty channel queued a wake"
  pass "watcher creates the channel and stays quiet while it is empty"
}

test_request_wakes_once() {
  printf '{"kind":"refresh-topic","subject":"topic-a","text":"","at":1}' > "$DIR/1-a.json"
  printf '{"kind":"answer","subject":"q-7","text":"use REST","at":2}' > "$DIR/2-b.json"
  panel_requests_tick
  [ "$(count_wakes)" = 2 ] || fail "two requests did not queue two wakes"
  [ "$PANEL_REQUEST_WAKE" = 'check: panel requests pending: 2 new' ] \
    || fail "unexpected watcher reason: $PANEL_REQUEST_WAKE"
  panel_requests_tick
  [ "$(count_wakes)" = 2 ] && [ -z "$PANEL_REQUEST_WAKE" ] || fail "a queued request woke again"
  pass "each pending request wakes once with no worker running"
}

test_drain_presents_requests() {
  OUT=$(drain)
  printf '%s\n' "$OUT" | grep -F 'check: panel request 1-a.json' >/dev/null || fail "drain lost the wake row: $OUT"
  printf '%s\n' "$OUT" | grep -F 'PANEL REQUESTS' >/dev/null || fail "no PANEL REQUESTS section: $OUT"
  printf '%s\n' "$OUT" | grep -F 'reply only "Refreshed."' >/dev/null || fail "reply rule missing: $OUT"
  printf '%s\n' "$OUT" | grep -F -- '- kind=answer subject=q-7 text=use REST' >/dev/null || fail "answer body missing: $OUT"
  printf '%s\n' "$OUT" | grep -F "ack: mv $DIR/1-a.json $DIR/handled/" >/dev/null || fail "ack command missing: $OUT"
  pass "drain presents each request's kind, subject, text, and exact ack"
}

test_handled_requests_stay_quiet() {
  local ack out
  ack=$(printf '%s\n' "$OUT" | sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p')
  mv "$DIR/1-a.json" "$DIR/2-b.json" "$DIR/handled/"
  # shellcheck disable=SC2086 # The printed acknowledgement is word-split on purpose.
  drain $ack >/dev/null || fail "printed acknowledgement failed"
  out=$(drain)
  if printf '%s\n' "$out" | grep -F 'PANEL REQUESTS' >/dev/null; then fail "handled requests reprinted: $out"; fi
  panel_requests_tick
  [ -z "$PANEL_REQUEST_WAKE" ] || fail "handled requests woke again"
  pass "moving a request into handled/ acknowledges it"
}

fm_test_run test_empty_channel test_request_wakes_once test_drain_presents_requests \
  test_handled_requests_stay_quiet
