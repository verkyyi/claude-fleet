#!/bin/bash
# lib-core-forks-selftest.sh — what every fleet shell script pays before its first
# line of work, held to no process at all: sourcing bin/fleet-lib.sh, loading a
# fleet's conf, loading a repo's conf, and a periodic script's way to its job lock.
#
# A whole-machine trace (2026-11) put half of all new processes down to bash
# subshells that exec nothing, and under them the same few lines in every script:
# the lib resolved its own directory in a `$(cd … && pwd)`, snapshotted the per-repo
# keys in a `$(…)` with a `$(printf …)` inside, and a conf load ran `$(fleet_conf_file)`
# and a subshell with an awk per file. Each has a builtin road now, and the old one
# stays in the tree for whatever the builtin road declines.
#
#   A. where     — the lib's own directory, by every spelling a script sources it
#                  with (absolute, relative, `..`, `//`, a linked directory, a lone
#                  linked file, `set -P`), is what `cd … && pwd` printed; zsh and
#                  dash source it and load a conf to the same values as bash.
#   B. text      — over a corpus of conf texts (plain, exports, every global-only
#                  spelling, expansions, commands, continuations, here-docs, CRs,
#                  `+=`, read-only names, bytes that are not UTF-8, a NUL, 20 KB …) the
#                  builtin filter's text is the awk's, byte for byte, in the C locale
#                  and a UTF-8 one — or it declines and the awk answers; the
#                  caller's locale is its own again afterwards.
#   C. load      — the same corpus through fleet_load_conf and fleet_load_repo_conf
#                  against the functions as they were before (kept below, verbatim):
#                  rc, stdout, stderr, EVERY shell variable with its attributes
#                  (exported or not), the shell options, the traps, the umask, the
#                  working directory, and every file under the sandbox. Plus the
#                  layouts a conf is found in (the flat legacy file, a reserved
#                  name, none, a directory, an unreadable one), a repo by each
#                  spelling, one repo loaded after another, a pane's own repo, and
#                  a shell that had per-repo keys exported before the lib came in.
#   D. snapshot  — the per-repo key baseline built with `printf -v` is the captured
#                  one, for values with blanks, quotes, `$`, newlines, globs.
#   E. BIN       — the periodic scripts' «own directory» line agrees with
#                  `cd "$(dirname "$0")" && pwd` for every spelling of $0.
#   F. budget    — the TRUE process counts (st_proc_count: the kernel's pid counter
#                  across one run, subshells included): sourcing the lib, a conf
#                  load, a repo conf load add NONE to the shell that runs them
#                  (they were 3, 5 and 9), and a guarded periodic script reaches
#                  its first line of work as ONE process whether the node daemon
#                  starts it under the lock or it takes the lock itself. Asserted
#                  on a quiet host, printed on a busy one.
#
# Nothing here intercepts or wraps process creation (no PATH shim): every child is
# a plain `bash` under a kernel alarm (perl's alarm(2) is kept across the exec), and
# leg F runs under a process limit (the login's count + 1024). Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need perl python3
LIB="$BIN/fleet-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/libcore-selftest.XXXXXX" physical
BASH_BIN=$(command -v bash)
# "${TB[@]}" <secs> <cmd>… — the command under a kernel deadline, in the same process
TB=(perl -e 'alarm shift; exec @ARGV or exit 127')
UTF=''
for _l in en_US.UTF-8 C.UTF-8 en_US.utf8 C.utf8; do
  if [ "$(LC_ALL=$_l "$BASH_BIN" -c 's=$(printf "\344\270\255"); echo ${#s}' 2>/dev/null)" = 1 ]; then UTF=$_l; break; fi
done

# ---- the functions as they were before this change, verbatim (comments dropped) ----
cat > "$WORK/ref.sh" <<'REF'
fleet_conf_file() {
  local sess="${1:-}" new old
  new="$FLEET_CONF_DIR/fleets/$sess/conf"; old="$FLEET_CONF_DIR/$sess.conf"
  fleet_conf_reserved "$sess" && old=''
  if   [ -f "$new" ]; then printf '%s' "$new"
  elif [ -n "$old" ] && [ -f "$old" ]; then printf '%s' "$old"
  else                     printf '%s' "$new"; fi
}
fleet_load_conf() {
  local conf; conf=$(fleet_conf_file "$1")
  [ -f "$conf" ] || return 0
  local _flc_txt; _flc_txt=$(_fleet_conf_sans_global "$conf")
  eval "$_flc_txt"
  case "
$_flc_txt" in *"
CCQUOTA_FLEET="*|*"
export CCQUOTA_FLEET="*) export CCQUOTA_FLEET ;; esac
  if _fleet_conf_txt_names_repo "$_flc_txt" || [ -d "$FLEET_CONF_DIR/fleets/${1:-_}/repos" ]; then
    eval "unset $_FLEET_REPO_SCOPED"
  fi
  [ -d "$FLEET_CONF_DIR/fleets/${1:-_}/repos" ] || return 0
  local _wr
  if [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ] \
     && [ "$(tmux display-message -p -t "$TMUX_PANE" "$FLEET_SESSION_FMT" 2>/dev/null)" = "$1" ]; then
    _wr=$(fleet_window_repo "$1" "$TMUX_PANE")
    [ -n "$_wr" ] && _fleet_repo_overlay "$1" "$_wr" && return 0
  fi
  _fleet_repo_overlay_first "$1"
  return 0
}
_fleet_repo_overlay_first() {
  _fleet_repo_first_file "${1:-}" || return 1
  eval "unset $_FLEET_REPO_SCOPED"
  eval "$(_fleet_conf_sans_global "$_FLEET_FIRST_F")"
  return 0
}
fleet_repo_conf_file() {
  printf '%s/fleets/%s/repos/%s.conf' "$FLEET_CONF_DIR" "${1:-_}" "$(fleet_slug "$(fleet_norm_repo "${2:-}")")"
}
_fleet_repo_overlay() {
  local want f
  want=$(fleet_norm_repo "${2:-}"); [ -n "$want" ] || return 1
  f=$(fleet_repo_conf_file "$1" "$want")
  [ -f "$f" ] || return 1
  eval "unset $_FLEET_REPO_SCOPED"
  eval "$(_fleet_conf_sans_global "$f")"
  return 0
}
fleet_load_repo_conf() {
  local conf; conf=$(fleet_conf_file "${1:-}")
  _fleet_repo_keys_reset
  local _flr_txt=''
  if [ -f "$conf" ]; then
    _flr_txt=$(_fleet_conf_sans_global "$conf")
    eval "$_flr_txt"
  fi
  ! _fleet_conf_txt_names_repo "$_flr_txt" || eval "unset $_FLEET_REPO_SCOPED"
  _fleet_repo_overlay "${1:-}" "${2:-}"
}
REF

