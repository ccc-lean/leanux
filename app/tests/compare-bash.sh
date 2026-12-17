#!/bin/sh
# lean-sh 與 bash 對照：同腳本分別以 bash / lean-sh 執行，比 stdout 與 exit code。
# 需先建 app/build/lean-sh（run-sh.sh 會先建再呼叫本 script）。
set -u
cd "$(dirname "$0")/../.."
LEAN_SH=app/build/lean-sh
if [ ! -x "$LEAN_SH" ]; then
  echo "compare-bash: $LEAN_SH 不存在，請先跑 sh app/tests/run-sh.sh" >&2
  exit 1
fi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"
printf 'alpha beta\ngamma\n' > input.txt
printf 'echo sourced-$1\n' > lib.sh

pass=0; fail=0
run_case() {
  name=$1; script=$2; shift 2
  printf '%s\n' "$script" > case.sh
  bash_out=$(bash case.sh "$@" 2>/dev/null); bash_code=$?
  lean_out=$("$OLDPWD/$LEAN_SH" case.sh "$@" 2>/dev/null); lean_code=$?
  if [ "$bash_out" = "$lean_out" ] && [ "$bash_code" = "$lean_code" ]; then
    pass=$((pass + 1)); echo "PASS $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name (bash code=$bash_code lean code=$lean_code)"
    echo "--- bash ---"; printf '%s\n' "$bash_out"
    echo "--- lean-sh ---"; printf '%s\n' "$lean_out"
  fi
}

run_case "if-elif-else" 'x=3; if [ $x -gt 5 ]; then echo big; elif [ $x -eq 3 ]; then echo three; else echo small; fi'
run_case "for-list" 'for i in a b c; do printf "%s," $i; done; echo'
run_case "for-positional" 'for a; do echo "arg=$a"; done' one "two words"
run_case "while-sum" 'i=0; s=0; while [ $i -lt 5 ]; do i=$((i+1)); s=$((s+i)); done; echo sum=$s'
run_case "until" 'i=0; until [ $i -ge 3 ]; do i=$((i+1)); done; echo until=$i'
run_case "break-continue" 'for i in 1 2 3 4 5; do if [ $i -eq 2 ]; then continue; fi; if [ $i -eq 5 ]; then break; fi; printf %s $i; done; echo'
run_case "for-arith" 'for ((j=0; j<3; j++)); do printf %d $j; done; echo'
run_case "case-glob" 'case hello in h*) echo H;; *) echo other;; esac; case xyz in a|b) echo AB;; x*) echo X;; esac'
run_case "function-local-return" 'greet() { local m="hi $1"; echo "$m n=$#"; return 7; }; greet world; echo ret=$?'
run_case "function-recursion" 'fact() { if [ $1 -le 1 ]; then echo 1; else local p=$(fact $(($1-1))); echo $(($1 * p)); fi; }; fact 5'
run_case "function-pipeline" 'greet() { echo hello-$1; }; greet pipe | tr a-z A-Z'
run_case "arith" 'x=5; echo $((x * 2 + 1)) $(( (x + 3) / 2 )) $((-7 / 2)) $((-7 % 2)) $((x > 3 ? 10 : 20))'
run_case "arith-command" 'x=1; ((x++)); ((x += 5)); echo x=$x; ((x > 3)) && echo gt'
run_case "cmd-subst" 'y=$(echo sub; echo shell); echo "subst=$y"; echo `echo backtick`'
run_case "param-expand" 'p=/usr/local/bin; echo ${NOPE:-fallback} ${p##*/} ${p%/*} ${p/local/share} ${p:5:5} ${#p}'
run_case "dollar-at" 'printf "[%s]" "$@"; echo; echo count=$# first=$1' "a b" c
run_case "word-splitting" 'list="x y z"; for w in $list; do printf "%s." $w; done; echo'
run_case "test-builtin" 'test -d /tmp && echo dir; [ 5 -lt 3 ] || echo not-lt; [ abc = abc ] && echo eq; [ -z "" ] && echo empty; [ ! -e /no-such-leanux ] && echo missing'
run_case "bracket" '[[ hello == h* ]] && echo glob; [[ abc != a* ]] || echo not-ne; [[ 3 -gt 2 && x == x ]] && echo logic'
run_case "read-redirect" 'read a b < input.txt; echo "a=$a b=$b"'
run_case "herestring" 'read x <<< hello-here; echo $x'
run_case "shift" 'shift; echo $1 $#; shift 2; echo left=$#' one two three
run_case "set-e" 'set -e; echo before; false; echo after'
run_case "set-e-exempt" 'set -e; false && echo no; echo alive; ! true; echo neg-ok'
run_case "printf" 'printf "%s-%05d-%x\n" val 42 255; printf "[%s]\n" a b'
run_case "dup21" 'sh -c "echo out; echo err >&2" 2>&1 | cat'
run_case "compound-redirect" 'for i in 1 2; do echo line$i; done > out.txt; cat out.txt'
run_case "subshell-group" 'v=outer; (v=inner; echo $v); echo $v; { echo grouped; } | tr a-z A-Z'
run_case "eval-source" 'cmd="echo evaluated"; eval $cmd; source lib.sh arg1'
run_case "exit-code" 'echo before-exit; exit 3; echo after'
run_case "multiline" 'echo one
# comment
for i in 1 2
do
  echo "item $i"
done
if true
then
  echo then-branch
fi'
run_case "nested-loops" 'for i in 1 2; do for j in a b; do printf "%s%s " $i $j; done; done; echo'
run_case "string-ops" 's=hello; echo ${s^^} ${s:1:3} ${#s}' 

echo "compare-bash: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
