# Net — Linux socket / epoll / 介面列舉（leanux v0.2 + v0.5 netlink/IPv6）

Linux-only 網路層：同步 socket API + edge-triggered epoll 事件迴圈 +
介面/路由列舉。高效能 server 套件（srv/）將建在此層之上。

## 模組

- `Net.Socket`：`TcpListener` / `Stream`（TCP 與 unix 共用）/
  `UdpSocket` / `UnixListener`，`tcpConnect` / `unixConnect` /
  `socketpair` / `resolve`（getaddrinfo）。SO_REUSEADDR 預設開，
  `reusePort` 開 SO_REUSEPORT，`setNodelay`、`setNonblock`。
- `Net.Epoll`：`Epoll.create/add/modify/remove/wait`（ET 預設
  `EPOLLIN | EPOLLET`）、`runLoop` 骨架（handler 回 false 停止）。
- `Net.Netlink`：介面與路由列舉兩條路——
  (1) `/proc/net/dev` + `/proc/net/route` + `/sys/class/net` 純 Lean 解析
  （`listInterfaces`/`listRoutes`/`defaultGateway`，含流量）；
  (2) v0.5 真 netlink socket（NETLINK_ROUTE）：C shim 只傳原始訊息 bytes，
  nlmsghdr/ifinfomsg/ifaddrmsg/rtmsg/rtattr 解析全在 Lean——
  `nlLinks`（名稱/MAC/MTU/up-running）、`nlAddrs`（v4+v6 位址/prefixlen/label）、
  `nlRoutes`（dst/gateway/dev/metric/table，含 default 與 local table）、
  `nlWaitEvents`（訂閱 RTMGRP_LINK/IPV4_IFADDR/IPV6_IFADDR，逾時回空）。
  解析層附 5 條樣本定理（rtattr/IPv6 格式化/請求組裝，native_decide）。
- IPv6（v0.5）：`TcpListener.bind6`、`tcpConnect6`、`UdpSocket.bind6/connect6/
  connectTo6`、`resolve6`、`resolveAll`（回 (4|6, ip) 陣列）；
  `peerAddr` 對 v6 回 `[ip]:port`，`recvFrom` 回裸 ip。既有 IPv4 API 不變。

## 建置與測試

```sh
sh net/build.sh        # C shim -> net/build/leanux_net_shim.o
sh net/tests/run.sh    # NetCheck 38 項（TCP/UDP/unix/v6 echo、epoll、
                       # netlink dump/事件逾時）+ 與 ip link/route/addr 對照
```

lakefile 整合（主線）：`lean_lib Net where srcDir := "net"`，
執行檔需連結 `net/build/leanux_net_shim.o`（比照 sysShimO target）。

## 限制

- IPv4/IPv6 分開的 API（bind vs bind6），無自動雙棧選擇；
  `resolve`/`resolve6` 各取第一個該 family 位址。
- netlink 只讀：不做位址/路由/link 的新增刪除（需 CAP_NET_ADMIN）；
  事件訂閱已實作但 VM 無權限觸發變更，僅驗證逾時與合成樣本解析。
- IPv6 位址的 IFA_LABEL 核心通常不給（label 為空，與 `ip addr` 一致）。
- 同步阻塞模型；非阻塞靠 `setNonblock` + epoll（ET 下須讀到 EAGAIN）。
- `Stream.recv` 回空 = EOF 或 EAGAIN，兩者不區分（`Net.lastError` 可查）。
- 錯誤以 IO 例外呈現，訊息含 shim 的 errno 說明。
- VM sandbox 禁 `sendto` syscall（EPERM，2026-12-17 實測）：`UdpSocket.sendTo`
  在一般 Linux 可用，VM 內請用 `recvFrom` + `connectTo` + `send` 回覆；
  NetCheck 對 sendTo 做容忍並印出限制。