# ---- the corpus -----------------------------------------------------------------------
CORP="$WORK/corpus"; mkdir -p "$CORP"
c() { printf "$2" > "$CORP/$1.conf"; }   # <name> <printf format>
c 01-empty ''
c 02-comments '# a fleet conf\n\n   # indented\n\t# tabbed\n'
c 03-plain 'FLEET_SESSION="demo"\nFLEET_MODEL=opus\nFLEET_MAX_SESSIONS=6\n'
c 04-export 'export FLEET_MODEL=opus\nexport\tFLEET_AGENT=claude\n  export   FLEET_MCP_CONFIG="a b"\n'
c 05-global 'FLEET_GLOBAL_MAX_SESSIONS=99\nFLEET_MODEL=opus\nFLEET_GH_TTL=5\n'
c 06-global-export 'export FLEET_GLOBAL_MAX_SESSIONS=99\nexport \t FLEET_GH_TTL=5\n\t export FLEET_ADMIT=0\nFLEET_MODEL=opus\n'
c 07-global-blank '   FLEET_GLOBAL_MAX_SESSIONS=99\n\tFLEET_GH_TTL=5\n \t FLEET_ADMIT=0\nFLEET_MODEL=opus\n'
c 08-global-last-no-nl 'FLEET_MODEL=opus\nFLEET_GLOBAL_MAX_SESSIONS=99'
c 09-no-trailing-nl 'FLEET_MODEL=opus\nFLEET_AGENT=claude'
c 10-trailing-blanks 'FLEET_MODEL=opus\n\n\n\n'
c 11-leading-blanks '\n\n\nFLEET_MODEL=opus\n'
c 12-crlf 'FLEET_MODEL=opus\r\nFLEET_GH_TTL=5\r\nFLEET_AGENT=claude\r\n'
c 13-expansion 'FLEET_MAIN="$HOME/src/widgets"\nFLEET_X=${FLEET_MAIN##*/}\nFLEET_Y=~/y\n'
c 14-command 'FLEET_X=$(printf hi)\nFLEET_Y=`printf yo`\nFLEET_Z=$((2 + 3))\n'
c 15-continuation 'FLEET_X="a \\\nb"\nFLEET_Y=1 \\\n  FLEET_Z=2\n'
c 16-multiline-quote 'FLEET_X="one\nFLEET_GH_TTL=5\nthree"\nFLEET_Y=1\n'
c 17-global-continued 'FLEET_GH_TTL=5 \\\nFLEET_Y=1\nFLEET_Z=2\n'
c 18-append 'FLEET_X=a\nFLEET_X+=b\nFLEET_GH_TTL+=1\n'
c 19-readonly 'FLEET_X=1\nUID=5\nFLEET_Y=2\n'
c 20-readonly2 'BASHOPTS=x\nPPID=1\nFLEET_Y=2\n'
c 21-function 'f_l6() { FLEET_X=fn; }\nf_l6\nif [ -n "$FLEET_X" ]; then FLEET_Y=yes; fi\n'
c 22-heredoc 'FLEET_X=$(cat <<EOF_L6\nFLEET_GH_TTL=5\nbody\nEOF_L6\n)\n'
c 23-spaced-name 'FLEET_GH_TTL =5\nFLEET_MODEL = opus\n'
c 24-export-bare 'FLEET_GH_TTL=5\nexport FLEET_GH_TTL\nexport FLEET_MODEL\nFLEET_MODEL=opus\n'
c 25-two-names 'FLEET_GH_TTL FLEET_STUCK_WORKING_SECS=1\nFLEET_MODEL=opus\n'
c 26-empty-name '=5\n==\nFLEET_MODEL=opus\n'
c 27-double-eq 'FLEET_GH_TTL==5\nFLEET_MODEL==opus\n'
c 28-lowercase 'fleet_gh_ttl=5\nfleet_model=opus\nconf=shadow\n_flc_txt=shadow\nsess=shadow\n'
c 29-exportx 'exportFLEET_GH_TTL=5\nexport=1\nexport\n'
c 30-quoted-name '"FLEET_GH_TTL"=5\nFLEET_MODEL=opus\n'
c 31-hub-switch 'CCQUOTA_FLEET=1\nFLEET_MODEL=opus\n'
c 32-hub-switch-export 'FLEET_MODEL=opus\nexport CCQUOTA_FLEET=0\n'
c 33-old-layout 'FLEET_REPO="old/layout"\nFLEET_MAIN=/tmp/old\nFLEET_BASE_BRANCH=trunk\nFLEET_MODEL=opus\n'
c 34-ifs 'IFS=:\nFLEET_MODEL=opus\n'
c 35-return 'FLEET_X=1\nreturn 3\nFLEET_Y=2\n'
c 36-options 'set -f\nshopt -s nullglob\numask 027\ntrap ":" USR1\nFLEET_X=1\n'
c 37-writes 'printf hi > "$HOME/touched"\ncd /\nFLEET_X=1\n'
c 38-stderr 'printf "to stderr\\n" >&2\nprintf "to stdout\\n"\nno_such_command_l6\nFLEET_X=1\n'
c 39-syntax 'FLEET_X=1\nif then\nFLEET_Y=2\n'
c 40-source 'FLEET_X=1\n. "$FLEET_CONF_DIR/inc.sh"\n'
c 41-utf8 '# claude-fleet \342\200\224 a conf \344\270\255\346\226\207 \360\237\230\200\nFLEET_MODEL=opus\nFLEET_NOTE="\303\251t\303\251"\nFLEET_GH_TTL=5\n'
c 42-utf8-edges 'FLEET_A="\302\200\337\277"\nFLEET_B="\340\240\200\355\237\277\356\200\200\357\277\276"\nFLEET_C="\360\220\200\200\364\217\277\277"\nFLEET_GH_TTL=5\n'
c 43-not-utf8 'FLEET_A="\377\376"\nFLEET_GH_TTL=5\nFLEET_B=2\n'
c 44-overlong 'FLEET_A=1\n# \300\257 \355\240\200\nFLEET_GH_TTL=5\nFLEET_B=2\n'
c 45-truncated-seq 'FLEET_A=1\nFLEET_B="\342\200"\nFLEET_GH_TTL=5\n'
c 46-nul 'FLEET_A=1\000x\nFLEET_GH_TTL=5\nFLEET_B=2\n'
c 47-controls 'FLEET_A="\001\033[0m\177"\nFLEET_GH_TTL=5\n\014\nFLEET_B=2\n'
c 48-globs 'FLEET_A=*\nFLEET_B="[a-z]?"\nFLEET_*=1\nFLEET_GH_TTL=5\n'
c 49-backslashes 'FLEET_A=a\\\\b\nFLEET_B="c\\td"\nFLEET_GH_TTL=5\\\n'
c 50-blank-only ' \n\t\n \t \n'
# what a conf can see while it runs: every variable's name, and the text holders' values
c 53-sees 'FLEET_SEEN="$(compgen -v | grep -v -x -e _fcf -e _fcsg -e _frcf -e _fslug -e _fnr -e _ | tr "\\n" " ")"\nFLEET_SEEN_TXT="${_flc_txt-none}|${_flr_txt-none}|${_fcsg-}|$#|${1-}|${2-}|${FUNCNAME[*]}"\nFLEET_SEEN_SET="$( (set -o posix; set) | grep -c "^FLEET_SEEN")"\n'
python3 - "$CORP" <<'PY' || st_fail "corpus: could not write the long confs"
import sys
d = sys.argv[1]
open(d + "/51-long-line.conf", "w").write('FLEET_A="' + "x" * 20000 + '"\nFLEET_GH_TTL=5\nFLEET_B=2\n')
open(d + "/52-many-lines.conf", "w").write("".join("FLEET_K%d=%d\n" % (i, i) + ("FLEET_GH_TTL=%d\n" % i if i % 7 == 0 else "") for i in range(400)))
PY
N_CORP=$(find "$CORP" -name '*.conf' | wc -l | tr -d ' ')

