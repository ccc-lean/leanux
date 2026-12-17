import Sh

set_option maxRecDepth 8192

/-! lean-sh 測試：解析單元 + 實際執行（echo|wc、redirect、變數、cd/pwd、exit code）。
    由 app/tests/run-sh.sh 編譯連結後執行（Sh.lean 的 main 以 sed 改名副本 import，
    避免與本檔 main 重複宣告）。 -/
open Sh

private def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

private def wordsOf (line : String) : Array String :=
  match parse line with
  | .ok pipes =>
    if pipes.isEmpty || pipes[0]!.cmds.isEmpty then #[]
    else pipes[0]!.cmds[0]!.argv.map (expandWord #[] 0 0)
  | .error _ => #["<error>"]

def main : IO UInt32 := do
  let results ← IO.mkRef (#[] : Array Bool)
  let t (name : String) (cond : Bool) : IO Unit := do
    results.modify (·.push (← check name cond))

  -- 解析單元
  t "parse simple" (wordsOf "echo hello world" == #["echo", "hello", "world"])
  t "parse quotes" (wordsOf "echo 'a b' \"c d\"" == #["echo", "a b", "c d"])
  t "parse empty quote" (wordsOf "echo '' x" == #["echo", "", "x"])
  t "parse escape" (wordsOf "echo a\\ b" == #["echo", "a b"])
  t "parse comment" (wordsOf "echo hi # comment" == #["echo", "hi"])
  match parse "echo a | wc -c | cat" with
  | .ok pipes => t "parse pipeline 3" (pipes.size == 1 && pipes[0]!.cmds.size == 3)
  | .error _ => t "parse pipeline 3" false
  match parse "echo hi > out.txt 2> err.txt < in.txt" with
  | .ok pipes =>
    let r := pipes[0]!.cmds[0]!.redirects
    t "parse redirects" (r.size == 3 && r[0]!.kind == "out" && r[1]!.kind == "err"
      && r[2]!.kind == "in")
  | .error _ => t "parse redirects" false
  match parse "echo hi >> log & echo next ; echo last" with
  | .ok pipes =>
    t "parse append+bg+seq" (pipes.size == 3 && pipes[0]!.background
      && pipes[0]!.cmds[0]!.redirects[0]!.kind == "append"
      && !pipes[1]!.background && !pipes[2]!.background)
  | .error _ => t "parse append+bg+seq" false
  t "parse unclosed quote" (match parse "echo 'abc" with | .error _ => true | .ok _ => false)
  t "parse redir no file" (match parse "echo hi >" with | .error _ => true | .ok _ => false)
  t "parse empty line" (match parse "   " with | .ok p => p.isEmpty | .error _ => false)

  -- 變數展開（純函數）
  let env : Env := #[("NAME", "lean"), ("HOME", "/home/x")]
  t "expand var" (expandText env 0 0 "hi $NAME!" == "hi lean!")
  t "expand brace" (expandText env 0 0 "${NAME}x" == "leanx")
  t "expand code" (expandText env 42 0 "code=$?" == "code=42")
  t "expand undefined" (expandText env 0 0 "a$NOPE b" == "a b")
  t "single quote no expand"
    (match parse "echo '$NAME'" with
     | .ok p => expandWord env 0 0 p[0]!.cmds[0]!.argv[1]! == "$NAME"
     | .error _ => false)
  t "tilde" (match parse "cd ~/sub" with
     | .ok p => expandWord env 0 0 p[0]!.cmds[0]!.argv[1]! == "/home/x/sub"
     | .error _ => false)

  -- 實際執行
  let st ← initialState
  let (st, code, out) ← evalLine st "echo hello | wc -c" true
  t "exec echo|wc" (code == 0 && out.replace "\n" "" == "6")
  let (st, code, out) ← evalLine st "echo a b c | tr a-z A-Z" true
  t "exec pipeline tr" (code == 0 && out == "A B C\n")
  let tmp := "/tmp/leanux_sh_check.txt"
  let (st, code, _) ← evalLine st s!"echo redirected > {tmp}" true
  let (st, code2, out) ← evalLine st s!"cat {tmp}" true
  t "exec redirect+cat" (code == 0 && code2 == 0 && out == "redirected\n")
  let (st, _, _) ← evalLine st s!"echo more >> {tmp}" true
  let (st, _, out) ← evalLine st s!"cat {tmp} | wc -l" true
  t "exec append" (out.replace "\n" "" == "2")
  let (st, code, out) ← evalLine st "export GREETING=hi-lean" true
  let (st, code2, out2) ← evalLine st "echo $GREETING" true
  t "exec export+expand" (code == 0 && code2 == 0 && out2 == "hi-lean\n")
  let (st, _, out) ← evalLine st "cd /tmp" true
  let (st, code, out) ← evalLine st "pwd" true
  t "exec cd/pwd" (code == 0 && out == "/tmp\n")
  let (st, code, _) ← evalLine st "false" true
  t "exec exit code false" (code == 1)
  let (st, code, out) ← evalLine st "echo $?" true
  t "exec dollar-question" (out == "1\n")
  let (st, code, _) ← evalLine st "no-such-command-leanux" true
  t "exec not found 127" (code == 127)
  let (st, code, out) ← evalLine st "sleep 0.2 & echo bg-started" true
  t "exec background" (code == 0 && out.contains "bg-started")
  let (st, code, _) ← evalLine st "wait" true
  t "exec wait" (code == 0 && st.jobs.isEmpty)
  let (_, code, out) ← evalLine st "echo one; echo two" true
  t "exec sequence" (code == 0 && out == "one\ntwo\n")
  let (_, code, _) ← evalLine st "echo 'unclosed" true
  t "exec parse error code" (code == 2)

  -- v0.7：&& / || 短路
  let (st, code, out) ← evalLine st "true && echo yes-and" true
  t "exec && run" (code == 0 && out == "yes-and\n")
  let (st, code, out) ← evalLine st "false && echo no-and" true
  t "exec && skip" (code == 1 && out == "")
  let (st, code, out) ← evalLine st "false || echo yes-or" true
  t "exec || run" (code == 0 && out == "yes-or\n")
  let (st, code, out) ← evalLine st "true || echo no-or" true
  t "exec || skip" (code == 0 && out == "")
  let (st, code, out) ← evalLine st "false && echo a || echo b" true
  t "exec && || chain" (code == 0 && out == "b\n")
  t "parse && trailing error"
    (match parse "echo hi &&" with | .error _ => true | .ok _ => false)
  t "parse || leading error"
    (match parse "|| echo hi" with | .error _ => true | .ok _ => false)

  -- v0.7：glob 展開（/tmp 下建檔，cd 過去）
  let _ ← evalLine st "mkdir -p /tmp/leanux_glob && touch /tmp/leanux_glob/a.txt /tmp/leanux_glob/b.txt /tmp/leanux_glob/c.log" true
  let (st, _, out) ← evalLine st "cd /tmp/leanux_glob" true
  let (st, code, out) ← evalLine st "echo *.txt" true
  t "exec glob star" (code == 0 && out == "a.txt b.txt\n")
  let (st, _, out) ← evalLine st "echo ?.log" true
  t "exec glob question" (out == "c.log\n")
  let (st, _, out) ← evalLine st "echo '*.txt'" true
  t "exec glob quoted literal" (out == "*.txt\n")
  let (st, _, out) ← evalLine st "echo *.zzz" true
  t "exec glob no match literal" (out == "*.zzz\n")
  t "globMatch pure" (globMatch "a*c" "abbc" && !globMatch "a*c" "abd"
    && globMatch "?" "x" && !globMatch "?" "xy")

  -- v0.7：VAR=val 前綴賦值
  let (st, code, out) ← evalLine st "FOO=bar env | grep ^FOO=" true
  t "exec prefix assign env" (code == 0 && out == "FOO=bar\n")
  let (st, _, out) ← evalLine st "echo [$FOO]" true
  t "exec prefix assign not persist" (out == "[]\n")
  let (st, code, _) ← evalLine st "BAZ=qux" true
  let (st, _, out) ← evalLine st "echo $BAZ" true
  t "exec assign only persist" (code == 0 && out == "qux\n")

  -- v0.7：job control jobs/fg/bg + 完成通知
  let (st, code, out) ← evalLine st "sleep 0.3 &" true
  t "exec job started" (code == 0 && st.jobs.size == 1)
  let (st, code, out) ← evalLine st "jobs" true
  t "exec jobs list" (code == 0 && out.contains "Running" && out.contains "sleep")
  let (st, code, out) ← evalLine st "bg" true
  t "exec bg" (code == 0 && out.contains "&")
  let (st, code, out) ← evalLine st "fg" true
  t "exec fg waits" (code == 0 && st.jobs.isEmpty)
  let (st, code, _) ← evalLine st "fg %99" true
  t "exec fg no job" (code == 1)
  let (st, _, _) ← evalLine st "true &" true
  IO.sleep 200
  let (st, _, out) ← evalLine st "echo after-bg" true
  t "exec job done notice" (out.contains "Done(0)" && out.contains "after-bg"
    && st.jobs.isEmpty)

  -- v0.7：歷史 !! / !n / history builtin
  let stH : State := { st with history := #["echo first", "echo second"] }
  let (stH, code, out) ← evalLine stH "!!" true
  t "exec history bangbang" (code == 0 && out == "second\n")
  let (stH, code, out) ← evalLine stH "!1" true
  t "exec history bangn" (code == 0 && out == "first\n")
  let (_, code, _) ← evalLine stH "!99" true
  t "exec history not found" (code == 1)
  let (_, _, out) ← evalLine stH "history" true
  t "exec history builtin" (out.contains "1  echo first" && out.contains "echo second")
  t "expandHistory quoted"
    (match expandHistory #["echo x"] "echo '!!'" with
      | .ok v => v == "echo '!!'" | .error _ => false)

  -- v1.2：控制結構 / 函數 / 算術 / 替換 / test
  let run (st : State) (script : String) := evalScriptText st script true
  t "parseScript if" (match parseScript "if true; then echo a; fi" with
    | .ok _ => true | .error _ => false)
  t "parseScript syntax error" (match parseScript "if true; echo a" with
    | .error _ => true | .ok _ => false)
  t "arith precedence" (match evalArith #[] "2 + 3 * 4" with
    | .ok (14, _) => true | _ => false)
  t "arith trunc div" (match evalArith #[] "-7 / 2" with
    | .ok (-3, _) => true | _ => false)
  t "arith mod sign" (match evalArith #[] "-7 % 2" with
    | .ok (-1, _) => true | _ => false)
  t "arith compare ternary" (match evalArith #[] "3 > 2 ? 10 : 20" with
    | .ok (10, _) => true | _ => false)
  t "arith assign inc" (match evalArith #[("x", "5")] "x += 2" with
    | .ok (7, env) => envGet env "x" == "7" | _ => false)
  t "arith bitwise hex" (match evalArith #[] "0xF0 & 0x0F | 0x100" with
    | .ok (256, _) => true | _ => false)
  t "arith div zero" (match evalArith #[] "1 / 0" with
    | .error _ => true | .ok _ => false)

  let st0 ← initialState
  let (st0, code, out) ← run st0 "if [ 3 -gt 2 ]; then echo big; elif true; then echo mid; else echo small; fi"
  t "exec if elif" (code == 0 && out == "big\n")
  let (st0, _, out) ← run st0 "if false; then echo a; elif false; then echo b; else echo c; fi"
  t "exec if else" (out == "c\n")
  let (st0, _, out) ← run st0 "for i in a b c; do printf '%s,' $i; done; echo"
  t "exec for list" (out == "a,b,c,\n")
  let stPos := { st0 with positional := #["p1", "p2"] }
  let (_, _, out) ← run stPos "for a; do echo \"arg=$a\"; done"
  t "exec for positional" (out == "arg=p1\narg=p2\n")
  let (st0, _, out) ← run st0 "i=0; s=0; while [ $i -lt 5 ]; do i=$((i+1)); s=$((s+i)); done; echo sum=$s"
  t "exec while arith" (out == "sum=15\n")
  let (st0, _, out) ← run st0 "i=0; until [ $i -ge 3 ]; do i=$((i+1)); done; echo until=$i"
  t "exec until" (out == "until=3\n")
  let (st0, _, out) ← run st0 "for i in 1 2 3 4; do if [ $i -eq 2 ]; then continue; fi; if [ $i -eq 4 ]; then break; fi; printf '%s' $i; done; echo"
  t "exec break continue" (out == "13\n")
  let (st0, _, out) ← run st0 "for ((j=0; j<3; j++)); do printf '%d' $j; done; echo"
  t "exec for arith" (out == "012\n")
  let (st0, _, out) ← run st0 "case hello in h*) echo H;; *) echo other;; esac"
  t "exec case glob" (out == "H\n")
  let (st0, _, out) ← run st0 "case xyz in a|b) echo AB;; x*) echo X;; *) echo star;; esac"
  t "exec case alt" (out == "X\n")
  let (st0, _, out) ← run st0 "case nomatch in a) echo A;; esac; echo after"
  t "exec case no match" (out == "after\n")
  let (st0, code, out) ← run st0 "greet() { local m=\"hi $1\"; echo \"$m n=$#\"; return 7; }; greet world; echo ret=$?"
  t "exec function local return" (code == 0 && out == "hi world n=1\nret=7\n")
  let (st0, _, out) ← run st0 "m=outer; f() { local m=inner; echo $m; }; f; echo $m"
  t "exec local scope" (out == "inner\nouter\n")
  let (st0, _, out) ← run st0 "fact() { if [ $1 -le 1 ]; then echo 1; else local p=$(fact $(($1-1))); echo $(($1 * p)); fi; }; fact 5"
  t "exec function recursion" (out == "120\n")
  let (st0, _, out) ← run st0 "greet2() { echo hello-$1; }; greet2 pipe | tr a-z A-Z"
  t "exec function pipeline" (out == "HELLO-PIPE\n")
  let (st0, _, out) ← run st0 "function hi { echo fn-$1; }; hi there"
  t "exec function keyword" (out == "fn-there\n")
  let (st0, _, out) ← run st0 "echo $((2 + 3 * 4)) $(( (2 + 3) * 4 ))"
  t "exec arith expand" (out == "14 20\n")
  let (st0, _, out) ← run st0 "x=$(echo sub; echo shell); echo \"subst=$x\""
  t "exec cmd subst" (out == "subst=sub\nshell\n")
  let (st0, _, out) ← run st0 "echo `echo backtick`"
  t "exec backtick" (out == "backtick\n")
  let (st0, _, out) ← run st0 "echo ${NOPE:-fallback} ${#HOME}"
  t "exec param default len" (out.startsWith "fallback " && out != "fallback \n")
  let (st0, _, out) ← run st0 "echo ${NEWV:=assigned} $NEWV"
  t "exec param assign" (out == "assigned assigned\n")
  let (st0, _, out) ← run st0 "p=/usr/local/bin; echo ${p##*/} ${p%/*} ${p/local/share} ${p:5:5}"
  t "exec param strip subst substr" (out == "bin /usr/local /usr/share/bin local\n")
  let stPos := { st0 with positional := #["a b", "c"] }
  let (_, _, out) ← run stPos "printf '[%s]' \"$@\"; echo"
  t "exec dollar-at quoted" (out == "[a b][c]\n")
  let (_, _, out) ← run stPos "echo count=$# first=$1"
  t "exec positional vars" (out == "count=2 first=a b\n")
  let (st0, _, out) ← run st0 "list='x y z'; for w in $list; do printf '%s.' $w; done; echo"
  t "exec word splitting" (out == "x.y.z.\n")
  let (st0, code, out) ← run st0 "test -d /tmp && echo dir; test -f /tmp && echo file; [ 5 -lt 3 ] || echo not-lt; [ abc = abc ] && echo eq; [ -z '' ] && echo empty"
  t "exec test builtin" (code == 0 && out == "dir\nnot-lt\neq\nempty\n")
  let (st0, _, out) ← run st0 "[[ hello == h* ]] && echo glob; [[ abc != a* ]] || echo not-ne; [[ 3 -gt 2 && x == x ]] && echo logic"
  t "exec bracket glob" (out == "glob\nnot-ne\nlogic\n")
  let _ ← run st0 "printf 'alpha beta\\ngamma\\n' > /tmp/leanux_read.txt"
  let (st0, _, out) ← run st0 "read a b < /tmp/leanux_read.txt; echo \"a=$a b=$b\""
  t "exec read redirect" (out == "a=alpha b=beta\n")
  let (st0, _, out) ← run st0 "read x <<< hello-herestring; echo $x"
  t "exec herestring" (out == "hello-herestring\n")
  let stPos := { st0 with positional := #["one", "two", "three"] }
  let (_, _, out) ← run stPos "shift; echo $1 $#; shift 2; echo left=$#"
  t "exec shift" (out == "two 2\nleft=0\n")
  let (st0, code, out) ← run st0 "set -e; echo before; false; echo after"
  t "exec set -e stops" (code == 1 && out == "before\n")
  let st0 := { st0 with shouldExit := false, errexit := false, exitCode := 0 }
  let (st0, code, out) ← run st0 "set -e; false && echo no; echo alive; set +e; false; echo still"
  t "exec set -e exempt" (code == 0 && out == "alive\nstill\n")
  let st0 := { st0 with shouldExit := false, errexit := false, exitCode := 0 }
  let (st0, _, out) ← run st0 "set -- x y; echo $# $2"
  t "exec set positional" (out == "2 y\n")
  let (st0, _, out) ← run st0 "printf '%s-%05d-%x\\n' val 42 255"
  t "exec printf" (out == "val-00042-ff\n")
  let (st0, _, out) ← run st0 "echo -e 'a\\tb'"
  t "exec echo -e" (out == "a\tb\n")
  let (st0, _, out) ← run st0 "echo $'x\\ny'"
  t "exec ansi-c quote" (out == "x\ny\n")
  let (st0, _, out) ← run st0 "sh -c 'echo out; echo err >&2' 2>&1 | cat"
  t "exec dup21" (out == "out\nerr\n")
  let (st0, _, out) ← run st0 "for i in 1 2; do echo line$i; done > /tmp/leanux_for.txt; cat /tmp/leanux_for.txt"
  t "exec compound redirect" (out == "line1\nline2\n")
  let (st0, _, out) ← run st0 "v=outer; (v=inner; echo $v); echo $v"
  t "exec subshell isolation" (out == "inner\nouter\n")
  let (st0, _, out) ← run st0 "{ echo grouped; echo two; } | tr a-z A-Z"
  t "exec group pipeline" (out == "GROUPED\nTWO\n")
  let (st0, code, out) ← run st0 "! false; echo neg=$?"
  t "exec negation" (code == 0 && out == "neg=0\n")
  let (st0, _, out) ← run st0 "cmd='echo evaluated'; eval $cmd"
  t "exec eval" (out == "evaluated\n")
  let _ ← run st0 "printf 'echo sourced-$1\\n' > /tmp/leanux_src.sh"
  let (st0, _, out) ← run st0 "source /tmp/leanux_src.sh arg1"
  t "exec source" (out == "sourced-arg1\n")
  let (st0, code, out) ← run st0 "echo before-exit; exit 3; echo after"
  t "exec exit code" (code == 3 && out == "before-exit\n")
  let st0 := { st0 with shouldExit := false, exitCode := 0 }
  let (st0, code, _) ← run st0 "local x=1"
  t "exec local outside function" (code == 1)
  let (st0, _, out) ← run st0 "x=1; ((x++)); ((x += 5)); echo x=$x; ((x > 3)) && echo gt"
  t "exec arith command" (out == "x=7\ngt\n")
  let (st0, _, out) ← run st0 "echo one; echo two # comment\necho three"
  t "exec multiline script" (out == "one\ntwo\nthree\n")


  let results ← results.get
  let passed := results.filter id |>.size
  IO.println s!"{passed}/{results.size} passed"
  return if passed == results.size then 0 else 1
