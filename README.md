# rota

**rota** manages several Claude Max subscriptions that you own and pay for, on your own machines, so that no week of allowance you have bought goes unused. Each subscription is a *seat*. Every seat has its own weekly window and, on plans that still have one, its own five-hour window (Ultra seats have none since 2026-10-30: the usage API returns no 5h bucket, and rota then shows no 5h figure and applies no 5h floor), both use-it-or-lose-it, and if you run more than one seat the question every morning is the same: which one should today's work bill to, and are any of them about to hit a wall? rota answers that, keeps the answer fresh, and pins every `claude` you start to the seat it picked.

It is not a proxy, it does not share one login between people, and it does not route around a plan's limits. It reads the same usage numbers the Claude Code status line shows and chooses between accounts that are all yours.

## The problem

You have two (or five) Claude Max seats. Claude Code keeps exactly one login in `~/.claude`, so switching means logging out and in, and every session on the box changes account under you when you do. Worse, Claude Code's OAuth refresh tokens are single-use: if a credential ever exists in two places and both refresh, one of them dies, and you are typing `/login` again a week later without knowing why.

Meanwhile the seat you are not using is quietly wasting its week.

## The mental model

Four ideas, and everything else follows from them.

1. **One seat, one directory, one refresh chain.** Every seat lives in `~/.claude-pool/<seat>/` as its own `CLAUDE_CONFIG_DIR`. A credential is written there once by `/login` and is never copied, moved, or stashed anywhere else. Settings, skills and transcripts are shared back into `~/.claude` by symlink, so switching seats does not lose your history.
2. **"Active seat" is a pointer, not a credential location.** Switching rewrites which seat *new* launches use. A running session keeps the seat it was born with until it restarts.
3. **A shim pins every launch.** `rota` installs a tiny wrapper as `~/.local/bin/claude`. A bare `claude` reads the pointer, exports that seat's `CLAUDE_CONFIG_DIR`, and execs the real binary. An explicit `CLAUDE_CONFIG_DIR` in your environment always wins over the shim.
4. **A daemon does the thinking.** Every ten minutes the keeper reads live usage for every seat, and when the active seat crosses 98% of either window it switches the pointer to the seat whose weekly window resets *soonest* and still has room. Soonest-first, because a window that resets tomorrow is the one whose remaining allowance is about to evaporate.

## Install

Requirements: macOS (launchd is used for the daemon; the CLI itself also runs on Linux), `bash`, `jq`, `python3`, `curl`, and Claude Code installed (Homebrew or the native installer).

```sh
git clone https://github.com/tomburgerch/rota ~/.local/share/rota && ~/.local/share/rota/install.sh
```

The installer symlinks `rota` and the `claude` shim into `~/.local/bin`, creates `~/.config/claude-failover/`, and installs two launchd agents (the keeper, every 10 min, and a credential watchdog, every 5 min). It tells you if `~/.local/bin` is not ahead of the real `claude` on your `PATH`; that ordering is the whole trick, so fix it before going on. `install.sh --uninstall` reverses everything and leaves your logins alone; `install.sh --no-agents` installs the commands and the shim without the daemons, for a box you only want to switch by hand.

Then describe your seats, one per line, as `<label>|<directory>`:

```sh
cp ~/.local/share/rota/config/accounts.example ~/.config/claude-failover/accounts
$EDITOR ~/.config/claude-failover/accounts      # e.g.  work@example.com|~/.claude-pool/work
rota pool-init                                  # creates the directories and symlinks
```

Log into each seat once. This is the only manual step there will ever be:

```sh
rota login work        # opens claude pinned to that seat; type /login, finish in the browser, exit
rota login personal
```

## The commands you actually type