# ---- A: where the lib is --------------------------------------------------------------
mkdir -p "$WORK/a/deep" "$WORK/a/lone"
ln -s "$BIN" "$WORK/a/linkbin"
ln -s "$BIN/fleet-lib.sh" "$WORK/a/lone/fleet-lib.sh"
# what the old top of the file printed for this spelling, from this directory
old_here() { ( [ "${3:-}" = P ] && set -P; cd "$1" || exit 1; _s=$2; [ "${_s#*/}" = "$_s" ] && _s="./$_s"; cd "${_s%/*}/" 2>/dev/null && pwd ) 2>/dev/null; }
where() {   # <cwd> <spelling> [P] → the lib's _FLEET_LIB_DIR
  ( cd "$1" && FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/a/conf" "${TB[@]}" 30 "$BASH_BIN" -c '[ "${2:-}" = P ] && set -P; . "$1" >/dev/null 2>&1; printf %s "$_FLEET_LIB_DIR"' _ "$2" "${3:-}" )
}
n_a=0
chk_where() { st_eq "A: the lib's directory, sourced as [$2] from [$1]${3:+ under set -P}" "$(old_here "$@")" "$(where "$@")"; n_a=$((n_a + 1)); }
chk_where / "$LIB"
chk_where / "$BIN/./fleet-lib.sh"
chk_where / "$BIN/../${BIN##*/}/fleet-lib.sh"
chk_where / "$BIN//fleet-lib.sh"
chk_where / "/$BIN/fleet-lib.sh"
chk_where "$BIN" "./fleet-lib.sh"
chk_where "$BIN" "fleet-lib.sh"
chk_where "$BIN/.." "${BIN##*/}/fleet-lib.sh"
chk_where "$WORK/a/deep" "../linkbin/fleet-lib.sh"
chk_where / "$WORK/a/linkbin/fleet-lib.sh"
chk_where / "$WORK/a/linkbin/fleet-lib.sh" P
chk_where / "$LIB" P
chk_where / "$WORK/a/lone/fleet-lib.sh"
chk_where "$WORK/a/lone" "fleet-lib.sh"
st_eq "A: an absolute plain path is the directory itself" "$BIN" "$(where / "$LIB")"
# the other shells: the same directory (zsh), the core found by $0 (dash), a conf loaded
mkdir -p "$WORK/a/conf/fleets/demo/repos"
printf '# claude-fleet \342\200\224 demo\nFLEET_SESSION="demo"\nFLEET_MODEL=opus\nFLEET_GLOBAL_MAX_SESSIONS=99\nexport CCQUOTA_FLEET=1\n' > "$WORK/a/conf/fleets/demo/conf"
printf 'FLEET_REPO="acme/widgets"\nFLEET_MAIN="/srv/widgets"\nFLEET_BASE_BRANCH=main\n' > "$WORK/a/conf/fleets/demo/repos/acme-widgets.conf"
echo acme-widgets > "$WORK/a/conf/fleets/demo/repos/.order"
SNIP='unset FLEET_GLOBAL_MAX_SESSIONS; fleet_load_conf demo; printf "%s|%s|%s|%s|%s|" "${FLEET_SESSION-}" "${FLEET_MODEL-}" "${FLEET_GLOBAL_MAX_SESSIONS-unset}" "${FLEET_REPO-}" "${CCQUOTA_FLEET-}"; fleet_load_repo_conf demo acme/widgets; printf "%s|%s|%s" "$?" "${FLEET_MAIN-}" "$(fleet_repos demo)"'
WANT='demo|opus|unset|acme/widgets|1|0|/srv/widgets|acme/widgets'
# …and under each shell the answers are the ones the functions as they were give
# (dash has no `${v//…}`: a repo's conf is not found there, before and after)
shells=''
in_shell() {   # <shell> <old|new> → the snippet's stdout and stderr
  local pre=". \"\$0\""; [ "$2" = new ] || pre="$pre; . '$WORK/ref.sh'"
  local flag=-c; [ "$1" != zsh ] || flag=-fc
  ( cd / && env -u TMUX -u TMUX_PANE FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/a/conf" "${TB[@]}" 30 "$1" $flag "$pre; printf '%s|%s|' \"\${_FLEET_LIB_DIR-}\" \"\${_FLEET_CORE_DIR-}\"; $SNIP" "$LIB" 2>&1 | sed 's/: [0-9]*: /: /' )
}
for sh in "$BASH_BIN" zsh dash; do
  command -v "$sh" >/dev/null 2>&1 || continue
  got=$(in_shell "$sh" new)
  st_eq "A: ${sh##*/} — the conf loads as it did before" "$(in_shell "$sh" old)" "$got"
  case "${sh##*/}" in
    dash) st_has "A: dash — the core found by \$0, the fleet conf loaded" "$got" "|$BIN|demo|opus|unset|acme/widgets|1|" ;;
    *) st_eq "A: ${sh##*/} — the directory and the conf" "$BIN|$BIN|$WANT" "$got" ;;
  esac
  shells="$shells ${sh##*/}"
