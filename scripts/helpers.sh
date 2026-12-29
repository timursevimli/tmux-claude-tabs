# shellcheck shell=bash
# Shared helpers for the navigator scripts (the hook stays self-contained on
# purpose — it is the hot path and must not pay for a source).

get_tmux_option() { # get_tmux_option <name> <default>
	local v
	v="$(tmux show -gqv "$1" 2>/dev/null)"
	[ -n "$v" ] && printf '%s\n' "$v" || printf '%s\n' "$2"
}

history_file() {
	printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/tmux-claude-tabs/history.tsv"
}

supervisor_dir() {
	# Claude Code's supervisor publishes one JSON file per live session here
	# (pid, sessionId, status, statusUpdatedAt, cwd, and on recent versions the
	# tmux pane). Reading it costs ~0.03ms per file against 350ms-4.3s for
	# `claude agents --json` — same truth, three orders of magnitude cheaper.
	# CLAUDE_TABS_SUPERVISOR_DIR exists for tests.
	printf '%s\n' "${CLAUDE_TABS_SUPERVISOR_DIR:-$HOME/.claude/sessions}"
}

# The session's name from its transcript: the last /rename, else the agent
# name, else the AI title. Same as transcript_title in hooks/claude-tabs.sh,
# which sources nothing — keep the two in step.
transcript_title() { # transcript_title <transcript.jsonl>
	[ -f "${1:-}" ] || return 0
	LC_ALL=C grep -a -E '"type":"(custom-title|agent-name|ai-title)"' "$1" 2>/dev/null |
		LC_ALL=C awk '
			match($0, /"(customTitle|agentName|aiTitle)":"([^"\\]|\\.)*"/) {
				s = substr($0, RSTART, RLENGTH); k = s
				sub(/":".*/, "", k); sub(/^"/, "", k)
				sub(/^"[A-Za-z]*":"/, "", s); sub(/"$/, "", s)
				gsub(/\\"/, "\"", s); gsub(/\\\\/, "\\", s)
				t[k] = s
			}
			END { print (t["customTitle"] != "" ? t["customTitle"] : t["agentName"] != "" ? t["agentName"] : t["aiTitle"]) }'
}

history_spool() {
	# One file per ended session. Append = create, forget = rm, prune = rm —
	# every operation is atomic on its own, so unlike the old single-file TSV
	# there is no writer to race and no lock to hold.
	printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/tmux-claude-tabs/ended"
}

# Our state directory holds the paths of every project you have run Claude in,
# and the transcript paths that go with them. Create it — and every parent we
# create on the way — readable only by its owner. The umask is set in a
# subshell so nothing else in this process inherits it.
priv_mkdir() { # priv_mkdir <dir>
	(umask 077; mkdir -p "$1") 2>/dev/null
}

# One process table, so a pid can be checked for IDENTITY and not merely for
# existence. `kill -0` only says "some process has this number": a Claude
# killed with SIGKILL leaves its session file behind, the OS reuses the pid,
# and that file then badged a pane for a session that no longer exists.
#
# The session file carries startedAt as an epoch — no timezone to get wrong,
# unlike its procStart, which is a local-looking string written in UTC. A
# process that started more than a couple of minutes after the record did is
# a recycled number, not the same process.
proc_start_table() { # -> "<pid>=<epoch> <pid>=<epoch> ..."
	local now
	now="$(date +%s)"
	ps -Ao pid=,etime= 2>/dev/null | awk -v now="$now" '
		{
			n = split($2, a, /[-:]/)
			s = a[n]
			if (n >= 2) s += a[n - 1] * 60
			if (n >= 3) s += a[n - 2] * 3600
			if (n >= 4) s += a[n - 3] * 86400
			printf "%s=%d ", $1, now - s
		}'
}

same_process() { # same_process <table> <pid> <startedAt-epoch-seconds>
	local entry started delta
	case "$3" in '' | *[!0-9]*) return 0 ;; esac   # no claim to check
	entry="${1##* $2=}"
	[ "$entry" != "$1" ] || return 0               # pid not in the table
	started="${entry%% *}"
	case "$started" in '' | *[!0-9]*) return 0 ;; esac
	# One-sided: a recycled pid always started AFTER the stale record. Claude Code
	# restarting itself in place keeps its pid and writes a newer startedAt.
	delta=$((started - $3))
	[ "$delta" -le 120 ]
}

# Epoch milliseconds -> seconds, or failure. Two traps live here. A leading
# zero made bash read an all-digit string as octal, and "08"/"09" are not
# octal: the arithmetic failed, and inside a `for f in *.json` loop that
# aborted the whole collection, so every session after the offending file
# silently vanished from the navigator. And an absurd value — a torn read, a
# clock in 1970, a number from another unit — produced a confident wrong age
# rather than an honest "unknown". Force base ten, and require a width that a
# real epoch-ms value has.
epoch_ms() { # epoch_ms <digits>  → seconds on stdout, non-zero if implausible
	case "$1" in
	'' | *[!0-9]*) return 1 ;;
	esac
	case "${#1}" in
	12 | 13 | 14 | 15) printf '%s' "$(( 10#$1 / 1000 ))" ;;
	*) return 1 ;;
	esac
}

