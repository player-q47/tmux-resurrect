#!/usr/bin/env bash

cd "$(cd "$(dirname "$0")/.." && pwd)"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

assert_equal() {
	local label="$1"
	local expected="$2"
	local actual="$3"
	[ "$actual" = "$expected" ] ||
		fail "$label: expected [$expected], got [$actual]"
}

if ! command -v tmux >/dev/null 2>&1; then
	echo "SKIP: tmux is not installed"
	exit 0
fi

tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/resurrect-tsv.XXXXXX")" ||
	fail "could not create temporary directory"
case "$tmpdir" in
	*" "*) fail "tmpdir must not contain spaces: $tmpdir" ;;
esac

SOCK="resurrect-test-$$"
cleanup() {
	kill $(jobs -p) 2>/dev/null || true
	TMUX="" tmux -L "$SOCK" kill-server >/dev/null 2>&1 || true
	rm -rf "$tmpdir"
}
trap cleanup EXIT

export TMUX_TMPDIR="$tmpdir"
mkdir -p "$tmpdir/home" || fail "could not create isolated HOME"
export HOME="$tmpdir/home"
unset XDG_DATA_HOME

# helpers.sh calls tmux at source time. Keep this stub inside a subshell so it
# cannot leak into the real, isolated tmux end-to-end tests below.
(
	tmux() { :; }
	source scripts/helpers.sh

	assert_fields() {
		local label="$1"
		local max="$2"
		local line="$3"
		local expected_count="$4"
		shift 4
		split_tsv_line "$line" "$max"
		[ "${#TSV_FIELDS[@]}" -eq "$expected_count" ] ||
			fail "$label: expected $expected_count fields, got ${#TSV_FIELDS[@]}"
		local i=0
		while (( i < expected_count )); do
			[ "${TSV_FIELDS[$i]}" = "$1" ] ||
				fail "$label: field $i expected [$1], got [${TSV_FIELDS[$i]}]"
			i=$((i + 1))
			shift
		done
	}

	assert_fields "empty pane title" 11 \
		$'pane\ts\t0\t1\t:*\t0\t\t:/tmp/x\t1\tbash\t:bash' 11 \
		"pane" "s" "0" "1" ":*" "0" "" ":/tmp/x" "1" "bash" ":bash"
	assert_fields "two consecutive empty fields" 0 $'a\t\t\tb' 4 \
		"a" "" "" "b"
	assert_fields "three consecutive empty fields" 0 $'a\t\t\t\tb' 5 \
		"a" "" "" "" "b"
	assert_fields "all empty fields" 0 $'\t\t\t' 4 "" "" "" ""
	assert_fields "one trailing empty field" 0 $'a\t' 2 "a" ""
	assert_fields "trailing empty field" 0 $'a\tb\t' 3 "a" "b" ""
	assert_fields "leading and trailing empty fields" 0 $'\ta\t' 3 "" "a" ""
	assert_fields "empty line" 0 "" 1 ""
	assert_fields "spaces, backslashes and special characters" 0 \
		$'x  y\ta\\b\t:*~\t\\ ' 4 "x  y" 'a\b' ':*~' '\ '
	assert_fields "MAXFIELDS remainder" 3 $'a\tb\tc\td' 3 "a" "b" $'c\td'
	assert_fields "MAXFIELDS trailing tabs" 3 $'a\tb\t\t' 3 "a" "b" $'\t'
	assert_fields "fewer fields than MAXFIELDS" 5 $'a\tb' 2 "a" "b"
	split_tsv_line $'a\tb' 5
	assert_equal "missing field expands to empty" "" "${TSV_FIELDS[4]}"

	for original in ':/tmp/a  b \c\d e' ':/tmp/x\ y'; do
		escaped="${original// /\\ }"
		unescaped="${escaped//\\ / }"
		assert_equal "directory escaping round-trip" "$original" "$unescaped"
	done

	# This is the real shape written by the old save code after it collapsed an
	# empty title. All fields are nonempty, so old and new parsing must match.
	broken=$'pane\tbrokesess\t0\t1\t:*\t0\t:/some/path\t1\tbash\t12345\t:bash'
	split_tsv_line "$broken" 11
	parsed_fields=("${TSV_FIELDS[@]}")
	IFS=$d read line_type session_name window_number window_active window_flags \
		pane_index pane_title dir pane_active pane_command pane_full_command \
		<<< "$broken" || fail "legacy read of damaged line failed"
	legacy_fields=("$line_type" "$session_name" "$window_number" \
		"$window_active" "$window_flags" "$pane_index" "$pane_title" "$dir" \
		"$pane_active" "$pane_command" "$pane_full_command")
	assert_equal "damaged line field count" "${#legacy_fields[@]}" \
		"${#parsed_fields[@]}"
	for ((i = 0; i < 11; i++)); do
		assert_equal "damaged line field $i" "${legacy_fields[$i]}" \
			"${parsed_fields[$i]}"
	done
) || fail "split_tsv_line unit tests"