done
st_ok "A: where — $n_a spellings agree with \`cd … && pwd\`; the conf loads as before under:$shells"

# ---- B: the filter's text ---------------------------------------------------------------
cat > "$WORK/b.sh" <<'B'
. "$1" || exit 9
s=$(printf '\344\270\255'); l0=${#s}
for f in "$2"/*.conf; do
  want=$(_fleet_conf_sans_global "$f" 2>/dev/null)
  if _fleet_conf_sans_global_v "$f"; then
    if [ "$want" = "$_fcsg" ]; then r=same; else r=DIFF; fi
  else
    r=declined; [ -z "$_fcsg" ] || r=DIFF
  fi
  [ "${#s}" = "$l0" ] || r=LOCALE-LEFT-CHANGED
  printf '%s %s\n' "${f##*/}" "$r"
done
B
n_b=0
for loc in C ${UTF:+"$UTF"}; do
  out=$(FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/a/conf" LC_ALL=$loc "${TB[@]}" 120 "$BASH_BIN" "$WORK/b.sh" "$LIB" "$CORP" 2>/dev/null)
  st_eq "B: every corpus file answered under LC_ALL=$loc" "$N_CORP" "$(printf '%s\n' "$out" | grep -c '\.conf ')" "$out"
  bad=$(printf '%s\n' "$out" | grep -v ' same$' | grep -v ' declined$')
  [ -z "$bad" ] || st_fail "B: under LC_ALL=$loc the builtin filter's text is not the awk's: $bad"
  declined=$(printf '%s\n' "$out" | grep ' declined$' | sed 's/\.conf declined$//' | tr '\n' ' ')
  st_eq "B: what the builtin filter declines under LC_ALL=$loc" "43-not-utf8 44-overlong 45-truncated-seq 46-nul 51-long-line 52-many-lines " "$declined"
  n_b=$((n_b + N_CORP))
done
# an unreadable file and a directory are declined too; a locale that is neither UTF-8 nor C declines non-ASCII
mkdir -p "$WORK/b-dir.conf"
got=$(FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/a/conf" LANG=xx_XX.ISO8859-1 "${TB[@]}" 30 "$BASH_BIN" -c '. "$1"
  _fleet_conf_sans_global_v "$2"; printf "%s" "$?"; _fleet_conf_sans_global_v "$3/nope"; printf "%s" "$?"
  _fleet_conf_sans_global_v "$3/41-utf8.conf"; printf "%s" "$?"; _fleet_conf_sans_global_v "$3/03-plain.conf"; printf "%s" "$?"' _ "$LIB" "$WORK/b-dir.conf" "$CORP" 2>/dev/null)
st_eq "B: a directory, a missing file, UTF-8 under another charset are declined; plain ASCII is read" 1110 "$got"
st_ok "B: text — $n_b comparisons (C${UTF:+ and $UTF}): the builtin filter's text is the awk's, or it declines (not UTF-8, a NUL, over 1 KB)"

# ---- C: the loads, against the functions as they were -------------------------------------
cat > "$WORK/drv.sh" <<'DRV'
# drv.sh <new|old> <lib> <ref> <corpus> <work> <all|specials>
_drv_mode=$1; _drv_lib=$2; _drv_ref=$3; _drv_corp=$4; _drv_w=$5; _drv_set=$6
unset TMUX TMUX_PANE
. "$_drv_lib" || exit 9
[ "$_drv_mode" = new ] || . "$_drv_ref"
eval "_orig$(declare -f _fleet_conf_sans_global)"
_fleet_conf_sans_global() { printf 'x\n' >> "$_drv_w/awk.$_drv_mode"; _orig_fleet_conf_sans_global "$@"; }
_drv_tree() { find "$_drv_w/conf" "$_drv_w/home" 2>/dev/null | sort; find "$_drv_w/conf" "$_drv_w/home" -type f -exec cksum {} + 2>/dev/null | sort -k3; }
_drv_dump() {
  local _drv_n
  printf 'rc=%s\n' "$1"
  for _drv_n in $(compgen -v); do
    case "$_drv_n" in
      # the four one-line answers the new road leaves in globals are not compared;
      # the conf text's holder is, the moment it holds anything
      _fcsg) [ -z "$_fcsg" ] || declare -p _fcsg; continue ;;
      _fcf|_frcf|_fslug|_fnr|_drv_*|_|BASH_*|BASHPID|FUNCNAME|LINENO|RANDOM|SECONDS|PIPESTATUS|PPID|EPOCHSECONDS|EPOCHREALTIME|SRANDOM|OLDPWD|COMP_WORDBREAKS|HISTCMD|GROUPS|DIRSTACK) continue ;;
    esac
    declare -p "$_drv_n" 2>/dev/null
  done
  set +o; shopt -p; trap -p; umask; pwd
  # …and the way scripts ask: no conf line may answer from anywhere else
  ( set -o posix; set ) | grep -E '^(export )?(FLEET|CCQUOTA)_'
}
# sc <name> <layout> <command line> — one scenario in its own subshell
sc() {
  printf '### %s\n' "$1"
  chmod -R u+rwx "$_drv_w/conf" 2>/dev/null; rm -rf "$_drv_w/conf" "$_drv_w/home"; mkdir -p "$_drv_w/conf" "$_drv_w/home"
  printf 'FLEET_INC=1\n' > "$_drv_w/conf/inc.sh"
  "$2"
  ( _drv_before=$(_drv_tree); _drv_done=0
    # a conf that ends the shell (an assignment to a read-only name does): its state at that moment
    trap '[ "$_drv_done" = 1 ] || { exec >&3 2>&3; echo "--the shell ended here"; _drv_dump "$?"; sed "s#^[^ ]*: line [0-9]*: ##; s#^[^ ]*: eval: line [0-9]*: ##" "$_drv_w/err"; _drv_tree; }' EXIT
    exec 3>&1
    eval "$3" > "$_drv_w/out" 2> "$_drv_w/err"; _drv_rc=$?; _drv_done=1
    _drv_dump "$_drv_rc"
    echo '--stdout'; cat "$_drv_w/out"
    echo '--stderr'; sed 's#^[^ ]*: line [0-9]*: ##; s#^[^ ]*: eval: line [0-9]*: ##' "$_drv_w/err"
    echo '--files'; _drv_tree
    [ "$_drv_before" = "$(_drv_tree)" ] && echo 'files: as before' )
}
_drv_base() { printf '# base\nFLEET_SESSION="s"\nFLEET_MODEL=base-model\nFLEET_GLOBAL_MAX_SESSIONS=77\nFLEET_CHECK_CMD="make check"\n'; }
_drv_ov() { printf "# claude-fleet: repo '%s' hosted by fleet 's' \342\200\224 written by fleet-repo.sh\nFLEET_REPO=\"%s\"\nFLEET_MAIN=\"/srv/%s\"\nFLEET_BASE_BRANCH=main\nFLEET_GH_TTL=1\n%s" "$1" "$1" "${1##*/}" "${2:-}"; }
lay_plain() { mkdir -p "$_drv_w/conf/fleets/s"; cp "$_drv_t" "$_drv_w/conf/fleets/s/conf"; }
lay_repos_fc() { mkdir -p "$_drv_w/conf/fleets/s/repos"; cp "$_drv_t" "$_drv_w/conf/fleets/s/conf"
  _drv_ov acme/widgets > "$_drv_w/conf/fleets/s/repos/acme-widgets.conf"; echo acme-widgets > "$_drv_w/conf/fleets/s/repos/.order"; }