# `navigator.sh trace on` used to record hook invocations only, so in the
# DEFAULT hookless mode it produced an empty log — which reads as "nothing is
# firing", the opposite of the truth, exactly when someone is trying to work
# out why a badge will not settle. The hook keeps its own copy of this gate
# (a bare stat on the per-tool-call hot path); this one serves the poller.
trace_line() { # trace_line <source> <what>
	_td="${XDG_DATA_HOME:-$HOME/.local/share}/tmux-claude-tabs"
	[ -f "$_td/trace" ] || return 0
	[ -n "$(find "$_td/trace.log" -size +2048k 2>/dev/null)" ] &&
		mv -f "$_td/trace.log" "$_td/trace.log.1" 2>/dev/null
	printf '%s\t%s\tpoll\t%s\t%s\n' "$(date '+%H:%M:%S')" "$1" \
		"${TMUX_PANE:-none}" "$2" >>"$_td/trace.log" 2>/dev/null
	return 0
}

# tmux re-runs automatic-rename only when a pane prints something, so an idle
# Claude window kept its old name after the format or its session name
# changed. Setting the option re-runs it now. Only windows that inherit it:
# the value is set on the window and removed again, so a window with its own
# setting (renamed by hand: off) is never touched.
rename_windows() { # rename_windows [pane-or-window...] — none: every window
	local w on
	if [ "$#" -eq 0 ]; then
		set -- $(tmux list-windows -a -F '#{window_id}' 2>/dev/null)
	fi
	for w in "$@"; do
		on="$(tmux display -p -t "$w" '#{automatic-rename}' 2>/dev/null)"
		[ "$on" = 1 ] && [ -z "$(tmux show -wqv -t "$w" automatic-rename 2>/dev/null)" ] || continue
		tmux set -w -t "$w" automatic-rename on \; set -wu -t "$w" automatic-rename 2>/dev/null
	done
	return 0
}

# --- Codex and OpenCode -----------------------------------------------------
# Neither publishes session files the way Claude Code does, so their sessions
# are recorded here in the same shape, plus "agent", and everything downstream
# reads both directories alike. OpenCode's records come from opencode/tui.js,
# Codex's from codex_scan below.
agent_dir() {
	printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/tmux-claude-tabs/agents"
}

# Codex says what it is doing in its pane title: a spinner while a turn runs,
# "[ ! ] Action Required" (blinking to "[ . ]") while it is blocked. Its hooks
# cannot be used for this: they run in a daemon shared by every Codex, whose
# $TMUX_PANE is the pane that happened to start it (measured on 0.179: a
# session in %4 reported %1). npm installs run under node, hence that name.
CODEX_FILTER='#{m/r:^(codex|node),#{pane_current_command}}'
CODEX_FMT="#{pane_id}	#{pane_tty}	#{session_name}:#{window_id}.#{pane_id}	=#{pane_current_path}	#{pane_title}"

# pane→pid answers, kept for the life of the process so that a quiet poll tick
# runs no `ps`: "|<pane>=<pid> <thread-id>|", or "|<pane>=- <title>|" for a
# node pane that is not Codex, asked again when its title changes.
_codex_pids="|"
_codex_pid() { # _codex_pid <pane> <tty> <title> — sets cx_pid, cx_sid
	local hit=""
	cx_pid=""; cx_sid=""
	case "$_codex_pids" in *"|$1="*) hit="${_codex_pids#*"|$1="}"; hit="${hit%%|*}" ;; esac
	[ "$hit" = "- ${3//|/}" ] && return 1
	if [ -z "$hit" ] || [ "${hit%% *}" = - ] || ! kill -0 "${hit%% *}" 2>/dev/null; then
		_codex_pids="${_codex_pids/"|$1=$hit|"/|}"
		# This tty only: every process's args took 90ms, for each Codex, on each
		# navigator refresh.
		hit="$(ps -o pid=,tty=,args= -t "${2#/dev/}" 2>/dev/null | awk -v t="${2#/dev/}" '
			$2 == t {
				n = split($3, a, "/")
				if (a[n] !~ /^codex(-(x86_64|aarch64).*)?$/) next
				if ($4 ~ /^(exec|e|app-server|exec-server|mcp|sandbox|debug)$/) next
				print $1, ($4 == "resume" && $5 ~ /^[0-9a-f-]+$/ && length($5) == 36 ? $5 : "")
				exit
			}')"
		[ -n "$hit" ] || hit="- ${3//|/}"
		_codex_pids="$_codex_pids$1=$hit|"
		[ "${hit%% *}" != - ] || return 1
	fi
	cx_pid="${hit%% *}"; cx_sid="${hit#* }"
}