| Command | What it does |
|---|---|
| `rota usage` | One row per seat, in four buckets: ACTIVE (metered), ALTERNATIVES (have capacity), UNMEASURED (quota unknown, not spent) and UNAVAILABLE (spent, or the seat has ended). Shows both windows, when each resets, how fresh the number is, and which seat live sessions are billing to right now. `rota usage --record <seat> <weekly-used-%>` stores a number read by hand for a seat the usage API will not answer for. A seat recorded without a 5h value counts as having no 5h window (it clears the 5h floor). |
| `rota switch` | Pick the best seat (soonest deadline with room left, where the deadline is `min(weekly reset, seat end)`) and make it active. `rota switch <seat>` names one. Idle sessions on a seat that can no longer serve them (limited, ended, dead credential) restart onto it; sessions on a healthy seat, and sessions mid-work, are left alone. |
| `rota login <seat>` | Open Claude pinned to one seat so `/login` lands in the right directory. Starts in `~/code` (`ROTA_LOGIN_CWD` overrides) so ssh does not trigger a trust prompt for `$HOME`. Works on a RESERVED seat too (a login spends no quota): it sets `CLAUDE_SEAT_LOGIN=1` for that one exec, which the shim honours and strips; a hand-typed `CLAUDE_CONFIG_DIR=... claude` on a RESERVED seat prints a warning (owner, why, `rota usage`) and then runs; it is never blocked (2026-10-17), `CLAUDE_SEAT_OVERRIDE=1` silences it. |
| `rota seat add <email> [--ends YYYY-MM-DD]` | Add a seat without editing files: appends the roster line (`--alias` names the directory, default the email's local part), builds its pool directory, drops a `TEMPORARY` marker into that directory (added-as email, end date, added-at) and keeps `billing.json` `ends` in step for the tables. If the marker or the end date cannot be written the roster line is taken back out (exit 1). Run it again and it says the seat exists. The seat still needs its one `rota login`. `rota seat remove <email\|alias>` is the reverse, for seats `seat add` added: a seat without the marker is refused (exit 8) unless `--permanent` is passed. It also refuses while a live session is pinned to the seat (exit 3), for the active seat (5), and for the only seat, a RESERVED seat, a symlinked directory or one outside the pool, or a name two seats share (6). It moves the directory to `~/.config/claude-failover/trash/<date>-<alias>/` instead of deleting it (purged after 30 days), and it is resumable: a removal that was interrupted is finished by the next `rota seat` command or keeper tick. A seat whose marker carries an end date that has passed is removed by the keeper's tick through that same path, as soon as it is safe; the marker travels with the directory, so a seat whose owner signed in under another address (the roster label is then renamed) still expires. `rota seat list --json` prints alias, login state, end date and `addedAs` per seat. |
| `rota status` | The pointer and every seat's credential health. `rota keeper-status` shows what the daemon did on its last tick, and its log. |
| `rota billing` | The usage table plus what each seat costs and when it renews, from `~/.config/claude-failover/billing.json` (no API exposes this, so you maintain it; start from `config/billing.example.json`; without the file the quota still prints and only dates and amounts are unknown). The weekly number is what is LEFT, and the cell says so. An unmeasured seat reads `????????? UNMEASURED` rather than a percentage, and the `--record` command that would answer it is printed under the table. |

Everything else (`reconcile`, `normalize`, `cred-guard`, `cred-restore`, `adopt-shared`, `repair-nested`) exists for the failure modes below and is listed by `rota help`.

## What it does not do

- It does not share a seat between people or machines. One login per seat per machine, every time.
- It does not copy credentials. Ever. If you find yourself scp'ing a `.credentials.json`, you are about to create the twin-chain problem it exists to prevent.
- It does not change the account of a session that is already running.
- It does not touch headless containers or CI runners (a per-container `CLAUDE_CONFIG_DIR` already solves that with one line of config).
- It does not know what anything costs; `billing.json` is yours to keep.

## Which sessions move

A reserved seat is never renewed from here, because its owner's machine holds the same sign-in. One you reserved for yourself (`rota reserve tommy cedric "not before cs is used up"`) has no colleague who would answer for it (a runner of yours may still use it), so `rota usage` keeps measuring it, with at most one renewal every 6 hours; it stays out of every pick. "Yourself" is an owner whose first word starts this box's user name; `ROTA_SELF`, or the first line of `~/.config/claude-failover/self`, names somebody else.

The active seat is where *new* sessions go, not where every session must live. `rota switch`, the keeper's auto-switch and `rota pane-converge` restart a tmux pane only when the seat it is on cannot serve it: the seat is limited (weekly, or 5h on plans that have a 5h window, at or above `AUTO_SWITCH_PCT`, read from the usage cache, never the network), the seat has ended, or its credential is dead or a husk. A pane on a healthy seat that is just not the active one is left alone and reported as `left on <seat> (healthy, not the active seat)`. A pane whose claude carries `CLAUDE_SEAT_OVERRIDE=1` (an explicit pick of a reserved seat, set by Dazzle and by `cl`) moves only if its seat ended. A seat with no measurement counts as healthy: a wrong stay costs nothing, a wrong move drops a session onto a worse seat. Before this rule (2026-10-12) converge moved a session its owner had just started on a 100%-left seat onto the active seat that had 16% left. The mid-work skip, resume by session id, the empty-title skip and never restarting the pane that runs the command all still apply. `pane-converge --dry-run` lists exactly the panes a real run restarts.

## Exit questions on restart

rota resumes panes by session id only: a pane whose title has no transcript to take an id from is never quit, and is reported as `no session id for "<title>": left running (resume would open a picker)` (counted busy), because `claude --resume <title>` on durban opens an fzf picker nobody is watching.

When `rota switch` or `pane-converge` restarts an idle pane it sends `/quit`, and Claude Code may answer with a question instead of exiting. Rota never presses "2. Move to background and exit": that turns the whole session into a live background agent, and the `claude --resume` that follows would create a second live copy of the same conversation. So a pane whose status line lists running shells or monitors is skipped before `/quit`, and if the background-work question still appears it gets exactly one Escape ("Esc to cancel" returns to the session unchanged); the pane is reported as `background work running; moves when it finishes` and the keeper retries next tick. If there is an unsent feedback draft, rota sends nothing (Escape would discard it, Enter would send it; both are your call): the pane is reported as `needs you: unsent feedback draft, send or discard it, then it moves` and is not counted restarted. Both kinds count as busy, never restarted. Only the bottom line of the pane is matched, so a transcript quoting these phrases triggers nothing. The draft is the one case rota cannot finish alone.

## Failure modes it handles (and why you want somebody else's tool)

Every one of these cost real hours before it was understood.

**A seat that has not been used since its weekly window rolled over cannot be measured.** The usage API reports the *old* window, so the seat reads as expired or walled when it is in fact untouched. There is no number to read until one request opens a new window. rota shows such a row as `no active window yet (starts on first use)` rather than a stale percentage, and the keeper opens a window with one minimal call at `WARM_AT` (03:00 by default) so the morning starts against a measurable seat. Two seats sat invisible for days before this was understood.

**A cancelled seat is still a live seat until its end date, and saying otherwise wastes weeks you have already paid for.** A cancelled subscription keeps refreshing its weekly window until the day it ends, which is often two or three more full windows. rota used to render a cached weekly window that had rolled as `weekly window expired` under UNAVAILABLE; that string means "the number I have is stale, go and measure it" and it reads as "this account is finished". Measured 2026-08-21, two cancelled-but-live seats showed exactly that while each still had roughly two more weekly refreshes left, and every session wrote them off. Three facts are now separate: the seat has **ended** (past its `ends` date in `billing.json`) is UNAVAILABLE reading `seat ended <date>`, the quota is **spent** is UNAVAILABLE until the named reset, and the measurement is **unknown** is a fourth bucket, UNMEASURED, "quota UNKNOWN, not spent. Very possibly full; go and look". Ranking follows: the deadline is `min(weekly reset, seat end)`, because a cancelled seat is the *most* use-it-or-lose-it quota in the pool, with a fixed number of weekly windows left, ever. Both pickers call one function for that (`lib/rota-ranking.sh`) rather than each holding their own copy of the rule: for two days they did hold their own copies, and the interactive `rota switch` and the unattended keeper named different seats for exactly this shape, a cancelled seat ending before its next reset. Both tables say it: `rota billing` (also reached as `rota accounts`) renders an unmeasured seat as `????????? UNMEASURED` instead of the bare `-` that read like a spent `0%`, counts GONE IN to the NEXT reset rather than the one that has already rolled, marks a cancelled seat's final window `(LAST window)`, and never ranks a seat it has no number for. It needs `status` and `ends` in `billing.json`; without them every seat reads as active with no end date, exactly as before.

**The usage probe returns 429, and not only when many sessions share a token.** Fifteen panes on one seat will do it, but measured 2026-08-21 the endpoint returned 429 for two seats across six attempts over two and a half minutes with no live session on either and a valid credential in every pool dir, so "retry in a minute" is not always the answer and no retry loop rescues it. rota never presents a 429 as a number: the row falls back to the last good cached read, marked with its age, and stays marked stale until a live read succeeds, and nothing switches on a stale row. When there is no usable cached read either, the row goes to UNMEASURED rather than being reported as unavailable, because an unanswered probe says nothing about the seat. `rota usage --record <seat> <weekly-used-%>` is the way out: it stores the percentage the vendor's own usage page prints, stamped with the window it belongs to so it expires by itself, and it never displaces a live fetch or a cache still describing its own window.

**A credential slot can be raced by an unpinned session.** If any session on the box was started without the shim (a copy of `claude` earlier on `PATH`, an IDE plugin, an old alias) it writes into the shared `~/.claude`, and the next switch would move a live chain. The watchdog (`rota cred-guard`, every five minutes) detects a shared credential that belongs to a pooled seat, snapshots both copies, and writes a report naming the seat, both directories and the one command that ends the race. It moves nothing itself, and the engine's `adopt-shared` refuses to run while the race is live rather than papering over it. A `/login` typed into a pane that was pinned to the wrong seat is detected by the keeper and homed into the right directory on the first tick after that pane exits (the keeper never moves a credential a live process holds); do not log in a second time, every extra login mints another chain.

**A seat can be walled at the per-model cap while its headline weekly number looks healthy.** The weekly window has sub-buckets (Opus, Sonnet) with their own caps. rota reads the per-model rows and uses the binding one as the seat's weekly figure, so a seat whose Opus bucket is exhausted is treated as walled for switching purposes even though the headline says 40% left. `rota usage` shows which bucket is binding. It reports the measured bucket only, never a guess, because a warning that cries wolf is one you learn to ignore.

**Resumed sessions skip Claude's Chrome screen.** Claude Code 2.1.327+ stops every start on "Claude in Chrome extension detected" while the config has no `claudeInChromeDefaultEnabled` key. Every keeper tick sets it to `false` in each seat's `.claude.json` and in `~/.claude.json` when it is absent (an existing `true` or `false` is never changed, an unparseable file is left alone, one `chrome-default:` log line per file changed); `rota failover chrome-default` runs the same pass by hand.

Two more the README owes you: on macOS, Claude Code stores a directory's credential in the file *and* in a per-directory Keychain item depending on how the process was launched (GUI versus SSH/tmux), and the two are twin chains inside one directory; the keeper unifies them every tick, keeping whichever is newer. A brand-new login can land in the Keychain item alone (a `rota login` from a terminal on the Mac itself does that): `rota status`, `rota usage` and `rota login` then ask the keeper to import it at once (one `launchctl kickstart` of `com.rota.keeper`, at most every 30 seconds), and `rota import-keychain [seat]` does the same on demand, so the seat counts as logged in and is measured without waiting for the next tick. A seat whose ask produced nothing is not asked for again for 15 minutes, and nothing is asked while a keeper tick is running. `ROTA_KEYCHAIN_IMPORT=0` turns the asking off. The keeper itself never deletes a Keychain item that is the dir's only login and did not reach the file; it retries for up to six ticks. And `~/.claude/.claude.json` nested inside the config dir is a trap that makes probes report a frozen account; `rota repair-nested` replaces it with a symlink.

## Layout

```
bin/rota                the command
lib/rota-engine.sh      seats, usage, switching, convergence
lib/rota-keeper.sh      the daemon (launchd, every 10 min)
lib/rota-cred-guard.sh  the watchdog (launchd, every 5 min)
lib/rota-shim.sh        installed as ~/.local/bin/claude
lib/rota-billing.sh     the cost table
lib/rota-ranking.sh     which seat is next; sourced by the engine AND the keeper
config/*.example        accounts, keeper.conf, billing.json
skills/rota/SKILL.md    the rules an agent must follow around the pool
tests/run.sh            hermetic test suites (fake HOME, stubbed claude)
```

State lives in `~/.config/claude-failover/` (the accounts map, `usage-cache.json`, `keeper.log`, `keeper-status`) and the seats in `~/.claude-pool/`. Knobs are in `~/.config/claude-failover/keeper.conf`; every one is listed with its default in `config/keeper.conf.example`.

A box that holds only some of the pool's credentials shows blank quota columns for the rest, because there is no token to measure them with. Copying the credentials over is the wrong fix: an OAuth refresh token is single-use, so the second copy husks the first. Instead list the box that does hold them in `~/.config/claude-failover/peers`, one ssh destination per line. `rota accounts` then reads those numbers over ssh, read-only, and marks the rows `[via <host>]` (with their age when the peer's own number is not fresh). See `config/peers.example`.