lay_repos_ov() { mkdir -p "$_drv_w/conf/fleets/s/repos"; _drv_base > "$_drv_w/conf/fleets/s/conf"
  cp "$_drv_t" "$_drv_w/conf/fleets/s/repos/acme-widgets.conf"; echo acme-widgets > "$_drv_w/conf/fleets/s/repos/.order"; }
lay_two() { mkdir -p "$_drv_w/conf/fleets/s/repos"; _drv_base > "$_drv_w/conf/fleets/s/conf"
  _drv_ov acme/widgets 'FLEET_CHECK_CMD="make widgets"\n' > "$_drv_w/conf/fleets/s/repos/acme-widgets.conf"
  _drv_ov beta/gadgets 'FLEET_MODEL=beta-model\nFLEET_DEPLOY_REF=live\nFLEET_CLEANUP=off\n' > "$_drv_w/conf/fleets/s/repos/beta-gadgets.conf"
  _drv_ov 'odd/we ird$name' > "$_drv_w/conf/fleets/s/repos/odd-weirdname.conf"
  printf 'beta-gadgets\nacme-widgets\n' > "$_drv_w/conf/fleets/s/repos/.order"; }
lay_no_order() { lay_two; rm -f "$_drv_w/conf/fleets/s/repos/.order"; }
lay_flat() { _drv_base > "$_drv_w/conf/s.conf"; _drv_base > "$_drv_w/conf/fleet.conf"; _drv_base > "$_drv_w/conf/shell.conf"; _drv_base > "$_drv_w/conf/hub-defaults.conf"; }
lay_both() { lay_flat; mkdir -p "$_drv_w/conf/fleets/s"; printf 'FLEET_MODEL=new-layout\n' > "$_drv_w/conf/fleets/s/conf"; }
lay_none() { :; }
lay_dir() { mkdir -p "$_drv_w/conf/fleets/s/conf" "$_drv_w/conf/fleets/s/repos/acme-widgets.conf"; }
lay_unreadable() { lay_two; chmod 000 "$_drv_w/conf/fleets/s/conf" "$_drv_w/conf/fleets/s/repos/acme-widgets.conf"; }
lay_space() { mkdir -p "$_drv_w/conf/fleets/my fleet/repos"; _drv_base > "$_drv_w/conf/fleets/my fleet/conf"
  _drv_ov acme/widgets > "$_drv_w/conf/fleets/my fleet/repos/acme-widgets.conf"; mkdir -p "$_drv_w/conf/fleets/_/repos"; _drv_base > "$_drv_w/conf/fleets/_/conf"
  _drv_ov acme/widgets > "$_drv_w/conf/fleets/_/repos/acme-widgets.conf"; }
lay_pane() { lay_two; mkdir -p "$_drv_w/home/fake"
  printf '#!/bin/sh\ncase "$*" in *@repo*) printf "beta/gadgets||\\n" ;; *) printf "s\\n" ;; esac\n' > "$_drv_w/home/fake/tmux"; chmod +x "$_drv_w/home/fake/tmux"; }
