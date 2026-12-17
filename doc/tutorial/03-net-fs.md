# 03 net 與 fs：socket/epoll/netlink + inotify/xattr

## net：同步 socket + epoll 事件迴圈

```lean
import Net

def main : IO Unit := do
  let listener ← Net.TcpListener.bind "127.0.0.1" 8080
  let conn ← listener.accept
  let data ← conn.recv 4096
  conn.sendAll data          -- echo
  conn.close
```

- `Net.Socket`：`TcpListener`/`Stream`（TCP 與 unix 共用）、
  `UdpSocket`、`UnixListener`、`tcpConnect`/`unixConnect`/
  `socketpair`/`resolve`；SO_REUSEADDR 預設開、`reusePort` 開
  SO_REUSEPORT、`setNodelay`、`setNonblock`
- `Net.Epoll`：`Epoll.create/add/modify/remove/wait`
  （edge-triggered 預設，ET 下須讀到 EAGAIN）、`runLoop` 骨架
- IPv6（v0.5）：`TcpListener.bind6`、`tcpConnect6`、
  `UdpSocket.bind6/connect6`、`resolve6`/`resolveAll`；
  與 IPv4 分開的 API，無自動雙棧

## netlink：真 NETLINK_ROUTE

C shim 只傳原始訊息 bytes，nlmsghdr/rtattr 解析全在 Lean
（附 5 條樣本定理），與 `ip` 指令對照一致（NetCheck 38/38）：

```lean
import Net
def main : IO Unit := do
  for l in ← Net.nlLinks do
    IO.println s!"{l.name} mac={l.mac} mtu={l.mtu} up={l.up}"
  for a in ← Net.nlAddrs do
    IO.println s!"{a.label} {a.address}/{a.prefixLen}"
  for r in ← Net.nlRoutes do
    if r.isDefault then IO.println s!"default via {r.gateway}"
  let events ← Net.nlWaitEvents 1000   -- 訂閱介面/位址變更，逾時回空
  IO.println s!"events: {events.size}"
```

舊的 /proc+/sys 路徑仍在：`listInterfaces`/`listRoutes`/
`defaultGateway`（含流量統計）。netlink 只讀——新增/刪除位址路由
需 CAP_NET_ADMIN，未實作。VM sandbox 禁 `sendto`，UDP 回覆請用
`connectTo` + `send`（一般 Linux 無此限制）。

## fs：stat/inotify/walk/xattr

```lean
import Fs

def main : IO Unit := do
  let info ← Fs.stat "README.md"
  IO.println s!"{info.modeString} {info.size} bytes"
  -- inotify 監看
  let w ← Fs.Watch.init
  let _ ← w.addWatch "/tmp"
  let events ← w.readEvents 1000
  for e in events do IO.println s!"{Fs.Watch.maskNames e.mask} {e.name}"
  -- 遞迴遍歷與 glob
  for p in ← Fs.walk "." 3 do IO.println p
  IO.println (Fs.globMatch "*.lean" "Main.lean")
```

- `Fs.Stat`：`stat`/`lstat` → `FileInfo`、`permString`（附定理）、
  `chmod`、`readlink`/`symlink`、`mkdir`/`rename` 等
- `Fs.Watch`：inotify，`parseEvents` 純函數解析事件位元組
- `Fs.Walk`：不跟隨 symlink 目錄；glob 簡化版（`*` 跨 `/`，
  無 `[...]`/`**`）
- `Fs.Xattr`：`get/set/list/remove`（ByteArray 與 String 版）

測試：`sh net/tests/run.sh`、`sh fs/tests/run.sh`（23/23，
含真實 inotify 事件與 xattr roundtrip）。
