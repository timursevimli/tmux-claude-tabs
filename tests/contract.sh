#!/usr/bin/env bash
# Contract check against the REAL ~/.claude/sessions on this machine: does the
# current Claude Code still write files our fast path can parse? Run after a
# Claude update; regression.sh covers logic, this covers the undocumented
# format assumption. Exit 0 = fine (or nothing to check), 1 = format drifted.
# Codex and OpenCode are read through undocumented surfaces too, so the same
# question is put to them: run it after their updates as well.
set -u
rc=0

# Codex: scripts/helpers.sh reads its pane title and its parting line. Every
# string it looks for has to be in the installed binary; behind an npm install
# that is not the `codex` on PATH, which is a node script.
codex="$(command -v codex 2>/dev/null)" && codex="$(readlink -f "$codex")"
if [ -n "$codex" ] && [ "$(head -c 2 "$codex")" = '#!' ]; then
	codex="$(find "${codex%/*}/../.." -type f -path '*vendor*' -name codex 2>/dev/null | head -1)"
fi
if [ -n "$codex" ]; then
	missing=""
	for s in '[ ! ] Action Required' '[ . ] Action Required' '⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' 'codex resume ' 'session_index.jsonl'; do
		LC_ALL=C grep -aqF -- "$s" "$codex" || missing="$missing \"$s\""
	done
	if [ -z "$missing" ]; then
		echo "contract: codex still has every string its badges are read from"
	else
		echo "contract: CODEX DRIFT — not in the binary any more:$missing; see codex_scan in scripts/helpers.sh" >&2
		rc=1
	fi
else
	echo "contract: no codex binary found (nothing to check)"
fi

# OpenCode: opencode/tui.js calls its plugin API, and an API that moved shows
# as an open OpenCode that publishes no record.
ext="${XDG_DATA_HOME:-$HOME/.local/share}/tmux-claude-tabs/agents"
total=0; parsed=0
for pane in $(tmux list-panes -a -f '#{m:opencode*,#{pane_current_command}}' -F '#{pane_id}' 2>/dev/null); do
	total=$((total + 1))
	grep -qs "\"status\":\"[a-z]*\".*\"agent\":\"opencode\".*\.$pane\"" "$ext"/*.json && parsed=$((parsed + 1))
done
if [ ! -e "${OPENCODE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode}/plugins/tmux-claude-tabs/tui.js" ]; then
	echo "contract: OpenCode plugin not linked (nothing to check)"
elif [ "$total" -eq 0 ]; then
	echo "contract: no OpenCode open in this tmux (nothing to check)"
else
	echo "contract: $parsed of $total open OpenCode publish a record"
	if [ "$parsed" -lt "$total" ]; then
		echo "contract: OPENCODE DRIFT — restart the silent one; if it stays silent, opencode/tui.js no longer fits its plugin API (v2 only)" >&2
		rc=1
	fi
fi

sup="${CLAUDE_TABS_SUPERVISOR_DIR:-$HOME/.claude/sessions}"
ls "$sup"/*.json >/dev/null 2>&1 || { echo "contract: no supervisor files (nothing to check)"; exit "$rc"; }
total=0; parsed=0; bg=0
for f in "$sup"/*.json; do
	[ -f "$f" ] || continue
	total=$((total + 1))
	row="$(cat "$f" 2>/dev/null)"
	# Both kinds matter: a background task is its own session, and dropping
	# those is what once left a pane reading "done" while one was running.
	case "$row" in
	*'"kind":"interactive"'*) ;;
	*'"kind":"bg"'*) bg=$((bg + 1)) ;;
	*) continue ;;
	esac
	pid="${row#*\"pid\":}"; pid="${pid%%[,\}]*}"
	st="${row#*\"status\":\"}"; st="${st%%\"*}"
	case "$pid" in *[!0-9]*) continue ;; esac
	[ -n "$st" ] && [ "$st" != "$row" ] || continue
	parsed=$((parsed + 1))
done
echo "contract: $parsed parsable sessions ($bg of them background) out of $total files"
if [ "$total" -gt 0 ] && [ "$parsed" -eq 0 ]; then
	echo "contract: FORMAT DRIFT — files exist but none parse; the plugin is on the CLI slow path" >&2
	exit 1
fi
exit "$rc"
