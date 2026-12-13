#!/usr/bin/env bash
# bin/fm-worker-hidden-lib.sh - per-project hidden skills and MCP servers for omp workers.
#
# Sourced by bin/fm-spawn.sh for the paseo-agent backend. The captain's private
# lists live in config/worker-hidden-skills/ (docs/paseo-agent-backend.md owns
# the user-facing contract):
#   _all.txt         applies to every project
#   <project>.txt    applies to one project, after _all.txt
# One entry per line; `#` starts a comment. An entry is
#   <skill>          hide that skill
#   show: <skill>    undo a hide from an earlier line
#   mcp: a,b         the only MCP servers the worker may start (last line wins)
# A project file is named after the project directory's basename, or that name
# lowercased with spaces turned into dashes (the data/projects.md spelling).
# A missing project file leaves only _all.txt; a missing directory means no
# trimming at all.
#
# fm_worker_hidden_overlay <config-dir> <project-dir> <out-file> writes an omp
# config overlay (skills.ignoredSkills, mcp.allowedServers) that omp reads from
# PI_CONFIG_FILES for that one process. Exit 0 wrote it, 2 no list directory,
# 1 an unusable entry (named on stderr).

fm_worker_hidden_overlay() {  # <config-dir> <project-dir> <out-file>
  local dir=$1/worker-hidden-skills proj name norm f
  local -a files=()
  [ -d "$dir" ] || return 2
  proj=${2%/}
  name=${proj##*/}
  norm=$(printf '%s' "$name" | tr '[:upper:] ' '[:lower:]-')
  [ ! -f "$dir/_all.txt" ] || files+=("$dir/_all.txt")
  for f in "$name" "$norm"; do
    [ -n "$f" ] && [ -f "$dir/$f.txt" ] && { files+=("$dir/$f.txt"); break; }
  done
  [ "${#files[@]}" -gt 0 ] || return 2
  awk '
    function bad(msg) { print "error: " FILENAME ":" FNR ": " msg > "/dev/stderr"; failed = 1; exit 1 }
    function ok(n) { return n ~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/ }
    { sub(/#.*/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
    $0 == "" { next }
    /^show:/ { n = $0; sub(/^show:[ \t]*/, "", n); if (!ok(n)) bad("invalid skill name \"" n "\""); delete hide[n]; next }
    /^mcp:/ {
      n = $0; sub(/^mcp:[ \t]*/, "", n); gsub(/[ \t]/, "", n)
      if (n == "") bad("empty mcp list")
      m = split(n, parts, ","); for (i = 1; i <= m; i++) if (!ok(parts[i])) bad("invalid MCP server name \"" parts[i] "\"")
      mcp = n; next
    }
    { if (!ok($0)) bad("invalid skill name \"" $0 "\""); if (!($0 in hide)) order[++cnt] = $0; hide[$0] = 1 }
    END {
      if (failed) exit 1
      print "skills:"
      printf "  ignoredSkills: ["
      k = 0
      for (i = 1; i <= cnt; i++) if (order[i] in hide) printf "%s\"%s\"", (k++ ? ", " : ""), order[i]
      print "]"
      if (mcp != "") {
        m = split(mcp, parts, ",")
        printf "mcp:\n  allowedServers: ["
        for (i = 1; i <= m; i++) printf "%s\"%s\"", (i > 1 ? ", " : ""), parts[i]
        print "]"
      }
    }
  ' "${files[@]}" >"$3" || { rm -f "$3"; return 1; }
}
