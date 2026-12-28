# Claude Code configuration

`settings.json` raises the Bash tool timeouts and registers these hooks:

- `hooks/startup.sh` (session start) installs the pinned Swift toolchain and
  system build dependencies when `CLAUDE_CODE_REMOTE=true`. Local sessions exit
  without changing the host.
- `hooks/entire.sh <event>` forwards lifecycle events to Entire when its CLI is
  installed. Without it, a session start reports the installation link.
- An inline pre-edit hook calls `entire-brain` (or `entire brain`) when one is
  installed.

Run either script directly to exercise its local no-op path. The startup hook's
package list and platform checks are the source of truth for remote setup.

Also here: `commands/pr-comments.md` (the `/pr-comments` command) and
`launch.json` (the web UI dev server for the preview pane).