if [ "$_drv_set" = all ]; then
  for _drv_t in "$_drv_corp"/*.conf; do
    _drv_n=${_drv_t##*/}; _drv_n=${_drv_n%.conf}
    sc "$_drv_n as the fleet conf, no repo: fleet_load_conf" lay_plain 'fleet_load_conf s'
    sc "$_drv_n as the fleet conf, a repo: fleet_load_conf" lay_repos_fc 'fleet_load_conf s'
    sc "$_drv_n as the repo overlay: fleet_load_conf" lay_repos_ov 'fleet_load_conf s'
    sc "$_drv_n as the fleet conf: fleet_load_repo_conf" lay_repos_fc 'fleet_load_repo_conf s acme/widgets'
    sc "$_drv_n as the repo overlay: fleet_load_repo_conf" lay_repos_ov 'fleet_load_repo_conf s acme/widgets'
  done
fi
sc 'the flat legacy conf' lay_flat 'fleet_load_conf s; fleet_conf_file s'
sc 'a reserved name has no flat conf' lay_flat 'for _n in fleet shell hub-defaults; do fleet_load_conf "$_n"; fleet_conf_file "$_n"; echo; done; echo "${FLEET_MODEL-unset}"'
sc 'both layouts: the new one wins' lay_both 'fleet_load_conf s; fleet_conf_file s'
sc 'no conf at all' lay_none 'fleet_load_conf s; echo "rc=$?"; fleet_load_repo_conf s acme/widgets; echo "rc=$?"; fleet_conf_file s; echo; fleet_repo_conf_file s acme/widgets'
sc 'a directory where the conf should be' lay_dir 'fleet_load_conf s; echo "rc=$?"; fleet_load_repo_conf s acme/widgets; echo "rc=$?"'
[ "$(id -u)" = 0 ] || sc 'an unreadable conf and overlay' lay_unreadable 'fleet_load_conf s; echo "rc=$?"; fleet_load_repo_conf s acme/widgets; echo "rc=$?"'
sc 'a session name with a blank, and none' lay_space 'fleet_load_conf "my fleet"; echo "$?${FLEET_REPO-}"; fleet_load_repo_conf "my fleet" acme/widgets; echo "$?"; fleet_load_conf ""; echo "$?${FLEET_REPO-}"; fleet_load_repo_conf "" acme/widgets; echo "$?"; fleet_load_repo_conf; echo "$?"; fleet_conf_file; echo; fleet_conf_file "my fleet"; echo; fleet_repo_conf_file "" ""; echo; fleet_repo_conf_file'
sc 'two repos: the first by .order' lay_two 'fleet_load_conf s'
sc 'two repos, no .order: the first by name' lay_no_order 'fleet_load_conf s'
sc 'a repo that is not hosted' lay_two 'fleet_load_repo_conf s other/repo; echo "rc=$?"'
sc 'a repo by every spelling' lay_two 'for _r in acme/widgets https://example.com/acme/widgets.git http://example.com/acme/widgets/ git@example.com:acme/widgets.git acme/widgets// ACME/Widgets "odd/we ird\$name" "acme/wid	gets" "" "/" "a/b/c" "-x/y" "acme/widgets
"; do fleet_load_repo_conf s "$_r"; printf "%s|%s|%s|" "$?" "${FLEET_REPO-unset}" "${FLEET_MAIN-unset}"; fleet_repo_conf_file s "$_r"; echo; done'
sc 'one repo after another in one shell' lay_two 'fleet_load_repo_conf s beta/gadgets; printf "%s|%s|%s|%s\n" "${FLEET_MODEL-}" "${FLEET_DEPLOY_REF-unset}" "${FLEET_CLEANUP-unset}" "${FLEET_CHECK_CMD-unset}"; fleet_load_repo_conf s acme/widgets; printf "%s|%s|%s|%s\n" "${FLEET_MODEL-}" "${FLEET_DEPLOY_REF-unset}" "${FLEET_CLEANUP-unset}" "${FLEET_CHECK_CMD-unset}"; fleet_load_conf s'
sc 'a subshell capture, as the daemons read it' lay_two '_x=$(fleet_load_conf s >/dev/null 2>&1; printf "%s" "${FLEET_MAIN-}"); echo "$_x"; fleet_repo_conf_get s beta/gadgets FLEET_MODEL; echo; fleet_repo_mains s'
sc "a pane's own repo" lay_pane 'PATH="$_drv_w/home/fake:$PATH"; TMUX=fake TMUX_PANE=%1; fleet_load_conf s'
sc 'a pane of another session: the first repo' lay_pane 'PATH="$_drv_w/home/fake:$PATH"; TMUX=fake TMUX_PANE=%1; fleet_load_conf other; fleet_load_conf s'
sc 'under set -u, no argument' lay_two '( set -u; fleet_load_conf ) ; echo "rc=$?"; ( set -u; fleet_load_repo_conf ); echo "rc=$?"'
DRV
run_drv() {   # <new|old> <all|specials> [VAR=val …] → the dump
  local mode=$1 set=$2; shift 2
  env -u TMUX -u TMUX_PANE FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home" "$@" \
    "${TB[@]}" 600 "$BASH_BIN" "$WORK/drv.sh" "$mode" "$LIB" "$WORK/ref.sh" "$CORP" "$WORK" "$set" 2>&1
}
n_c=0
cmp_drv() {   # <label> <all|specials> [VAR=val …]
  local label=$1 set=$2 n; shift 2
  rm -f "$WORK/awk.new" "$WORK/awk.old"
  run_drv new "$set" "$@" > "$WORK/dump.new"; run_drv old "$set" "$@" > "$WORK/dump.old"
  n=$(grep -c '^### ' "$WORK/dump.new")
  [ "$n" -ge 15 ] || st_fail "C: $label — only $n scenarios ran" "$(tail -5 "$WORK/dump.new")"
  st_eq "C: $label — the old run saw every scenario too" "$n" "$(grep -c '^### ' "$WORK/dump.old")"
  if ! cmp -s "$WORK/dump.new" "$WORK/dump.old"; then
    st_fail "C: $label — a load is not what it was (values, exports, options, stdout, stderr or files)" "$(python3 - "$WORK/dump.old" "$WORK/dump.new" <<'PY'
import difflib, sys
def blocks(p):
    out, name = {}, None
    for line in open(p, errors="replace").read().split("\n"):
        if line.startswith("### "):
            name = line[4:]; out[name] = []
        elif name is not None:
            out[name].append(line)
    return out
old, new = blocks(sys.argv[1]), blocks(sys.argv[2])
bad = [k for k in old if old[k] != new.get(k)] + [k for k in new if k not in old]
print("%d scenario(s) differ; the first: %s" % (len(bad), bad[0] if bad else "?"))
if bad:
    print("\n".join(list(difflib.unified_diff(old.get(bad[0], []), new.get(bad[0], []), "before", "after", lineterm="", n=0))[:24]))
PY
)"
  fi
  # every scenario reported its files, and all but the conf that writes one left them alone
  st_eq "C: $label — every scenario reported its state and its files" "$n" "$(grep -c -e '^--files$' -e '^--the shell ended here$' "$WORK/dump.new")"
  n_c=$((n_c + n))
}
cmp_drv 'the corpus and the layouts' all
[ -s "$WORK/awk.old" ] || st_fail "C: the reference run never called the awk — it is not the old road"
awk_old=$(wc -l < "$WORK/awk.old" | tr -d ' '); awk_new=0; [ -f "$WORK/awk.new" ] && awk_new=$(wc -l < "$WORK/awk.new" | tr -d ' ')
[ "$awk_new" -lt $((awk_old / 8)) ] || st_fail "C: the new run still filtered $awk_new confs through awk (the old one $awk_old): the builtin road is not taken"
unchanged=$(grep -c '^files: as before$' "$WORK/dump.new"); wrote=$(grep -c '^### 37-writes' "$WORK/dump.new"); ended=$(grep -c '^--the shell ended here$' "$WORK/dump.new")
st_eq "C: only the conf that writes a file changed the sandbox" "$((n_c - wrote - ended))" "$unchanged"
[ "$ended" -le 10 ] || st_fail "C: $ended scenarios ended their shell — only the two read-only confs do (10)"
cmp_drv 'per-repo keys set before the lib is read' specials FLEET_CHECK_CMD='make "all the" $things' FLEET_CLEANUP= FLEET_BASE_DEPS='a
b' FLEET_REPO=env/repo FLEET_MAIN=/env/main FLEET_WORKTREE_SETUP="it's" CCQUOTA_FLEET=0
[ -z "$UTF" ] || cmp_drv "the layouts under LC_ALL=$UTF" specials LC_ALL="$UTF"
cmp_drv 'the layouts under a POSIX-mode shell' specials POSIXLY_CORRECT=1
st_ok "C: load — $n_c scenarios, new against the functions as they were: rc, stdout, stderr, every variable and its attributes, options, traps, umask, cwd, files ($awk_old awk runs → $awk_new)"

