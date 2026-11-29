# Agent Huddle

A menu bar icon for your Mac that opens a list of your Claude Code sessions, each as a little bot, and lets
you answer their permission prompts and questions without hunting for the right tab.

> This is a fork of [helloaiwithalex-oss/agent-huddle](https://github.com/helloaiwithalex-oss/agent-huddle). It
> moves the widget into the menu bar, mirrors the Claude desktop app's Code-tab sidebar, and adds a filter for
> several Claude accounts on one Mac.

<img src="docs/huddle.gif" alt="Agent Huddle: four Claude Code sessions as bots, one asks to run a command and gets allowed from the widget" width="360">

<sub>The animation shows the original floating window; the list and cards look the same in the menu bar version.</sub>

- **Your order, your list.** Drag sessions to reorder them, hide the ones you don't need, dismiss a "Needs you", and see each session's running subagents under it.
- **Lives in the menu bar.** The icon opens the list just below it, shows how many sessions are waiting for you, and the list pops open by itself when a session asks you something.
- **One bot per session**, in any folder: idle or working. Bots only move while they're working or waiting for you.
- **Mirrors the Claude desktop app's sidebar**: every open Code-tab session, idle ones too, with the app's own status after the last turn, or the question it's waiting on. Sessions in a sidebar group named **Done**, archived sessions and btw side chats are left out.
- **Allow / Deny from the widget.** The card shows the full command, or the file edit as a red/green diff, plus Claude Code's own "always allow" options.
- **Answer Claude's multiple-choice questions** right in the widget (single and multi-select).
- **Whoever needs you jumps to the top**, with a sound (mute button in the header).
- **Click a session to open it** where it runs: the exact chat in the desktop app, the tab in VS Code, or Terminal / iTerm. **👁** shows what it's doing live: commands, file edits, searches.
- **Several Claude accounts?** Pick one in the header to see only its sessions. Works with Claude Code config folders per account (`CLAUDE_CONFIG_DIR`) and with one desktop app copy per account.

Nothing leaves your Mac: the widget only listens on `127.0.0.1`.

## Works with

| | |
|---|---|
| ✅ Claude Code in the terminal | Terminal, iTerm and others |
| ✅ Claude Code in VS Code | chat panel and terminal |
| ✅ Claude desktop app | the Code tab, "This computer" sessions, including a second app copy on another account |
| ❌ Cloud sessions | they run on Anthropic's servers, so they can't reach a widget on your Mac |

**Mac only** (macOS 13 Ventura or newer). Windows and Linux aren't supported. If you'd like to make your own
version for them, the [How it talks](#how-it-talks) section explains how the pieces connect.

## Install

You need:
- **Xcode Command Line Tools** (for `swiftc`): `xcode-select --install`
- **Node.js 18+** (Claude Code's hooks run `hook.js` with it). No Homebrew needed: the macOS installer from [nodejs.org](https://nodejs.org) works.
- **Claude Code** ([install guide](https://docs.claude.com/en/docs/claude-code/setup))

```bash
git clone https://github.com/sylvain-elias/agent-huddle.git
cd agent-huddle
./install.sh
```

Downloaded the ZIP instead (GitHub's **Code → Download ZIP**)? Double-click it, then in Terminal `cd` into the unzipped folder and run `./install.sh`.

The installer:
1. builds the app from source and puts it in `~/Applications/Agent Huddle.app`
2. copies `hook.js` to `~/.agent-huddle/`
3. adds its hooks to `~/.claude/settings.json`, leaving your other settings as they are (your original file is saved once as `settings.json.agent-huddle-backup`; running it again never adds duplicates or overwrites that backup)
4. starts the widget in the menu bar now and at every login
5. installs the small VS Code helper, if VS Code is installed

Then **start a Claude Code session** and a bot appears. Sessions that were already open usually show up too; if one doesn't, restart it. Open sessions in the Claude desktop app are listed straight away.

**Using a second Claude Code config folder** (for example `CLAUDE_CONFIG_DIR=~/.claude-work` for another account)? Add the hooks there too:

```bash
CLAUDE_SETTINGS=~/.claude-work/settings.json node hooks.mjs add "$(command -v node)"
```

If the build fails with compiler errors on a Mac that builds other things fine, the Command Line Tools are probably out of date next to a newer macOS SDK. The installer already tries every SDK you have; if none works, update the Command Line Tools in System Settings → Software Update and run `./install.sh` again.

Updating: `git pull && ./install.sh`. Removing: `./uninstall.sh` (takes out everything above, including the hooks in `~/.claude` and every `~/.claude-*` config folder that has them, the backups and the widget's saved settings; your other settings stay). A `settings.json` that's a symlink stays a symlink: the hooks are edited in the file it points to. For a config folder elsewhere, run `CLAUDE_SETTINGS=<its settings.json> node hooks.mjs remove`.

## Using it

- **Click the menu bar icon** to open the list below it; click it again, or anywhere else, to close it. The number next to the icon counts the sessions waiting for you. **Right-click** the icon to quit until your next login (open it again from `~/Applications`).
- **The list opens by itself** when a session asks for permission or has a question.
- **A card pops up** in the list for each request. Allow, Deny, an "Always …" option, or **In VS Code / In Terminal / …** to answer it there instead. If you don't answer in the widget, Claude's normal prompt is still there.
- **Click a session** to open it where it runs. **👁** opens the live view. The **⌃** in the header shrinks the list to a single row of bots; the header's **×** closes the list.
- **Drag a session** onto another to reorder the list; the order is kept across restarts. A session with a card waiting for your answer still comes first until you answer. **Right-click** a session for Move to top / bottom, Hide, and Dismiss "Needs you".
- **Hidden sessions** leave the list and get no cards, sounds or popups (their questions go to Claude's own prompt). A "N hidden · Show" line at the bottom shows them again, dimmed, so you can right-click → Show again.
- **Subagents** a session started show under it while they run: type, task, and their latest action. A finished one stays a few seconds.
- **"Needs you" that won't go away?** Click the small × next to it (or right-click → Dismiss). It comes back only when a later turn asks something new. A bot stuck waiting on a prompt you answered elsewhere goes back to idle.
- **Each row** shows the session's name, then what it's doing. For an idle desktop app session that's the app's last status, or **"Needs you: …"** in green when it's waiting on you. A grey line adds the account (when showing all accounts), the project folder and how long it's been idle.
- **× on a row** closes the session's tab in VS Code. For Terminal it only removes the bot from the list: other apps can't close their tabs from outside, so close them there and the bot leaves on its own within a few seconds. Sessions listed from the desktop app's sidebar have no ×: move them to **Done** there (or archive them) and they leave the list. Removing a row with a question still open hands that question back to Claude's own prompt.
- **The account pill** in the header (shown when sessions from more than one account are open) filters the list, the count, the sound and the popups to one account. Permission requests from the other accounts go straight to Claude's own prompt, including any already waiting when you switch.
- **No card?** Cards only appear when Claude would ask you anyway. In auto mode or bypass mode it rarely asks: press **Shift+Tab** in Claude Code to cycle back to the default mode. Read-only commands Claude treats as safe (like `ls` or `echo`) and anything you've "always allowed" don't ask either. Asking for a file edit is an easy way to see one.

### Claude desktop app sessions

The desktop app has no public interface for this, so the widget reads the app's own files (read only, never
written), every 5 seconds and only the ones that changed:

- **Sessions:** one `local_….json` per Code-tab session in `~/Library/Application Support/Claude*/claude-code-sessions/<account>/<org>/`, with its title, status after the last turn, archive flag and the session it was started from. Every app data folder whose name starts with `Claude` is read, so a second app copy started with `--user-data-dir` on another account works too.
- **Done:** the app's sidebar groups, in each data folder's `claude_desktop_config.json`. Sessions in a custom group named `Done` (whatever case) are hidden, and so are sessions nested under one, as in the sidebar. Move a session out of Done and it's back within a few seconds.
- **Opening a session:** the app's own `claude://code/continue?session=local_…` link, handed to the app copy that runs that session.
- **Accounts:** each Claude Code config folder's `.claude.json` (`~/.claude.json` for the default `~/.claude`) names the account: the organisation's name, or the email address for a personal account.

An update of the desktop app can change these files. The widget then shows fewer desktop sessions or stale
status lines; nothing else breaks.

### The VS Code helper

VS Code doesn't let outside apps switch or close its tabs, so a tiny extension (`vscode-ext/`, under 100 lines,
installed by `install.sh`) does it: the widget drops a request file in `~/.agent-huddle/commands/` and the
extension carries it out. After installing, open a new VS Code window or restart VS Code (reloading a window closes any Claude chats open in it). Everything else works without it.

## Privacy and security

- Everything stays on your Mac. The widget listens on `127.0.0.1` only, on a random port, and every request needs a random token that's regenerated on each start. Both are in `~/.agent-huddle/server.json`, readable only by you.
- The hook sends the widget what Claude Code gives every hook (tool name and input, session id, folder). The widget reads the session's own transcript file to show names and live activity, and the desktop app's session and sidebar files and your Claude Code config folders' `.claude.json` as described above. Nothing is stored, apart from the small files in `~/.agent-huddle/` and the widget's settings (mute, account filter, one-row view).
- If the widget isn't running, the hook exits immediately and Claude Code carries on as normal.

## FAQ

**Two agents asking at the same moment: do they queue?**
No. Each session gets its own card at the same time, and whoever is waiting moves to the top. If one session asks several things at once, they show one after another with "+N more".

**Does it show the full command, or just the tool name?**
The full command (it scrolls if it's long), and file edits as the actual change in red and green.

**Does it slow Claude down?**
Each hook takes about 0.1 s. Permission requests wait for your answer, up to 10 minutes, then Claude's normal prompt takes over.

**Why does a session I filed under Done still ask me things?**
It doesn't in the widget: Done sessions get no cards, sounds or popups, and their questions go to the app's own prompt (a card already on screen when you file the session goes back there too). Move the session out of Done to see it again.

## How it works

```
Claude Code ──hook event──▶ hook.js ──HTTP 127.0.0.1──▶ Agent Huddle.app (menu bar)
                         ◀── allow / deny ◀──────────── (you click)
Agent Huddle.app ──request file──▶ ~/.agent-huddle/commands/ ──▶ VS Code helper (jump / close)
Agent Huddle.app ◀──reads── Claude desktop app session + sidebar files, Claude Code .claude.json
```

| File | What it is |
|---|---|
| `app/main.swift` | the widget (SwiftUI, one file) |
| `hook.js` | the hook Claude Code runs on every event |
| `hooks.mjs` | adds/removes the hooks in `~/.claude/settings.json` (or the file in `CLAUDE_SETTINGS`) |
| `install.sh` / `uninstall.sh` / `build.sh` | install, remove, build |
| `vscode-ext/` | the VS Code helper |
| `test/sim.mjs` | stress test: fake sessions against a separate copy of the widget |

### How it talks

For anyone building a port, or another front end:

1. On start, the widget writes `~/.agent-huddle/server.json`: `{"port": 51234, "token": "…", "pid": 123}`.
2. For every hook event, `hook.js` POSTs Claude Code's hook JSON to `http://127.0.0.1:<port>/event` with `Authorization: Bearer <token>`, plus a few fields of its own: `claude_pid`, `claude_ppid`, `panel` (VS Code chat panel), `desktop` (Claude desktop app), `desktop_home` (that app copy's data folder) and `app_id` (the app the session runs in, such as `com.apple.Terminal`).
3. Every event gets an immediate reply, except `PermissionRequest`: the widget holds that request open until you click, then replies `{"decision": "allow" | "deny"}`, optionally with `updatedInput` (answers to a question) or `updatedPermissions` (an "Always" option). No decision means Claude's normal prompt. `{"retry": true}` means the widget is shutting down, and the hook asks the next one.
4. `hook.js` turns the decision into Claude Code's `PermissionRequest` hook output.

## Develop

```bash
./build.sh                                                   # build next to the source
node test/sim.mjs "$PWD/Agent Huddle.app/Contents/MacOS/AgentHuddle"   # 43 checks, report in test/results/
./install.sh                                                 # install what you built
```

Debug log: `touch ~/.agent-huddle/log-events` writes one line per hook event to `~/.agent-huddle/events.log`
(no tool input). `rm` it to stop.

## Contributing

The original project is shared as is and doesn't take pull requests or feature requests. You're very welcome
to fork it, or this fork, and change your own copy however you like.

## License

MIT. See [LICENSE](LICENSE).
