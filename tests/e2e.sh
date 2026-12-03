#!/bin/bash
# mem.ranma end to end: a private, headless ranma server (its own runtime,
# state and config directories, in a tmux server of its own) loading this
# checkout. Never touches a real session, and never a real leftover: the
# leftovers it lists and removes are directories it makes itself, under names
# carrying this script's pid, and the patterns it configures match only those.
#
#   tests/e2e.sh                          with the ranma on PATH
#   RANMA_BIN=~/projects/ranma/target/release/ranma tests/e2e.sh
set -uo pipefail
BIN=${RANMA_BIN:-$(command -v ranma)}
PLUG=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d /tmp/mem-e2e.XXXX); RT=$W/rt; mkdir -p $RT $W/cfg $W/state $W/data $W/cache
SOCK=mem-$$
T() { tmux -L $SOCK "$@"; }
ENV="env -u SSH_CONNECTION -u SSH_TTY -u SSH_CLIENT -u RANMA -u RANMA_SOCKET -u RANMA_PANE -u TMUX -u RANMA_MOBILE XDG_RUNTIME_DIR=$RT XDG_CACHE_HOME=$W/cache XDG_STATE_HOME=$W/state XDG_DATA_HOME=$W/data RANMA_CONFIG_DIR=$W/cfg RANMA_NO_UPDATE_CHECK=1 SHELL=/bin/bash"
RL() { $ENV RANMA_SOCKET=$RT/ranma/1.sock $BIN lua "$1" 2>&1; }
P=memtest$$
SLEEPERS=()
cleanup() {
  T kill-server 2>/dev/null; $ENV $BIN kill 1 >/dev/null 2>&1
  for s in "${SLEEPERS[@]}"; do kill "$s" 2>/dev/null; done
  rm -rf "$W" /tmp/"$P"-* /tmp/"$P"q.* "$W"/target
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; T capture-pane -p -t desk 2>/dev/null | tail -30; exit 1; }
screen() { T capture-pane -p -t desk; }
until_screen() { for _ in $(seq 60); do screen | grep -q -- "$1" && return 0; sleep 0.25; done; return 1; }

cat > $W/cfg/init.lua <<LUA
ranma.set { plugin_manager = "none" }
assert(ranma.packadd("$PLUG"))
ranma.set { mem = { leftovers = "$P-<pid>, ${P}q.*", min_age = 5, heavy_below = 1024 } }
ranma.bar { right = { "memguard" } }
LUA
$ENV $BIN --check-config >/dev/null 2>&1 || { $ENV $BIN --check-config; fail "check-config"; }
echo "ok   loads (check-config)"

# The leftovers, all old enough to pass every age rule but the young one.
old() { touch -h -d '3 hours ago' "$1"; find "$1" -exec touch -h -d '3 hours ago' {} +; }
DEAD=$(sh -c 'echo $$'); [ -e /proc/$DEAD ] && fail "pid $DEAD is alive"
sleep 600 & ALIVE=$!; SLEEPERS+=($ALIVE)
mkdir /tmp/$P-$DEAD && head -c 300000 /dev/zero > /tmp/$P-$DEAD/blob && old /tmp/$P-$DEAD        # owner gone: listed
mkdir /tmp/$P-$ALIVE && old /tmp/$P-$ALIVE                                                       # owner alive: never
mkdir /tmp/$P-$$ && printf '{"pid":%s,"pidns":"%s","start":"1"}' $$ "$(readlink /proc/self/ns/pid)" \
  > /tmp/$P-$$/.kumiko-run-root.json && old /tmp/$P-$$                                           # pid reused: listed
mkdir /tmp/${P}q.old && old /tmp/${P}q.old                                                        # no owner, quiet: listed
mkdir /tmp/${P}q.young                                                                            # no owner, young: never
mkdir /tmp/${P}q.held && old /tmp/${P}q.held
(cd /tmp/${P}q.held && exec sleep 600) & SLEEPERS+=($!)                                           # held as a cwd: never
mkdir -p $W/target && echo keep > $W/target/file && ln -s $W/target /tmp/$P-$((DEAD + 100000))   # a link: never
sleep 0.3

T new-session -d -s desk -x 140 -y 40 "bash --norc"
T send-keys -t desk "$ENV $BIN attach 1" Enter
for _ in $(seq 40); do [ "$(RL 'return true')" = true ] && break; sleep 0.25; done
until_screen "free" || fail "the bar module shows nothing"
screen | grep -q "/tmp .* · .* free" || fail "the bar module does not read /tmp N · N free"
echo "ok   the bar module: $(screen | grep -o '/tmp [^ ]* · [^ ]* free')"

RL 'ranma.emit("mem_open")' >/dev/null
until_screen "to take back" || fail "the screen found no leftovers"
s=$(screen)
for want in "$P-$DEAD" "$P-$$" "${P}q.old"; do
  echo "$s" | grep -q -- "$want" || fail "$want is not listed"
done
for never in "$P-$ALIVE" "${P}q.young" "${P}q.held" "$P-$((DEAD + 100000))"; do
  echo "$s" | grep -q -- "$never" && fail "$never is listed"
done
echo "$s" | grep -q "pid $DEAD is gone" || fail "the reason is not shown"
echo "ok   lists the dead owner's, the reused pid's and the quiet one; not the live, held, young or linked"

T send-keys -t desk -l D; sleep 0.5
screen | grep -q "Remove 3 directories" || fail "D does not ask"
T send-keys -t desk -l y
for _ in $(seq 40); do [ -e /tmp/$P-$DEAD ] || [ -e /tmp/$P-$$ ] || [ -e /tmp/${P}q.old ] || break; sleep 0.25; done
[ -e /tmp/$P-$DEAD ] && fail "the dead owner's directory is still there"
[ -e /tmp/$P-$$ ] && fail "the reused pid's directory is still there"
[ -e /tmp/${P}q.old ] && fail "the quiet one is still there"
for kept in /tmp/$P-$ALIVE /tmp/${P}q.young /tmp/${P}q.held /tmp/$P-$((DEAD + 100000)) $W/target/file; do
  [ -e "$kept" ] || fail "$kept was removed"
done
echo "ok   D then y removes the three, and nothing else (the link's target intact)"

# Asked, then refused: esc keeps it.
mkdir /tmp/$P-$DEAD && old /tmp/$P-$DEAD
RL 'ranma.emit("mem_open")' >/dev/null
until_screen "$P-$DEAD" || fail "the new leftover is not listed"
T send-keys -t desk -l d; sleep 0.5
T send-keys -t desk Escape; sleep 0.5
[ -e /tmp/$P-$DEAD ] || fail "esc removed it"
echo "ok   d then esc keeps it"
T send-keys -t desk Escape; sleep 0.3

# A heavy command, from a shell mark carrying its command line.
T send-keys -t desk "printf '\\e]133;A\\a\\e]133;C;cmdline_url=yarn%%20run%%20test%%3Ae2e\\a'" Enter
until_screen "low on RAM for test:e2e" || fail "no toast for a heavy command"
echo "ok   a heavy command with RAM short gets a toast"
echo "mem e2e: ok"