codex_scan() { # codex_scan <list-panes output in CODEX_FMT> — refresh the records
	local dir f pid pane tty loc cwd title status name s head old upd started
	dir="$(agent_dir)"
	for f in "$dir"/*.json; do
		[ -f "$f" ] || continue
		pid="${f##*/}"; pid="${pid%.json}"
		kill -0 "$pid" 2>/dev/null || rm -f "$f"
	done
	[ -n "$1" ] || return 0
	[ -d "$dir" ] || priv_mkdir "$dir"
	while IFS='	' read -r pane tty loc cwd title; do
		_codex_pid "$pane" "$tty" "$title" || continue
		old=""
		[ -f "$dir/$cx_pid.json" ] && IFS= read -r old <"$dir/$cx_pid.json"
		status=idle; name="$title"
		case "$title" in
		*'[ '?' ] Action Required'*)
			status=waiting
			name="${title#*Action Required}"; name="${name# | }"
			;;
		*)
			for s in ⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏; do
				case " $title " in *" $s "*) status=busy; name="${title/"$s"/}"; name="${name# }"; break ;; esac
			done
			;;
		esac
		started="${old#*\"startedAt\":}"; started="${started%%,*}"
		upd="${old#*\"statusUpdatedAt\":}"; upd="${upd%\}}"
		# The spinner also covers MCP start-up, before there is a thread to name:
		# not a turn, and its end must not be announced as one.
		case "$status:$name" in
		busy:*' | '*) ;;
		busy:*) [ -n "$old" ] && [ "$(($(date +%s) - started / 1000))" -ge 30 ] || status=idle ;;
		esac
		name="${name%% | *}"
		# The readers cut a value at the next quote.
		name="${name//\\/}"; name="${name//\"/}"
		cwd="${cwd#=}"; cwd="${cwd//\\/}"; cwd="${cwd//\"/}"
		head="{\"pid\":$cx_pid,\"sessionId\":\"$cx_sid\",\"cwd\":\"$cwd\",\"kind\":\"interactive\",\"agent\":\"codex\",\"status\":\"$status\",\"tmux\":\"$loc\",\"name\":\"$name\","
		case "$old" in "$head"*) continue ;; esac
		s="$(date +%s)000"
		[ -n "$old" ] || started="$s"
		case "$old" in *"\"status\":\"$status\""*) ;; *) upd="$s" ;; esac
		printf '%s"startedAt":%s,"statusUpdatedAt":%s}\n' "$head" "$started" "$upd" \
			>"$dir/.$cx_pid.$$" 2>/dev/null && mv -f "$dir/.$cx_pid.$$" "$dir/$cx_pid.json"
	done <<-EOF
		$1
	EOF
	return 0
}

# The thread id of a Codex that has just ended. It is in no title, so: the
# "codex resume <id>" line Codex prints on its way out, else (killed, or the
# pane went with it) the thread of that name and directory written to last.
codex_ended_id() { # codex_ended_id <pane> <name> <cwd>
	local id home f best=""
	id="$(tmux capture-pane -p -J -S -200 -t "$1" 2>/dev/null |
		sed -n 's/.*codex resume \([0-9a-f-]\{36\}\).*/\1/p' | tail -1)"
	# Already filed: the line an earlier Codex left in this pane.
	[ -n "$id" ] && [ -f "$(history_spool)/$id" ] && id=""
	if [ -z "$id" ] && [ -n "$2" ]; then
		home="${CODEX_HOME:-$HOME/.codex}"
		for id in $(CT_N="$2" awk '
			BEGIN { n = ENVIRON["CT_N"]; cut = sub(/(\.\.\.|…)$/, "", n) }
			{
				i = index($0, "\"thread_name\":\"" n)
				if (!i || !match($0, /"id":"[0-9a-f-]+"/)) next
				if (!cut && substr($0, i + 15 + length(n), 1) != "\"") next
				print substr($0, RSTART + 6, RLENGTH - 7)
			}' "$home/session_index.jsonl" 2>/dev/null | sort -u); do
			f="$(codex_transcript "$id")"
			[ -f "$f" ] && head -1 "$f" | grep -qF "\"cwd\":\"$3\"" || continue
			[ -z "$best" ] || [ "$f" -nt "$best" ] && best="$f"
		done
		id="${best%.jsonl}"; id="${id: -36}"
	fi
	printf '%s' "$id"
}

codex_transcript() { # codex_transcript <thread-id>
	ls "${CODEX_HOME:-$HOME/.codex}"/sessions/*/*/*/rollout-*"$1".jsonl 2>/dev/null | head -1
}