# ---- D: the per-repo key baseline -----------------------------------------------------------
snap() { env "$@" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/a/conf" "${TB[@]}" 30 "$BASH_BIN" -c '. "$1"
  [ "$_fleet_repo_keys_base" = "$(_fleet_repo_keys_snapshot)" ] || { printf "DIFF\n%s\n--\n%s\n" "$_fleet_repo_keys_base" "$(_fleet_repo_keys_snapshot)"; exit 0; }
  a=$(declare -p $_FLEET_REPO_OVERRIDABLE 2>/dev/null)
  FLEET_CHECK_CMD=changed; FLEET_CLEANUP=changed; FLEET_BASE_DEPS=changed; FLEET_WORKTREE_SETUP=changed
  _fleet_repo_keys_reset
  [ "$a" = "$(declare -p $_FLEET_REPO_OVERRIDABLE 2>/dev/null)" ] || { echo RESET-DIFF; exit 0; }
  printf same' _ "$LIB" 2>&1; }
n_d=0
chk_snap() { st_eq "D: the key baseline with [$*]" same "$(snap "$@")"; n_d=$((n_d + 1)); }
chk_snap L6_NONE=1
chk_snap FLEET_CHECK_CMD=
chk_snap FLEET_CHECK_CMD='make check' FLEET_CLEANUP=off
chk_snap FLEET_CHECK_CMD="it's \"quoted\" \$HOME \`x\` \\ end" FLEET_BASE_DEPS='*  ?[a]'
chk_snap FLEET_WORKTREE_SETUP='line one
line two
' FLEET_CHECK_TIMEOUT='	tab'
chk_snap FLEET_CHECK_CMD="$(printf '\344\270\255\346\226\207 \377')" FLEET_CHECK_REQUIRED=-n
chk_snap FLEET_WORKTREE_SETUP=a FLEET_WORKTREE_SETUP_TIMEOUT=1 FLEET_BASE_DEPS=b FLEET_SLEEP_MCP_RESTARTABLE=c FLEET_CLEANUP=d FLEET_CHECK_CMD=e FLEET_CHECK_TIMEOUT=2 FLEET_CHECK_REQUIRED=f
[ -z "$UTF" ] || chk_snap LC_ALL="$UTF" FLEET_CHECK_CMD="$(printf '\344\270\255 x')"
st_ok "D: snapshot — $n_d environments: the \`printf -v\` baseline is the captured one, and a reset lands on it"

# ---- E: a periodic script's own directory -----------------------------------------------------
IDIOM=$(grep -A1 '^BIN=\${0%/\*}; case' "$BIN/fleet-memguard.sh")
[ "$(printf '%s\n' "$IDIOM" | wc -l | tr -d ' ')" = 2 ] || st_fail "E: fleet-memguard.sh no longer carries the two-line BIN idiom"
for f in fleet-cleanup-daemon.sh worktree-autoclean.sh fleet-install-sync.sh; do
  st_eq "E: $f carries the same two lines" "$IDIOM" "$(grep -A1 '^BIN=\${0%/\*}; case' "$BIN/$f")"
done
mkdir -p "$WORK/e/bin" "$WORK/e/deep"; ln -s "$WORK/e/bin" "$WORK/e/link"
{ printf '%s\n' "$IDIOM"; printf 'printf "%%s" "$BIN"\n'; } > "$WORK/e/bin/new.sh"
printf 'BIN="$(cd "$(dirname "$0")" && pwd)"\nprintf "%%s" "$BIN"\n' > "$WORK/e/bin/old.sh"
n_e=0
chk_bin() {   # <cwd> <dir spelling>
  st_eq "E: BIN for [$2/…] from [$1]" "$(cd "$1" && "$BASH_BIN" "$2/old.sh")" "$(cd "$1" && "$BASH_BIN" "$2/new.sh")"; n_e=$((n_e + 1)); }
chk_bin / "$WORK/e/bin"
chk_bin / "$WORK/e/link"
chk_bin / "$WORK/e/bin/."
chk_bin / "$WORK/e/bin/../bin"
chk_bin / "$WORK/e//bin"
chk_bin / "/$WORK/e/bin"
chk_bin "$WORK/e" bin
chk_bin "$WORK/e/bin" .
chk_bin "$WORK/e/deep" ../bin
st_eq "E: BIN with no slash in \$0" "$(cd "$WORK/e/bin" && "$BASH_BIN" old.sh)" "$(cd "$WORK/e/bin" && "$BASH_BIN" new.sh)"
st_eq "E: an absolute plain \$0 is its own directory" "$WORK/e/bin" "$("$BASH_BIN" "$WORK/e/bin/new.sh")"
st_ok "E: BIN — $((n_e + 1)) spellings of \$0 agree with \`cd \"\$(dirname \"\$0\")\" && pwd\`"

# ---- F: the true process counts ---------------------------------------------------------------
# The kernel's pid counter across one run (st_proc_count): the shell that runs the
# snippet is 1, so 1 means the snippet created nothing. The old loads are counted
# beside the new ones off the reference functions.
_n=$(ps -u "$(id -u)" 2>/dev/null | wc -l | tr -d ' ')
case "$_n" in ''|*[!0-9]*) ;; *) ulimit -u $((_n + 1024)) 2>/dev/null || true ;; esac
# TMPDIR set, as every daemon and pane has it (the client core asks `id` without one)
mkdir -p "$WORK/f/tmp"
export FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/a/conf" FLEET_JOB_LOCK_DIR="$WORK/f/locks" TMPDIR="$WORK/f/tmp"
unset TMUX TMUX_PANE
{ printf '#!/bin/bash\nset -uo pipefail\n%s\n' "$IDIOM"
  printf '. "%s/fleet-job-lib.sh" || exit 1\nfleet_job_guard l6-probe "$@"\nprintf "%%s %%s\\n" "$$" "$FLEET_JOB_PID" > "%s/f/ran"\n' "$BIN" "$WORK"; } > "$WORK/f/job.sh"
