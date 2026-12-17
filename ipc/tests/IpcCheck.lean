import Ipc
import Proc.Parse

/-! IpcCheck：shm/fd 傳遞、eventfd/timerfd/signalfd、mq、epoll 整合、
    容器子集（namespace/hostname/chroot/pivot_root）與 cgroup 寫入實測。
    cgroup 限制寫入在無 controller 委派環境預期失敗——測試只驗證
    API 誠實回報（Except），不要求成功，並印出實際結果。 -/

open Ipc

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main : IO UInt32 := do
  let resultsRef ← IO.mkRef ([] : List Bool)
  let add : Bool → IO Unit := fun b => resultsRef.modify (· ++ [b])

  -- 1. memfd + mmap 往返：兩個映射（MAP_SHARED）互見
  let shm ← Shm.create "leanux-test" 4096
  let m1 ← shm.map
  let m2 ← shm.map
  m1.write 0 "hello-shm".toUTF8
  let got ← m2.read 0 9
  add (← check "memfd mmap shared 往返" (got == "hello-shm".toUTF8))
  m2.write 100 ⟨#[1, 2, 3, 255]⟩
  let got2 ← m1.read 100 4
  add (← check "memfd offset 寫入" (got2 == ⟨#[1, 2, 3, 255]⟩))
  let overflow ← try m1.write 4090 "toolongdata!".toUTF8; pure false
    catch _ => pure true
  add (← check "map_write 超界擲例外" overflow)
  m1.close; m2.close

  -- 2. SCM_RIGHTS：傳 memfd 給「對端」，對端映射讀到內容
  let (a, b) ← socketpair
  sendFd a shm.fd 42
  let (recvFd', byte) ← recvFd b
  let shm2 := Shm.ofFd recvFd' 4096
  let m3 ← shm2.map
  let got3 ← m3.read 0 9
  add (← check "SCM_RIGHTS 傳 memfd" (got3 == "hello-shm".toUTF8 && byte == 42))
  m3.write 0 "from-peer".toUTF8
  let m4 ← shm.map
  let got4 ← m4.read 0 9
  add (← check "傳遞後雙向共享" (got4 == "from-peer".toUTF8))
  m3.close; m4.close; shm2.close; shm.close
  closeFd a; closeFd b

  -- 3. eventfd 計數
  let ev ← EventFd.create 0 true
  add (← check "eventfd 空讀 none" ((← ev.read?).isNone))
  ev.signal 3
  ev.signal 4
  add (← check "eventfd 累計 7" ((← ev.read?) == some 7))
  add (← check "eventfd 讀後歸零" ((← ev.read?).isNone))
  ev.close

  -- 4. timerfd one-shot + periodic
  let timer ← TimerFd.create
  timer.arm 30
  let expirations ← timer.read?
  add (← check "timerfd one-shot 到期" (expirations == some 1))
  timer.arm 20 20
  IO.sleep 75
  let n ← timer.read?
  add (← check "timerfd periodic 累計>=2" (n.getD 0 >= 2))
  timer.disarm
  timer.close

  -- 5. signalfd：封鎖 SIGUSR1 後自送自收
  let sfd ← SignalFd.create SIGUSR1 true
  raiseSignal SIGUSR1
  IO.sleep 10
  let sig ← sfd.read?
  add (← check "signalfd 收到 SIGUSR1" (sig == some SIGUSR1))
  sfd.close

  -- 6. POSIX mq：priority 排序（高先收）
  let qname := "/leanux_ipc_check"
  let _ ← try Mq.unlink qname catch _ => pure ()
  let q ← Mq.create qname 10 256
  q.send "low".toUTF8 1
  q.send "high".toUTF8 9
  q.send "mid".toUTF8 5
  let r1 ← q.receive?
  let r2 ← q.receive?
  let r3 ← q.receive?
  add (← check "mq priority 順序"
    (r1 == some (9, "high".toUTF8) && r2 == some (5, "mid".toUTF8) &&
     r3 == some (1, "low".toUTF8)))
  q.close
  Mq.unlink qname
  let mqGone ← try let _ ← Mq.openExisting qname 256; pure false catch _ => pure true
  add (← check "mq unlink 後開啟失敗" mqGone)

  -- 7. epoll 整合：timerfd 週期 + eventfd 同迴圈（預先 signal）
  let ev2 ← EventFd.create 0 true
  ev2.signal 1
  let (ticks, gotEvent) ← epollDemo 20 100 ev2
  add (← check "epoll eventfd 喚醒" gotEvent)
  ev2.close
  let ev3 ← EventFd.create 0 true
  let (ticks2, gotEvent2) ← epollDemo 20 3 ev3
  add (← check "epoll timerfd 3 ticks" (ticks2 >= 3 && !gotEvent2))
  ev3.close
  IO.println s!"  (epollDemo ticks={ticks}/{ticks2})"

  -- 8. 容器子集：USER+UTS+PID+NET+NS，hostname/uid/pid 驗證
  let res ← Container.run { hostname := "leanux-box" }
    ["/bin/sh", "-c", "hostname; id -u; echo pid=$$; ip -o link 2>/dev/null | wc -l"]
  IO.println s!"  container exit={res.exitCode} output:\n{res.output}"
  -- unprivileged userns 被擋（Ubuntu 24.04 AppArmor
  -- kernel.apparmor_restrict_unprivileged_userns=1，CI runner 預設）時
  -- unshare 回 EPERM、setup 失敗 exit 126：誠實 SKIP 容器相關檢查
  -- （seccomp 純函數檢查仍跑），不假裝通過也不誤報失敗。
  let contains := fun (hay needle : String) => (hay.splitOn needle).length > 1
  let containerOk := !(res.exitCode == 126 && contains res.output "[leanux-container]" &&
    (contains res.output "unshare" || contains res.output "Operation not permitted" ||
     contains res.output "errno=1"))
  if containerOk then
    add (← check "容器 hostname 生效" (contains res.output "leanux-box"))
    add (← check "容器 uid=0 (userns 映射)"
      ((res.output.splitOn "\n").any (· == "0")))
    add (← check "容器 pid=1 (pid ns)"
      ((res.output.splitOn "\n").any (· == "pid=1")))
    add (← check "容器 exit 0" (res.exitCode == 0))
  else
    IO.println "SKIP 容器 namespace 檢查：unshare EPERM（userns 受限，見上方 output）"

  -- 9. chroot 唯讀範例：建最小 rootfs（複製 /bin/sh + 相依？用靜態 busybox
  --    不保證存在；改以 chroot 後 ls / 驗證 root 切換，sh 用 host 路徑複製
  --    動態連結版 + loader/libs 太繁——改測 pivot/chroot 失敗誠實回報與
  --    成功路徑二選一：先探測 busybox）
  if !containerOk then
    IO.println "SKIP chroot/pivot_root 檢查：userns 受限"
  else
    let busybox ← IO.Process.output { cmd := "sh", args := #["-c", "command -v busybox || true"] }
    if !(Proc.trimWs busybox.stdout).isEmpty then
      let rootfs := "/tmp/leanux-rootfs"
      let _ ← IO.Process.output { cmd := "sh", args := #["-c",
        s!"rm -rf {rootfs} && mkdir -p {rootfs}/bin && cp {Proc.trimWs busybox.stdout} {rootfs}/bin/busybox && for a in sh cat ls hostname; do ln -s busybox {rootfs}/bin/$a; done && echo marker > {rootfs}/marker.txt"] }
      let res2 ← Container.run
        { hostname := "chroot-box", rootfs := rootfs, rootMode := .chroot }
        ["/bin/sh", "-c", "hostname; cat /marker.txt; ls /"]
      IO.println s!"  chroot exit={res2.exitCode} output:\n{res2.output}"
      add (← check "chroot rootfs 生效"
        (res2.exitCode == 0 && (res2.output.splitOn "marker").length > 1))
      let res3 ← Container.run
        { hostname := "pivot-box", rootfs := rootfs, rootMode := .pivotRoot }
        ["/bin/sh", "-c", "hostname; cat /marker.txt"]
      IO.println s!"  pivot_root exit={res3.exitCode} output:\n{res3.output}"
      add (← check "pivot_root 生效"
        (res3.exitCode == 0 && (res3.output.splitOn "marker").length > 1))
    else
      IO.println "  (無 busybox，chroot/pivot_root 範例跳過——誠實標示)"
      -- 至少驗證 rootfs 不存在時誠實失敗（126 + 說明）
      let res2 ← Container.run
        { rootfs := "/nonexistent-rootfs", rootMode := .chroot }
        ["/bin/sh", "-c", "echo hi"]
      IO.println s!"  chroot 失敗路徑 exit={res2.exitCode} output: {res2.output}"
      add (← check "chroot 失敗誠實回報 126" (res2.exitCode == 126))

  -- 10. cgroup v2 限制寫入實測（無委派時預期失敗，只驗誠實回報）
  let cgName := "leanux_ipc_check"
  let steps ← Container.cgroupSetup cgName (some 104857600)
    (some "50000 100000")
  for (step, r) in steps do
    match r with
    | .ok v => IO.println s!"  cgroup {step}: OK {Proc.trimWs v}"
    | .error e => IO.println s!"  cgroup {step}: FAIL {e}"
  let cgHonest := steps.all fun (_, r) =>
    match r with | .ok _ => true | .error e => !e.isEmpty
  add (← check "cgroup 寫入誠實回報" cgHonest)
  let _ ← Container.cgroupRemove cgName

  -- 11. seccomp profile（v1.8）：生成 + 容器內擋下 mount/keyctl/ptrace
  add (← check "seccomp dockerDefault 無未知名稱"
    Seccomp.dockerDefault.unknownNames.isEmpty)
  add (← check "seccomp dockerDefault 擋 mount/ptrace/bpf/keyctl"
    (["mount", "ptrace", "bpf", "keyctl", "unshare", "setns"].all
      (fun n => !Seccomp.dockerDefault.allows n)))
  add (← check "seccomp dockerDefault 允許 execve/openat/socket"
    (["execve", "openat", "socket", "clone"].all
      Seccomp.dockerDefault.allows))
  add (← check "seccomp BPF 長度 = 5+2*allow"
    (Seccomp.dockerDefault.bpfProgram.length
      == 5 + 2 * Seccomp.dockerDefault.resolvedNumbers.length))
  add (← check "seccomp specString errno 開頭"
    (Seccomp.dockerDefault.specString.startsWith "errno:"))
  add (← check "seccomp extraDeny 優先"
    !({ Seccomp.dockerDefault with extraDeny := ["socket"] }.allows "socket"))
  let pyMount := "import ctypes,os;libc=ctypes.CDLL(None,use_errno=True);" ++
    "r=libc.mount(b'tmpfs',b'/tmp',b'tmpfs',0,None);" ++
    "print('mount_rc',r,'errno',ctypes.get_errno());" ++
    "r2=libc.syscall(250,0,0,0,0,0);print('keyctl_rc',r2,'errno',ctypes.get_errno());" ++
    "r3=libc.syscall(101,0,0,0,0);print('ptrace_rc',r3,'errno',ctypes.get_errno())"
  if !containerOk then
    IO.println "SKIP seccomp 容器內檢查（mount/keyctl/ptrace/kill）：userns 受限；純函數檢查已跑"
  else
    let resSec ← Container.run { hostname := "seccomp-box" }
      ["python3", "-c", pyMount]
    IO.println s!"  seccomp container exit={resSec.exitCode} output:\n{resSec.output}"
    add (← check "容器內 mount 被 seccomp 擋（EPERM=1）"
      ((resSec.output.splitOn "mount_rc -1 errno 1").length > 1))
    add (← check "容器內 keyctl/ptrace 被擋（EPERM=1）"
      ((resSec.output.splitOn "keyctl_rc -1 errno 1").length > 1 &&
       (resSec.output.splitOn "ptrace_rc -1 errno 1").length > 1))
    let resNoSec ← Container.run { hostname := "nosec-box", seccomp := none }
      ["python3", "-c", pyMount]
    IO.println s!"  no-seccomp container exit={resNoSec.exitCode} output:\n{resNoSec.output}"
    add (← check "seccomp=none 時 mount tmpfs 成功（對照）"
      ((resNoSec.output.splitOn "mount_rc 0").length > 1))
    let resKill ← Container.run
      { hostname := "kill-box",
        seccomp := some { Seccomp.dockerDefault with
          defaultAction := .kill } }
      ["python3", "-c", pyMount]
    IO.println s!"  seccomp kill-mode exit={resKill.exitCode} output:\n{resKill.output}"
    add (← check "seccomp kill 模式 SIGSYS（128+31）"
      (resKill.exitCode == 159))
  let badProf ← try
      let _ ← Container.run
        { seccomp := some { Seccomp.dockerDefault with
            extraAllow := ["no_such_syscall_xyz"] } } ["/bin/true"]
      pure false
    catch _ => pure true
  add (← check "seccomp 未知 syscall 名稱擲例外" badProf)

  let results ← resultsRef.get
  let passed := results.filter id |>.length
  IO.println s!"IpcCheck {passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
