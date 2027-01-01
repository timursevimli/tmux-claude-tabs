// tmux-claude-tabs — OpenCode side (v2 TUI plugin, linked in by hooks/install.sh --opencode).
//
// Publishes what this TUI is doing as one small JSON file, the shape Claude Code
// writes under ~/.claude/sessions, for the tmux side to read. It has to be the
// TUI part: OpenCode's server is a daemon shared by every pane, while this runs
// in the pane's own process, where $TMUX_PANE is right.
import { execFile } from "node:child_process"
import { mkdirSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"

export default {
  id: "tmux-claude-tabs",
  setup(ctx) {
    const pane = process.env.TMUX_PANE
    if (!process.env.TMUX || !pane) return

    const dir = join(process.env.XDG_DATA_HOME || join(homedir(), ".local/share"), "tmux-claude-tabs/agents")
    const file = join(dir, `${process.pid}.json`)
    const navigator = join(dirname(realpathSync(fileURLToPath(import.meta.url))), "../scripts/navigator.sh")
    const startedAt = Date.now()
    // The readers are shell: they cut a value at the next quote, a row at a tab.
    const plain = (text) => text.replace(/["\\|\x00-\x1f]+/g, " ").trim()
    let prev, status, since, stopped

    const read = () => {
      const { session, job } = ctx.data
      const route = ctx.ui.router.current()
      // OpenCode shares the tab list across TUIs in the same directory (or
      // globally). Only the current route tells us which session this pane shows.
      const shown = route.type === "session" ? session.root(route.sessionID) : undefined
      const ids = shown ? session.family(shown) : []
      const info = shown ? session.get(shown) : undefined
      return {
        sessionId: shown ?? "",
        cwd: plain(info?.location?.directory ?? process.cwd()),
        name: plain(info?.title ?? "").replace(/\s+/g, " ") || "opencode",
        status: ids.some((id) => session.permission.list(id)?.length || session.form.list(id)?.length)
          ? "waiting"
          : ids.some((id) => session.status(id) === "running")
            ? "busy"
            : ids.some((id) => job?.list(id).length)
              ? "shell"
              : "idle",
      }
    }

    const publish = () => {
      const now = read()
      const key = JSON.stringify(now)
      if (key === prev) return
      prev = key
      if (now.status !== status) since = Date.now()
      status = now.status
      // Asked every time: the pane can move and its session can be renamed.
      execFile("tmux", ["display", "-p", "-t", pane, "#{session_name}:#{window_id}.#{pane_id}"], (error, where) => {
        if (stopped || error || key !== prev) return
        const { name, ...rest } = now
        const record = { pid: process.pid, ...rest, kind: "interactive", agent: "opencode", tmux: where.trim(), name, startedAt, statusUpdatedAt: since }
        mkdirSync(dir, { recursive: true, mode: 0o700 })
        writeFileSync(`${file}.tmp`, JSON.stringify(record) + "\n")
        renameSync(`${file}.tmp`, file)
        // Repaint now; without this the poller gets there on its next tick.
        execFile(navigator, ["sync", "poll"], () => {})
      })
    }

    // In-memory reads, so a timer costs less than following ~20 event types.
    const timer = setInterval(publish, 500)
    return () => {
      stopped = true
      clearInterval(timer)
      rmSync(file, { force: true })
    }
  },
}
