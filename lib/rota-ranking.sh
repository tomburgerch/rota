#!/usr/bin/env bash
# shellcheck shell=bash
# rota-ranking.sh: THE one answer to "which seat is next", SOURCED by every
# picker that has to answer it. Never executed; it defines functions and nothing
# else, so sourcing it has no side effects beyond the definitions.
#
# WHY THIS FILE EXISTS. rota grew two pickers, and they were kept in step BY
# CONVENTION - a comment in each file saying "the other one ranks the same way,
# do not 'fix' the difference". Convention held right up until one side learned
# something the other did not:
#
#   rota-engine.sh   compute_recommendation, the interactive surfaces
#                    (`rota usage`, `rota switch`). Ranked on
#                    min(weekly reset, SEAT END) from 2026-08-27.
#   rota-keeper.sh   the unattended auto-switch at the 98% wall. Still ranked
#                    on the weekly reset ALONE.
#
# They diverge for exactly ONE shape, and it was live on the pool within days of
# being written: a CANCELLED seat whose end date falls before its next weekly
# reset (2026-08-27, tartare@ ending 1 Sep with its quota resetting 27 Aug, and
# thea.hawk@ ending 6 Sep resetting 28 Aug). The engine would send you to the
# seat that is about to disappear for good; the keeper would send you somewhere
# else. A picker that disagrees with ITSELF is worse than either rule, because
# neither answer can be trusted without knowing which code path produced it.
#
# So the rule lives HERE, once, and both pickers call it. Adding a third surface
# means calling these functions, never writing the comparison out again.
#
# ⚠️ WHAT IS DELIBERATELY *NOT* HERE: the ELIGIBILITY filters. Which seats may
# be picked at all is a different question from how the eligible ones are
# ordered, and the two callers answer it differently ON PURPOSE - the engine
# runs MIN_WEEKLY (20%-left) + MIN_SESSION (10%-left) for a choice the operator
# is watching, the keeper adds AUTO_SWITCH_TARGET_MAX_PCT (an 80%-used ceiling),
# AUTO_SWITCH_TARGET_MIN_LEFT_PCT (a 30%-left floor) and bounce hysteresis
# because it fires unattended and must not land him on a seat that is nearly
# spent too. Those stay where they are. This file unifies the ORDER, not the
# guest list.