# A reading is an upper bound (others' forks only add to it). So: a reading within
# a budget proves it on any host; one over it is red only when three runs between
# quiet windows are all over (st_proc_budget), and is reported otherwise. A budget
# of «the empty shell's count» needs that shell's OWN count, not a bound on it: it
# cannot be under 1 (the shell itself), so a reading of 1 is it; anything else has
# to be three equal readings between quiet windows (st_proc_exact) — or the
# budgets measured from it are reported, not asserted.
count() { st_proc_count 7 "${TB[@]}" 60 "$@" || st_fail "F: the pid counter gave no reading"; }
budget() {   # <label> <budget|base> <was> <cmd>... — the command against it
  local label=$1 max=$2 was=$3 v; shift 3
  if [ "$max" = base ]; then
    max=$base
    if [ -z "$base_ok" ]; then
      count "$@"
      st_ok "F: $label — at most $ST_PROCS (NOT asserted: no undisturbed count of the empty shell on this host — at most $base)"
      return 0
    fi
  fi
  st_proc_budget "$max" 7 "${TB[@]}" 60 "$@"; v=$?
  case "$v" in
    0) st_ok "F: $label — $ST_PROCS, ≤ $max (it was $was)" ;;
    1) st_fail "F: $label — $ST_PROCS processes on a quiet host, want ≤ $max (it was $was): a subshell is back" ;;
    *) st_ok "F: $label — at most ${ST_PROCS:-?} (NOT asserted against $max: the host is busy, others' forks are in the count)" ;;
  esac
}
count "$BASH_BIN" -c ':'; base=$ST_PROCS; base_ok=1
if [ "$base" != 1 ]; then
  if st_proc_exact "${TB[@]}" 60 "$BASH_BIN" -c ':'; then base=$ST_PROCS; else base_ok=''; fi
fi
budget "a shell that sources fleet-lib.sh" base "$((base + 3))" "$BASH_BIN" -c ". '$LIB'"
count "$BASH_BIN" -c ". '$LIB'; . '$WORK/ref.sh'; fleet_load_conf demo"; was=$ST_PROCS
budget "… and loads a fleet conf" base "at most $was" "$BASH_BIN" -c ". '$LIB'; fleet_load_conf demo"
count "$BASH_BIN" -c ". '$LIB'; . '$WORK/ref.sh'; fleet_load_repo_conf demo acme/widgets"; was=$ST_PROCS
budget "… and loads a repo's conf" base "at most $was" "$BASH_BIN" -c ". '$LIB'; fleet_load_repo_conf demo acme/widgets"
rm -f "$WORK/f/ran"
budget "a guarded periodic script, started under its lock as the node daemon starts it" 1 4 python3 "$BIN/fleet_tick_lock.py" run l6-probe "$BASH_BIN" "$WORK/f/job.sh"
read -r _a _b < "$WORK/f/ran" 2>/dev/null || st_fail "F: the guarded script never reached its work"
st_eq "F: the lock's holder is the script itself (one process, no second exec)" "$_a" "$_b"
rm -f "$WORK/f/ran"
budget "the same script taking the lock itself (bash → python → bash, one pid)" 1 7 "$BASH_BIN" "$WORK/f/job.sh"
read -r _a _b < "$WORK/f/ran" 2>/dev/null || st_fail "F: the self-locking script never reached its work"
st_eq "F: …and it is still the process that holds the lock" "$_a" "$_b"

printf 'PASS %s: the lib, a conf load and a repo conf load fork nothing; the old road answers what the builtin one declines\n' "${0##*/}"