A box that holds **no** seat at all is a different case: there are no rows to fill, so `peers` has nothing to work with and the table is empty. Name the box whose pool is THE pool in `~/.config/claude-failover/pool-host`, one ssh destination, and `rota billing` reads its table over ssh and says so above the output. `ROTA_POOL_HOST` does the same from the environment and wins over the file; the file exists because which box holds the pool is a property of the machine, and an env var never reaches launchd, an agent's shell or a cron. `--local` ignores both. See `config/pool-host.example`.

Upgrade the peer to the same rota, or newer, in the same pass. Against an older peer it still works, but a borrowed row loses its age (freshness falls back to when the peer built its report, not when it measured the seat, so a days-old number can render as a bare `[via <host>]`) and loses its 5h reset instant. Both fields are new here.

## For Claude Code agents

If you run Claude Code sessions that themselves run `claude` (subagents, automation, tmux fleets), point them at `skills/rota/SKILL.md`. The short form: identity comes from the directory, never from a name; never set `CLAUDE_CONFIG_DIR=$HOME/.claude`; never move a credential; read quota through `rota usage --json`, not your own probe.

## Tests

```sh
tests/run.sh
```

Every suite runs against a throwaway `HOME` with a stubbed `claude`, `security`, `curl` and `tmux`, so it never touches a real login.

## Licence

MIT.
