# Filter the navigator's 16-field rows. The first four columns are temporary
# sort keys: header first, newest first, name, then the original input order.
BEGIN {
	FS = OFS = "\t"
	split("All Claude Codex OpenCode", agents, " ")
	split("All Live Waiting History", states, " ")
	split("Priority Recent Name", sorts, " ")
	root = ENVIRON["CLAUDE_TABS_PROJECT"]
	cols = ENVIRON["FZF_COLUMNS"] + 0
	if (!cols) cols = ENVIRON["CLAUDE_TABS_COLUMNS"] + 0
	if (!cols) cols = 100
	bold = "\033[1m"; active = "\033[1;33m"
	key = "\033[96m"; muted = "\033[90m"; reset = "\033[0m"
}

# --with-nth=6,7,8 also applies to these two non-selectable rows.
function header(line, text) {
	print 0, 0, "-", line, "\t\t\t\t\t" text
}

# Keep each key directly under its current value. Pad the ASCII parts
# before styling so the columns stay put across colours and UTF-8 locales.
function column(width, label, value, changed, shortcut, target) {
	current = current label ": " (changed ? active : bold) \
		sprintf("%-*s", width - length(label) - 2, value) reset
	hints = hints key shortcut reset muted " → " \
		sprintf("%-*s", width - length(shortcut) - 3, target) reset
}

function breakdown(shortcut, options, counts, choice,    i, item, text) {
	text = key sprintf("%-11s", shortcut) reset
	for (i = 1; i <= 4; i++) {
		item = options[i] " " (counts[i] + 0)
		text = text (i == choice ? bold "[" item "]" reset : item) "  "
	}
	return text
}

NF == 16 {
	if (here && $5 != root && !(tree && index($5, root "/") == 1)) next
	live = $2 != "hist"
	waiting = live && ($9 == "wait" || $9 == "plan" || $9 == "error")
	matchState = state == 1 || (state == 2 && live) || (state == 3 && waiting) || (state == 4 && !live)
	matchAgent = agent == 1 || $16 == tolower(agents[agent])

	# Each count answers "how many would I see if I chose this option?"
	if (matchState) {
		ac[1]++
		for (i = 2; i <= 4; i++) if ($16 == tolower(agents[i])) ac[i]++
	}
	if (matchAgent) {
		sc[1]++
		sc[live ? 2 : 4]++
		if (waiting) sc[3]++
	}
	if (!matchState || !matchAgent) next

	name = $15
	if (name == "-") {
		name = $5
		sub(/\/$/, "", name)
		sub(/^.*\//, "", name)
	}
	print 1, (order == 2 ? $14 : 0), (order == 3 ? tolower(name) : "-"), NR, $0
}

END {
	if (details) {
		header(1, breakdown("Tab", agents, ac, agent))
		header(2, breakdown("Shift+Tab", states, sc, state))
	} else {
		gap = int((cols - 71) / 3)
		if (gap > 12) gap = 12
		if (gap < 2) gap = 2
		column(15 + gap, "Agent", agents[agent], agent != 1, "Tab", agents[agent % 4 + 1])
		column(19 + gap, "State", states[state], state != 1, "Shift+Tab", states[state % 4 + 1])
		if (cols >= 80) {
			column(16 + gap, "Project", here ? "Current" : "All", here, "Ctrl+P", here ? "All" : "Current")
			column(17, "Sort", sorts[order], order != 1, "Ctrl+S", sorts[order % 3 + 1])
		} else if (cols >= 61) {
			current = current key "Ctrl+P " reset "Project: " (here ? active "Here" reset : "All")
			hints = hints key "Ctrl+S " reset "Sort: " (order != 1 ? active : bold) sorts[order] reset
		} else if (cols >= 52) {
			current = current key "^P " reset (here ? active "Here" reset : "All")
			hints = hints key "^S " reset sorts[order]
		}
		header(1, current)
		header(2, hints)
	}
}