unset -f tmux 2>/dev/null || true

assert_guardrails() {
	local configured
	configured="$(tmux -L "$SOCK" show-option -gqv @resurrect-dir)" ||
		fail "could not read @resurrect-dir"
	assert_equal "resurrect directory option" "$tmpdir/resurrect" "$configured"
	local resolved
	resolved="$(bash -c 'source scripts/helpers.sh >/dev/null 2>&1; resurrect_dir')"
	case "$resolved" in
		"$tmpdir"/*) : ;;
		*) fail "resurrect_dir fallback detected: $resolved" ;;
	esac
}

start_clean_server() {
	local initial_dir="${1:-$HOME}"
	# A just-killed tmux server can briefly leave a socket that accepts a
	# connection and then exits. Retry only server creation, never test assertions.
	local attempts=0
	until TMUX="" tmux -L "$SOCK" -f /dev/null new-session -d -s 0 -c "$initial_dir" \
		>"$tmpdir/tmux-start.log" 2>&1; do
		if (( attempts >= 50 )); then
			cat "$tmpdir/tmux-start.log" >&2
			fail "could not start isolated tmux server"
		fi
		sleep 0.1
		attempts=$((attempts + 1))
	done
	local sockpath
	sockpath="$(TMUX="" tmux -L "$SOCK" display-message -p '#{socket_path}')" ||
		fail "could not query isolated socket path"
	case "$sockpath" in
		"$tmpdir"/*) : ;;
		*) fail "bad socket path: $sockpath" ;;
	esac
	SOCKPATH="$sockpath"
	export TMUX="$sockpath,$$,0"
	tmux -L "$SOCK" set-option -g @resurrect-dir "$tmpdir/resurrect" ||
		fail "could not set isolated resurrect directory"
	tmux -L "$SOCK" set-option -g @resurrect-capture-pane-contents on ||
		fail "could not enable pane contents capture for tests"
	tmux -L "$SOCK" set-option -g allow-rename off ||
		fail "could not disable automatic window renaming"
	tmux -L "$SOCK" set-option -g set-titles off ||
		fail "could not disable terminal titles"
	assert_guardrails
}

restart_clean_server() {
	TMUX="" tmux -L "$SOCK" kill-server >/dev/null 2>&1 || true
	start_clean_server
}

run_restore() {
	local log="$1"
	[ -f "$tmpdir/resurrect/last" ] || fail "last snapshot does not exist"
	[ -r "$tmpdir/resurrect/last" ] || fail "last snapshot is not readable"
	if bash scripts/restore.sh >"$log" 2>&1; then
		return 0
	fi
	cat "$log" >&2
	fail "restore.sh failed; log: $log"
}

pane_for_path() {
	local expected_path="$1"
	tmux -L "$SOCK" list-panes -a \
		-F $'#{pane_id}\t#{pane_current_path}' |
		EXPECTED_PATH="$expected_path" \
			awk -F '\t' '$2 == ENVIRON["EXPECTED_PATH"] { print $1 }'
}

assert_snapshot_pane() {
	local path="$1"
	local title="$2"
	local escaped_path="${path// /\\ }"
	EXPECTED_DIR=":$escaped_path" EXPECTED_TITLE="$title" \
		awk -F '\t' '
			/^pane/ && $8 == ENVIRON["EXPECTED_DIR"] {
				count++
				if ($7 != ENVIRON["EXPECTED_TITLE"]) {
					exit 1
				}
			}
			END { if (count != 1) { exit 1 } }
		' "$snapshot" || fail "snapshot pane mismatch for [$path], title [$title]"
}

assert_panes() {
	local expected actual
	expected="$(printf '%s\n' "$@" | LC_ALL=C sort)"
	actual="$(tmux -L "$SOCK" list-panes -a -F '#{pane_current_path}|#{pane_title}' |
		LC_ALL=C sort)" || fail "could not list restored panes"
	assert_equal "restored path/title set" "$expected" "$actual"
}

mkdir -p "$tmpdir/plain" "$tmpdir/with  spaces" "$tmpdir/titled" ||
	fail "could not create scenario directories"
plain="$(cd "$tmpdir/plain" && pwd -P)" || fail "could not normalize plain path"
with_spaces="$(cd "$tmpdir/with  spaces" && pwd -P)" ||
	fail "could not normalize multi-space path"
titled="$(cd "$tmpdir/titled" && pwd -P)" || fail "could not normalize titled path"

start_clean_server "$plain"
tmux -L "$SOCK" split-window -t 0:0 -c "$with_spaces" ||
	fail "could not create multi-space pane"
tmux -L "$SOCK" split-window -t 0:0 -c "$titled" ||
	fail "could not create titled pane"

pane_a="$(pane_for_path "$plain")"
pane_b="$(pane_for_path "$with_spaces")"
pane_c="$(pane_for_path "$titled")"
for pane_id in "$pane_a" "$pane_b" "$pane_c"; do
	case "$pane_id" in
		""|*$'\n'*) fail "scenario paths must identify exactly one pane: [$pane_id]" ;;
	esac
done

tmux -L "$SOCK" select-pane -t "$pane_a" -T "" || fail "could not clear pane A title"
tmux -L "$SOCK" select-pane -t "$pane_b" -T "" || fail "could not clear pane B title"
tmux -L "$SOCK" select-pane -t "$pane_c" -T "my custom title" ||
	fail "could not set pane C title"
assert_equal "pane A title precondition" "" \
	"$(tmux -L "$SOCK" display-message -p -t "$pane_a" '#{pane_title}')"
assert_equal "pane B title precondition" "" \
	"$(tmux -L "$SOCK" display-message -p -t "$pane_b" '#{pane_title}')"
assert_equal "pane C title precondition" "my custom title" \
	"$(tmux -L "$SOCK" display-message -p -t "$pane_c" '#{pane_title}')"

bash scripts/save.sh quiet || fail "save.sh failed"
snapshots=("$tmpdir"/resurrect/tmux_resurrect_*.txt)
[ -f "${snapshots[0]}" ] || fail "save.sh did not create a snapshot"
snapshot="${snapshots[0]}"
[ -f "$tmpdir/resurrect/pane_contents.tar.gz" ] ||
	fail "save.sh did not create the pane contents archive"
awk -F '\t' '/^pane/ && NF != 11 { exit 1 }' "$snapshot" ||
	fail "a saved pane line does not have 11 fields"
pane_count="$(awk -F '\t' '/^pane/ { count++ } END { print count + 0 }' "$snapshot")"
assert_equal "saved pane count" "3" "$pane_count"
awk -F '\t' '/^pane/ && ($8 !~ /^:/ || $8 == "0" || $8 == "1") { exit 1 }' \
	"$snapshot" || fail "a saved pane has an invalid directory field"
assert_snapshot_pane "$plain" ""
assert_snapshot_pane "$with_spaces" ""
assert_snapshot_pane "$titled" "my custom title"

restart_clean_server
run_restore "$tmpdir/restore-main.log"
assert_panes "$plain|" "$with_spaces|" "$titled|my custom title"

# Correctly formed TSV with legacy single-space escaping. This is a parser
# compatibility fixture, not a claim that old save.sh could write an empty
# title together with the correct directory: that combination was corrupted
# during the old save-side read, before anything was written.
mkdir -p "$tmpdir/old dir" || fail "could not create legacy directory"
old_dir="$(cd "$tmpdir/old dir" && pwd -P)" || fail "could not normalize legacy path"
old_escaped=":${old_dir// /\\ }"
old_snapshot="$tmpdir/resurrect/legacy-single-space.txt"
printf 'pane\toldsess\t0\t1\t:*\t0\t\t%s\t1\tbash\t:bash\n' "$old_escaped" \
	> "$old_snapshot" || fail "could not write legacy snapshot"
ln -sfn "$old_snapshot" "$tmpdir/resurrect/last" || fail "could not link legacy snapshot"
restart_clean_server
run_restore "$tmpdir/restore-legacy.log"
assert_panes "$old_dir|"

mkdir -p "$tmpdir/new  spaces" || fail "could not create all-spaces directory"
new_spaces="$(cd "$tmpdir/new  spaces" && pwd -P)" ||
	fail "could not normalize all-spaces path"
new_escaped=":${new_spaces// /\\ }"
new_snapshot="$tmpdir/resurrect/all-spaces.txt"
printf 'pane\tnewsess\t0\t1\t:*\t0\t\t%s\t1\tbash\t:bash\n' "$new_escaped" \
	> "$new_snapshot" || fail "could not write all-spaces snapshot"
ln -sfn "$new_snapshot" "$tmpdir/resurrect/last" || fail "could not link all-spaces snapshot"
restart_clean_server
run_restore "$tmpdir/restore-all-spaces.log"
assert_panes "$new_spaces|"

# A non-default command makes restore_all_pane_processes parse and unescape the
# crafted directory without sending keys. The single-pane expectation relies on
# handle_session_0 killing the bootstrap session during a from-scratch restore
# when the snapshot session is not named "0".
mkdir -p "$tmpdir/craft  dir" || fail "could not create crafted-command directory"
craft_dir="$(cd "$tmpdir/craft  dir" && pwd -P)" ||
	fail "could not normalize crafted-command path"
craft_escaped=":${craft_dir// /\\ }"
craft_snapshot="$tmpdir/resurrect/craft-command.txt"
printf 'pane\tcraftsess\t0\t1\t:*\t0\t\t%s\t1\tbash\t:bash\n' "$craft_escaped" \
	> "$craft_snapshot" || fail "could not write crafted-command snapshot"
ln -sfn "$craft_snapshot" "$tmpdir/resurrect/last" ||
	fail "could not link crafted-command snapshot"
restart_clean_server
run_restore "$tmpdir/restore-craft-command.log"
assert_panes "$craft_dir|"

# A genuinely damaged old-save line remains damaged, but must be no worse:
# parsing equality is asserted above; restoration still exits successfully and
# creates its session. Do not assert a directory: tmux -c "" is version-specific.
broken_snapshot="$tmpdir/resurrect/already-damaged.txt"
printf 'pane\tbrokesess\t0\t1\t:*\t0\t:/some/path\t1\tbash\t12345\t:bash\n' \
	> "$broken_snapshot" || fail "could not write damaged snapshot"
ln -sfn "$broken_snapshot" "$tmpdir/resurrect/last" || fail "could not link damaged snapshot"
restart_clean_server
run_restore "$tmpdir/restore-damaged.log"
tmux -L "$SOCK" has-session -t brokesess 2>/dev/null ||
	fail "damaged legacy line did not create brokesess"

echo "PASS: TSV unit tests and isolated save/restore end-to-end tests"
