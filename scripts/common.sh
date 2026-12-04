# shellcheck shell=bash
# Shared helpers for EVERY chromeos-linux script: the build ones (scripts/,
# chromeos-bin/), the runtime ones (setup-system.sh, smoke-test.sh) and the
# session (session/). Sourced, not executed.
#
# A script sets ASH_MSG_PREFIX before sourcing, so the shared log/die/note keep
# reading as if they were local to that script:
#
#   ASH_MSG_PREFIX="setup-system: "  ->  "setup-system: error: ..."
#   ASH_MSG_PREFIX="[session] "      ->  "[session] error: ..."
#
# Leaving it unset (the build scripts) preserves the plain historical wording
# ("error: ..."). The prefix is read at CALL time, so setting it after the
# source line works too.
: "${ASH_MSG_PREFIX:=}"

if [ -z "${ASH_ROOT:-}" ]; then
  ASH_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
export ASH_ROOT

# die <message> — report on stderr and abort.
die() {
  printf '%serror: %s\n' "$ASH_MSG_PREFIX" "$*" >&2
  exit 1
}

# log <message> — progress/warnings on stderr.
log() {
  printf '%s%s\n' "$ASH_MSG_PREFIX" "$*" >&2
}

# note <message> — results on stdout.
note() {
  printf '%s%s\n' "$ASH_MSG_PREFIX" "$*"
}

# need <command> [install hint]
need() {
  command -v "$1" >/dev/null 2>&1 || die "missing '$1' — $2"
}

# have <command> -> 0 if present
have() {
  command -v "$1" >/dev/null 2>&1
}

APT_HINT="Debian/Ubuntu: apt install"
PAC_HINT="Arch: pacman -S"

# sif_blob_va <binary> <function-va> [window-bytes] -> 0x...
#   The exo dmabuf format table (the SIF blob) is the target of the first
#   rip-relative movups load in PopulateMappableDrmFormatsForExo; objdump
#   prints that target after '#'. Both the build and verify locate the same
#   anchor, so the parser lives here instead of being duplicated. POSIX awk
#   only: match() gives RSTART/RLENGTH, no gawk extensions. It drains the
#   whole (small) window instead of exiting on the first hit: closing the
#   pipe early would SIGPIPE objdump and, under pipefail, fail the caller.
#   Prints nothing when the function has no such load.
sif_blob_va() {
  local binary=$1 va=$2 window=${3:-0x1000}
  objdump -d --start-address="$va" --stop-address="$(( va + window ))" "$binary" 2>/dev/null |
    awk '/movups/ { if (!done && match($0, /#[ \t]+(0x)?[0-9a-f]+/)) {
      s = substr($0, RSTART, RLENGTH); sub(/^#[ \t]+/, "", s);
      sub(/^0x/, "", s); print "0x" s; done = 1 } }'
}

# --- instruction anchors ----------------------------------------------------
# These locate patch sites from the code around them instead of from a
# hand-maintained "function + 0xNN" offset. They print every candidate, one
# VA per line; find_unique_va() below turns that into "exactly one or fail".
# POSIX awk only, so verify.sh does not need gawk.

# find_call_va <binary> <start-va> <end-va> <target-va>
#   Direct `call <target>` instructions inside [start, end).
find_call_va() {
  local binary=$1 start=$2 end=$3 target
  target=$(printf '%x' "$4")
  objdump -d --start-address="$start" --stop-address="$end" "$binary" 2>/dev/null |
    TARGET="$target" awk '
      function norm(s) {
        sub(/^0x/, "", s); sub(/^0+/, "", s)
        return (s == "" ? "0" : s)
      }
      /^[ \t]*[0-9a-f]+:/ {
        addr = $1; sub(/:$/, "", addr)
        for (i = 2; i <= NF; i++)
          if ($i == "call" || $i == "callq") {
            t = $(i + 1)
            if (t !~ /^\*/ && norm(t) == ENVIRON["TARGET"]) {
              print "0x" addr
              break
            }
          }
      }'
}

# find_lea_to_va <binary> <start-va> <end-va> <target-va>
#   A rip-relative `lea` whose objdump comment names <target-va>.
find_lea_to_va() {
  local binary=$1 start=$2 end=$3 target
  target=$(printf '%x' "$4")
  objdump -d --start-address="$start" --stop-address="$end" "$binary" 2>/dev/null |
    TARGET="$target" awk '
      function norm(s) {
        sub(/^0x/, "", s); sub(/^0+/, "", s)
        return (s == "" ? "0" : s)
      }
      /^[ \t]*[0-9a-f]+:/ {
        addr = $1; sub(/:$/, "", addr)
        islea = 0
        for (i = 2; i <= NF; i++)
          if ($i == "lea" || $i == "leaq") islea = 1
        if (!islea) next
        for (i = 2; i < NF; i++)
          if ($i == "#" && norm($(i + 1)) == ENVIRON["TARGET"]) {
            print "0x" addr
            break
          }
      }'
}

# find_after_insn_va <binary> <start-va> <end-va> <anchor-regex> <next-regex>
#   The immediate next instruction after the first line matching
#   <anchor-regex>, provided it matches <next-regex>. Used where the patch
#   site has no symbol of its own but is fixed relative to a recognisable
#   neighbouring instruction. Being strict here matters: silently searching
#   further ahead could patch a later branch instead of the intended one.
find_after_insn_va() {
  local binary=$1 start=$2 end=$3
  objdump -d --start-address="$start" --stop-address="$end" "$binary" 2>/dev/null |
    ANCHOR_RE=$4 NEXT_RE=$5 awk '
      /^[ \t]*[0-9a-f]+:/ {
        addr = $1; sub(/:$/, "", addr)
        if (!seen) {
          if ($0 ~ ENVIRON["ANCHOR_RE"]) seen = 1
          next
        }
        if ($0 ~ ENVIRON["NEXT_RE"]) print "0x" addr
        exit
      }'
}

# find_unique_va <finder> <args...>
#   Print the one VA the finder returns; fail (with candidates on stderr)
#   when the anchor is missing or matches more than once.
find_unique_va() {
  local finder=$1
  shift
  local out n
  out=$("$finder" "$@") || return 1
  n=$(printf '%s\n' "$out" | awk 'NF { n++ } END { print n + 0 }')
  if [ "$n" -eq 0 ]; then
    printf 'anchor not found\n' >&2
    return 1
  fi
  if [ "$n" -ne 1 ]; then
    printf 'anchor is ambiguous (%s matches):\n%s\n' "$n" "$out" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

# read_hex_at <file> <file-offset> <count> -> lowercase hex
read_hex_at() {
  dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null |
    od -An -v -tx1 | tr -d ' \n'
}

# read_i8_at <file> <file-offset> -> signed decimal byte
read_i8_at() {
  local h v
  h=$(read_hex_at "$1" "$2" 1) || return 1
  [ -n "$h" ] || return 1
  v=$((16#$h))
  if [ "$v" -ge 128 ]; then v=$((v - 256)); fi
  printf '%s\n' "$v"
}