# ── the seat lifecycle, read out of billing.json ─────────────────────────────
#
# rota_seat_field <billing-json> <email> 1  -> active|cancelled
# rota_seat_field <billing-json> <email> 2  -> YYYY-MM-DD end date
#
# Read-only and best-effort: a missing, unreadable or jq-less billing file
# leaves every seat "active with no end date", which is exactly how both callers
# behaved before either of them read the file. billing.json is optional (rota
# works without one), so a quota tool must not start failing because a BILLING
# note is absent.
#
# ⚠️ ONE TSV BLOB, NOT AN ASSOCIATIVE ARRAY. macOS ships bash 3.2, which has no
# `declare -A`, and both callers run under `#!/usr/bin/env bash` on every Mac. A
# hash here fails at PARSE time with "declare: -A: invalid option", so the whole
# tool dies rather than degrading.
ROTA_SEATS_TSV=""
ROTA_SEATS_LOADED=0
rota_load_seats() {  # rota_load_seats <billing-json>
  (( ROTA_SEATS_LOADED )) && return 0
  ROTA_SEATS_LOADED=1
  [[ -r "${1:-}" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  ROTA_SEATS_TSV="$(jq -r '(.accounts // {}) | to_entries[]
                           | [.key, (.value.status // "active"), (.value.ends // "")] | @tsv' \
                      "$1" 2>/dev/null || true)"
  return 0
}

# Empty when the seat is not in the file, which is the same answer as "active,
# no end date" everywhere this is used.
#
# ⚠️ `f+1`, because awk's $1 is the EMAIL the row is keyed by, not the first
# VALUE. Without the offset every caller asking for the status got the email
# back, a non-empty string, so a `== cancelled` test silently answered "no" for
# every cancelled seat and the whole feature was inert while looking like it
# worked.
rota_seat_field() {  # rota_seat_field <billing-json> <email> <1=status|2=ends>
  rota_load_seats "${1:-}"
  [[ -n "${2:-}" ]] || return 0
  printf '%s\n' "$ROTA_SEATS_TSV" | awk -F'\t' -v e="$2" -v f="${3:-2}" '$1==e{print $(f+1); exit}'
}

# ── ELIGIBILITY, THE ONE RULE THAT BELONGS HERE: A SEAT THAT ALREADY ENDED ───
#
# ⚠️ THE HEADER ABOVE SAYS ELIGIBILITY LIVES WITH ITS CALLER, AND IT STILL DOES
# FOR THE FLOORS. This is not a floor. MIN_WEEKLY, the 80%-used ceiling and the
# 30%-left headroom are POLICIES each picker chose for its own audience; "the
# subscription is over" is a FACT about the seat, read out of the same
# billing.json rows rota_seat_field already serves, and it has exactly one right
# answer on both surfaces. A fact that both callers must respect belongs beside
# the ordering it precedes.
#
# ⚠️ AND AN ENDED SEAT IS THE ONE SHAPE THE ORDERING ALONE GETS CATASTROPHICALLY
# WRONG. rota_seat_deadline ranks on min(weekly reset, seat end), so a seat whose
# end date has PASSED carries the earliest deadline in the pool and is therefore
# ranked FIRST, most urgent, by both pickers - the use-it-or-lose-it rule aimed
# at a seat that can no longer be used at all.
#
# THE INCIDENT, 2026-09-07 on the real pool. thea.hawk@tomahawk.vc ended 6 Sep
# while it was the active claim. On the 7th `rota billing` still printed
# "USE NEXT rota switch thea ... its weekly window resets first", the keeper's
# unattended picker ranked it the same way, and every one of the six live tmux
# panes on ballito was restarted onto it. The seat answers every request with
# "Your organization has disabled Claude subscription access for Claude Code",
# so the whole box was down until the seats were re-probed by hand. The quota
# numbers were not wrong; nothing was measuring whether the seat still existed.
#
# STRICTLY BEFORE TODAY, never `<=`. Measured on that same incident: thea worked
# through 6 Sep, its stated end date, and stopped on the 7th - so the end date
# is the seat's LAST WORKING DAY, and a seat is still spendable on it. That is
# also the day the ranking correctly calls the most urgent in the pool, and
# retiring it a day early would throw away the one window that cannot be had
# back. (rota_seat_deadline reads the same date as that day's T00:00:00Z, the
# conservative end of the day, purely so a bare date sorts against an ISO
# instant; the two conventions answer different questions and neither moves.)
#
# The optional third argument is the day to compare against, for tests and for a
# caller that has already resolved "today"; it defaults to this box's local date,
# the same clock seat_ended has always used.
rota_seat_ended() {  # rota_seat_ended <billing-json> <email> [today-YYYY-MM-DD]
  local ends
  ends="$(rota_seat_field "${1:-}" "${2:-}" 2)"
  [[ -n "$ends" ]] || return 1
  [[ "$ends" < "${3:-$(date '+%Y-%m-%d')}" ]]
}

# ── THE DEADLINE: min(weekly reset, SEAT END) ────────────────────────────────
#
# ⚠️ A CANCELLED SEAT IS THE MOST USE-IT-OR-LOSE-IT QUOTA IN THE POOL, NOT THE
# LEAST. It has a fixed number of weekly windows left, ever: after its end date
# that quota is gone whether it was spent or not. Ranking on the weekly reset
# alone treats it as just another account, and in its FINAL PARTIAL WEEK that is
# simply wrong - the seat dies before the window would have refilled, so the
# quota is lost on the end date, not on the reset.
#
# ⚠️ DO NOT "SIMPLIFY" THIS BACK TO THE WEEKLY RESET ALONE. That is the older
# rule, it looks identical whenever the two dates happen to agree (which is
# almost always), and it is silently wrong exactly when it matters. The engine
# carried a warning to this effect from 2026-08-27; this function is where that
# warning now lives, because this is now the only place the rule is written.
#
# Prints "<deadline-iso>\t<reset|seat-end>", i.e. WHEN the quota goes away and
# WHICH of the two dates decided it, because a surface that names the wrong one
# gives the right answer under the wrong noun. Both fields are empty when the
# seat has neither date.
#
# ⚠️ THE "NO DEADLINE" SENTINEL IS THE EMPTY STRING, AND IT MUST RANK LAST.
# An empty string sorts BEFORE every real ISO timestamp under a string compare,
# so a seat with nothing expiring would otherwise come FIRST - the healthiest
# seat in the pool recommended as the most urgent. rota_deadline_beats() below
# handles it as an explicit branch rather than leaning on the comparison, and
# nothing here ever invents a far-future date to stand in for it: a fake instant
# is something a surface can print, and "resets 9999-12-31" is a lie.
#
# A bare YYYY-MM-DD end date sorts against an ISO instant correctly under a
# plain string compare because both are ISO-8601 and lexicographic order IS
# chronological order. It is read as that day's MIDNIGHT, the conservative end
# of the seat's last day, the same choice rota-billing.sh's parse_ts makes.
rota_seat_deadline() {  # rota_seat_deadline <weekly-reset-iso> <seat-end-date>
  local wkr="${1:-}" ends="${2:-}"
  [[ -n "$ends" ]] && ends="${ends}T00:00:00Z"
  if [[ -z "$wkr" && -z "$ends" ]]; then printf '\t'; return 0; fi
  if [[ -z "$wkr" ]]; then printf '%s\tseat-end' "$ends"; return 0; fi
  if [[ -z "$ends" ]]; then printf '%s\treset' "$wkr"; return 0; fi
  # a tie goes to the RESET: the window refills that instant, so the seat is
  # still alive for it, and calling that "the seat ends" would be the wrong noun.
  if [[ "$ends" < "$wkr" ]]; then printf '%s\tseat-end' "$ends"; else printf '%s\treset' "$wkr"; fi
}

# ── THE ORDER ────────────────────────────────────────────────────────────────
# Does the candidate outrank the incumbent? Exit 0 = yes, replace it.
#
# Three rules, in order, and each of the three has already been the difference
# between a right and a wrong pick somewhere in this repo:
#
#   1. A REAL DEADLINE ALWAYS BEATS NO DEADLINE. A seat with nothing expiring is
#      not urgent, it is the opposite; it takes the pick only when nothing else
#      is on offer. (The empty-string sentinel, see above.)
#   2. SOONEST DEADLINE WINS. The limit is weekly and use-it-or-lose-it: unused
#      quota never rolls over, so the seat to spend now is the one whose window
#      dies first. The operator, 2026-08-16, asked for exactly this: "always
#      work on the one that expires next and burn all those tokens before
#      switching to the one right after".
#   3. AN EXACT TIE GOES TO THE LOWEST UTILIZATION. This is the keeper's older
#      rule kept as the tie-break, so the pick stays deterministic where the
#      newer policy is silent. Without it a tie falls through to whatever order
#      the accounts file happens to list, which is not a rule anyone chose.
#      A missing/unparseable utilization loses the tie-break rather than
#      winning it by accident: it is not a number, so it cannot be the lowest.
rota_deadline_beats() {  # rota_deadline_beats <cand-deadline> <cand-used-pct> <best-deadline> <best-used-pct>
  local c="${1:-}" cu="${2:-}" b="${3:-}" bu="${4:-}"
  # 1. real deadline vs none, in both directions
  if [[ -z "$c" && -n "$b" ]]; then return 1; fi
  if [[ -n "$c" && -z "$b" ]]; then return 0; fi
  # 2. soonest wins (both real, or both the sentinel and therefore equal)
  if [[ "$c" < "$b" ]]; then return 0; fi
  if [[ "$b" < "$c" ]]; then return 1; fi
  # 3. exact tie: lowest utilization
  [[ "$cu" =~ ^[0-9]+$ ]] || return 1
  [[ "$bu" =~ ^[0-9]+$ ]] || return 0
  (( cu < bu ))
}

# Is this seat somebody else's to spend? The same union rule rota-billing.sh reads
# for the table: a RESERVED file inside the seat's own config dir, OR the seat's
# alias (its dir basename) or label named first on a line of $CFG_DIR/reserved.
# Both sources, never "markers else config". Shared here because the engine's
# usage nudge and the keeper's warming both have to refuse a reserved seat: a
# nudge rotates the refresh chain, and a reserved seat's chain is ALSO held by
# its owner's box (the Airmond runner's copy of gmail, Joe's copy of tommy), so
# whichever side rotates first kills the other. Measured 2026-08-30: gmail had
# been rotated on both sides once already. ROTA_NUDGE_RESERVED=1 overrides.
seat_is_reserved() {  # seat_is_reserved <label> <dir>
  local label="${1:-}" dir="${2:-}" alias line first
  local f="${CFG_DIR:-$HOME/.config/claude-failover}/reserved"
  [[ -n "$dir" && -f "$dir/RESERVED" ]] && return 0
  [[ -f "$f" ]] || return 1
  alias="$(basename "$dir")"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    first="${line%%[[:space:]]*}"
    [[ -n "$first" ]] || continue
    [[ "$first" == "$alias" || "$first" == "$label" ]] && return 0
  done < "$f"
  return 1
}

# Is this reservation the OPERATOR'S OWN? A seat a person parks for themselves
# ("not before cs is used up", tommy, 2026-12-26) has no other owner whose copy
# of the chain a renewal could break, and nobody else who would answer for its
# number: with no session on it the access token ended within hours and the row
# read "2 days old" for good (latch t_tecnc9). So `rota usage` measures it, at
# most one renewal per WAKE_STAMP_TTL. It stays off-limits to every picker.
#
# Own = the owner's first word is how this box's user name begins (owner "cedric"
# or "Cédric W" on the user cedricwaldburger). ROTA_SELF, or the first line of
# $CFG_DIR/self, names somebody else. EVERY reservation of the seat must be own,
# and one that names no owner is not: when in doubt the seat is left alone.
rota_name_fold() {  # first word, lower case, common accents dropped, letters and digits only
  printf '%s' "${1:-}" | sed -E \
    -e 's/^[[:space:]]+//; s/[[:space:]].*$//' \
    -e 's/(á|à|â|ä|ã|å|Á|À|Â|Ä|Ã|Å)/a/g; s/(é|è|ê|ë|É|È|Ê|Ë)/e/g; s/(í|ì|î|ï|Í|Ì|Î|Ï)/i/g' \
    -e 's/(ó|ò|ô|ö|õ|ø|Ó|Ò|Ô|Ö|Õ|Ø)/o/g; s/(ú|ù|û|ü|Ú|Ù|Û|Ü)/u/g; s/(ç|Ç)/c/g; s/(ñ|Ñ)/n/g' \
    | LC_ALL=C tr 'A-Z' 'a-z' | LC_ALL=C tr -cd 'a-z0-9'
}
seat_owner_is_self() {  # seat_owner_is_self <owner>
  local cfg="${CFG_DIR:-$HOME/.config/claude-failover}" owner self
  # a name with a letter the fold does not know loses it, so it can only match less
  owner="$(rota_name_fold "${1:-}")"
  (( ${#owner} >= 3 )) || return 1
  self="${ROTA_SELF:-}"
  [[ -n "$self" || ! -f "$cfg/self" ]] || self="$(head -1 "$cfg/self")"
  if [[ -n "$self" ]]; then [[ "$owner" == "$(rota_name_fold "$self")" ]]; return; fi
  self="$(rota_name_fold "$(id -un 2>/dev/null)")"
  [[ -n "$self" && "$self" == "$owner"* ]]
}
seat_reserved_for_self() {  # seat_reserved_for_self <label> <dir>
  local label="${1:-}" dir="${2:-}" alias line first rest own=1
  local f="${CFG_DIR:-$HOME/.config/claude-failover}/reserved"
  if [[ -n "$dir" && -f "$dir/RESERVED" ]]; then
    seat_owner_is_self "$(sed -n 's/^owner=//p' "$dir/RESERVED" | head -1)" || return 1
    own=0
  fi
  [[ -f "$f" ]] || return "$own"
  alias="$(basename "$dir")"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    read -r first rest <<<"$line" || true
    [[ -n "$first" ]] || continue
    [[ "$first" == "$alias" || "$first" == "$label" ]] || continue
    seat_owner_is_self "$rest" || return 1
    own=0
  done < "$f"
  return "$own"
}

# ── THE WEEKLY CADENCE, ROLLED FORWARD ───────────────────────────────────────
#
# The usage API answers `resets_at: null` for any window whose utilization is
# exactly 0.0, i.e. for a weekly window that has rolled and has not been spent
# in since. That is not "unknown", it is "not reported while unused": the reset
# instant sits on a FIXED 7-day cadence per seat (verified over three weeks on
# this pool). So the last instant a box saw for a seat still names every future
# reset that seat will have.
#
# HERE, not in either picker, for the same reason rota_seat_deadline is here:
# rota-engine.sh's dashboard and rota-keeper.sh's unattended auto-switch both
# have to answer "when does this untouched seat lose its week", and two copies
# of a date calculation are two copies that can disagree about which seat is
# most urgent. Each caller keeps its OWN guards (which windows may be projected
# at all); this is only the arithmetic.
#
# ⚠️ MULTIPLICATION, NOT A LOOP: a seen instant from a mis-set clock or a
# months-dead cache costs one division, never one iteration per week since.
# Strictly after now, so an exact multiple of a week lands one week out rather
# than on this instant.
#
# Prints the projected instant in the vendor's own shape (…+00:00) or NOTHING
# when there is no instant to roll or date(1) cannot decode it: an empty answer
# is a caller's cue to say "no window yet", never to print a guess.
rota_roll_forward_weekly() {  # rota_roll_forward_weekly <seen-iso> [now-epoch] -> <iso>|""
  local iso="${1:-}" now="${2:-}" base norm epoch k
  local week=604800
  [[ -n "$iso" ]] || return 0
  # the API's stamps carry microseconds and an always-UTC offset
  # (2026-09-05T10:59:59.760635+00:00); strip both before date(1) sees them.
  base="${iso%%.*}"; norm="${base%%+*}"; norm="${norm%Z}"
  epoch="$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "$norm" '+%s' 2>/dev/null \
           || date -u -d "$iso" '+%s' 2>/dev/null || true)"
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 0
  [[ "$now" =~ ^[0-9]+$ ]] || now="$(date '+%s')"
  k=0
  (( epoch <= now )) && k=$(( (now - epoch) / week + 1 ))
  date -u -r $(( epoch + k * week )) '+%Y-%m-%dT%H:%M:%S+00:00' 2>/dev/null \
    || date -u -d "@$(( epoch + k * week ))" '+%Y-%m-%dT%H:%M:%S+00:00' 2>/dev/null || true
}

# ── A REFUSED SEAT: the usage API answers HTTP 403 ───────────────────────────
#
# latch t_tmembv. A seat whose organisation has disabled Claude subscription
# access still AUTHENTICATES, and its cached quota numbers look perfectly
# healthy, but every Claude request fails with 403 `oauth_org_not_allowed`
# ("Your organization has disabled Claude subscription access for Claude
# Code"). The same seat answers the usage API with HTTP 403 (measured: the
# keeper log shows `usage fetch tartare@codeandstate.com: HTTP 403` every tick
# from 2026-09-02, the day after that seat ended). On 2026-09-06 21:50 `rota
# billing` printed `USE NEXT rota switch thea` for such a seat, 16 minutes after
# it died and BEFORE its billing.json end date, so rota_seat_ended could not
# catch it.
#
# 403 is not staleness (401 / an expired token is recoverable, one session or a
# nudge rotates it) and not rate limiting (429). It means the account cannot
# use Claude Code, and the quota it reports cannot be spent.
#
# The refusal is stored IN THE USAGE-CACHE ROW as `refused_at` (ISO instant it
# was FIRST seen) and `refused_http`. That is the simplest durable place: both
# writers (engine cache_flush, keeper fetch_usage) already own that file, every
# reader already opens it, and a refusal must outlive a cached "healthy" row so
# that a run reading only cache (--no-refresh, a 429, a peer row) still knows.
# A later SUCCESSFUL live fetch clears it for free: rota_cache_merge_row builds
# the row from scratch (plus wk_r_seen only), so it never carries refused_*
# forward. Nothing else may clear it.
#
# Prints the cache JSON with the marker set. The FIRST sighting wins for
# `refused_at` ("since"), later 403s leave it alone. Prints nothing and returns
# non-zero when jq refuses (same contract as rota_cache_merge_row).
rota_cache_mark_refused() {  # rota_cache_mark_refused <cache-json> <email> <iso-now> [http]
  local out
  out="$(jq --arg e "${2:-}" --arg at "${3:-}" --arg h "${4:-403}" \
            '.[$e] = ((.[$e] // {}) as $prev
              | $prev + {refused_at: (if (($prev.refused_at // "") != "") then $prev.refused_at else $at end),
                         refused_http: $h})' <<<"${1:-\{\}}" 2>/dev/null)" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s' "$out"
}

# ONE rule for "is this fetch outcome a refusal", used by BOTH writers (the
# engine's collect_usage and the keeper's fetch_usage), so they cannot disagree:
# HTTP 403, no JSON body, and a stored access token that is still IN DATE. A 403
# on an EXPIRED token is left to the stale-token path exactly as before (the
# vendor's answer to a dead token is not evidence about the account), and every
# other code (401, 429, 000) is not a refusal at all.
rota_refusal_applies() {  # rota_refusal_applies <http> <json-body> <credentials-file>
  [[ "${1:-}" == "403" && -z "${2:-}" ]] || return 1
  local exp now
  if [[ -r "${3:-}" ]] && command -v jq >/dev/null 2>&1; then
    exp="$(jq -r '.claudeAiOauth.expiresAt // empty' "$3" 2>/dev/null || true)"
    if [[ "$exp" =~ ^[0-9]+$ ]]; then
      (( exp > 100000000000 )) && exp=$(( exp / 1000 ))
      now="$(date +%s)"
      (( now > exp )) && return 1
    fi
  fi
  return 0
}

# Record the refusal in the cache FILE: read, skip when the seat is already
# marked (the first sighting is the one that matters, and there is no reason to
# rewrite the whole cache every minute for it), merge, atomic write. Shared by the
# engine and the keeper. Returns 0 when the cache holds the marker afterwards
# (written now or already there), non-zero only when jq refused.
rota_cache_write_refused() {  # rota_cache_write_refused <cache-file> <email> <iso-now> [http]
  local file="${1:-}" data merged
  [[ -n "$file" && -n "${2:-}" ]] || return 0
  [[ -z "$(rota_seat_refused_at "$file" "$2")" ]] || return 0
  data="$(cat "$file" 2>/dev/null || echo '{}')"
  jq -e . <<<"$data" >/dev/null 2>&1 || data='{}'
  merged="$(rota_cache_mark_refused "$data" "$2" "${3:-}" "${4:-403}")" || return 1
  mkdir -p "$(dirname "$file")" 2>/dev/null || true
  printf '%s' "$merged" > "$file.tmp.$$" 2>/dev/null \
    && mv "$file.tmp.$$" "$file" || { rm -f "$file.tmp.$$"; return 1; }
}

# When was this seat first seen refused? Prints the ISO instant, or NOTHING when
# the seat is not refused (no cache file, no jq, no row, no marker all read the
# same as "not refused": a quota tool must not start failing for want of a cache).
# THE one predicate: the engine (ranking, rows, pane restarts), the keeper's
# auto-switch picker and, through the engine's JSON, `rota billing` all ask it.
rota_seat_refused_at() {  # rota_seat_refused_at <usage-cache-file> <email>
  [[ -r "${1:-}" && -n "${2:-}" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  jq -r --arg e "$2" '(.[$e].refused_at // "")' "$1" 2>/dev/null || true
}

# ── THE USAGE-CACHE ROW, MERGED ──────────────────────────────────────────────
#
# ONE merge, because there are TWO writers: rota-engine.sh's cache_flush (once
# per `rota usage` run) and rota-keeper.sh's fetch_usage (once per seat per
# tick, every minute on the pool host). They wrote byte-identical jq, which is
# exactly the arrangement rota_seat_deadline exists because of: the moment one
# side learns something the other does not, the loser silently undoes it.
#
# ⚠️ wk_r_seen IS THE ONE FIELD AN EMPTY VALUE MAY NOT OVERWRITE. wk_r is what
# the API said THIS fetch, and it is empty for an untouched window, so a plain
# `.[$e] = {…}` erases the only record of the seat's cadence - with the keeper
# writing every minute, faster than the dashboard could ever learn it. So:
#   - a non-empty reading updates it
#   - an empty one leaves whatever is there alone
#   - a row written before this field existed SEEDS it from its own wk_r, so
#     today's known instants survive the very next fresh read rather than the
#     run after it
#   - and when nothing has ever been seen there is no key at all, which every
#     reader already maps to ""
#
# Prints the merged object on stdout. Prints NOTHING and returns non-zero when
# jq refuses: a caller that quietly kept its input on failure would freeze every
# field in the cache with nothing in the logs, so both callers say so out loud.
#
# wk_x (t_y7n192) says WHICH weekly limit wk_u is, when a model's own cap binds:
# {k,s,au,ar} = its kind and name, and the all-model week's used % and reset.
# Without it a row read back from the cache called tommy "0% left" (Fable's cap)
# while its live twin said 48%. Rebuilt with every reading, never carried over.
rota_weekly_extra() {  # rota_weekly_extra <usage-api-json> -> compact JSON, or nothing when no scoped cap binds
  jq -c '
    [ (.limits // []) | (if type=="array" then .[] else empty end)
      | select(type=="object" and .group=="weekly" and (.percent|type)=="number") ] as $w
    | ($w | map(select(.kind=="weekly_all")) | .[0]) as $all
    | ($w | sort_by(.percent, (if .kind=="weekly_all" then 1 else 0 end)) | last) as $b
    | (((try $b.scope.model.display_name catch null) // (try $b.scope.name catch null)) // "") as $s
    | if $all != null and $b.kind == "weekly_scoped" and $s != ""
      then {k:$b.kind, s:$s, au:($all.percent|tostring), ar:($all.resets_at // "")} else empty end' \
    <<<"${1:-}" 2>/dev/null || true
}
rota_cache_merge_row() {  # rota_cache_merge_row <cache-json> <email> <wk_u> <wk_r> <se_u> <se_r> <ts> <ts-epoch> <fetched-at> [<wk_x>]
  local out
  out="$(jq --arg e "${2:-}" --arg wu "${3:-}" --arg wr "${4:-}" --arg su "${5:-}" \
            --arg sr "${6:-}" --arg ts "${7:-}" --arg te "${8:-}" --arg fa "${9:-}" --arg wx "${10:-}" \
            '.[$e] = ((.[$e] // {}) as $prev
              | {wk_u:$wu,wk_r:$wr,se_u:$su,se_r:$sr,ts:$ts,ts_epoch:$te,fetched_at:$fa}
              + (if $wx != "" then {wk_x:($wx|fromjson)} else {} end)
              + (if   $wr != ""                       then {wk_r_seen:$wr}
                 elif (($prev.wk_r_seen // "") != "") then {wk_r_seen:$prev.wk_r_seen}
                 elif (($prev.wk_r // "") != "")      then {wk_r_seen:$prev.wk_r}
                 else {} end))' <<<"${1:-\{\}}" 2>/dev/null)" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s' "$out"
}
