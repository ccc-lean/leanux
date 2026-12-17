import Net.Socket
import Net.Epoll
import Net.Netlink

/-! # Net：Linux socket/epoll/介面列舉（leanux v0.2 + v0.5）
    Socket（TCP/UDP/unix 同步 API，含 IPv6）、Epoll（edge-triggered 事件迴圈）、
    Netlink（/proc + /sys 列舉 + 真 NETLINK_ROUTE socket 純 Lean 解析）。
    底層 C shim：net/c/leanux_net_shim.c，建置 `sh net/build.sh`。 -/
