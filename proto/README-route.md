# Proto.Bgp / Proto.Ospf — 路由協定學習版（v1.4）

## BGP-4（`Proto/Bgp.lean`）

- 訊息編解碼：OPEN / UPDATE / KEEPALIVE / NOTIFICATION（marker/length 驗證）
- Path attributes：ORIGIN、AS_PATH（AS_SEQUENCE）、NEXT_HOP、MED、LOCAL_PREF，
  未知屬性保留 raw；extended length 支援
- FSM 純函數 `fsmStep`（Idle→Connect→OpenSent→OpenConfirm→Established）
- Best path 子集 `bestPath`：LOCAL_PREF > AS_PATH 長度 > ORIGIN > MED > peer
- `serveOnce port myAs routerId announce`：接受一個 peer 完成
  OPEN/KEEPALIVE/UPDATE 交換（測試冒煙用，非完整 daemon）
- 路由表整合骨架：`encodeRouteInstall` 產生 rtnetlink RTM_NEWROUTE
  請求位元組；`installRoute` 因 VM 無 CAP_NET_ADMIN 回 error（未送出）

## OSPFv2（`Proto/Ospf.lean`）

- Hello / DBD / LSR / LSU / LSAck 編解碼，封包 IP checksum + LSA Fletcher
- LSA 解析：router（links）/ network（attached）/ summary（metric）
- 鄰居狀態機 `nbrStep`（Down→Init→2-Way→ExStart→Exchange→Loading→Full）
- SPF Dijkstra `spf` + `graphOf`（router LSA 建圖）

## 測試

`sh proto/tests/run-route.sh`：RouteCheck 18/18（編解碼往返、FSM、SPF
已知拓撲）+ python 假 BGP peer session 冒煙（OPEN/KEEPALIVE/UPDATE
雙向宣告 10.0.0.0/8 與 172.16.0.0/12）。

## 限制（誠實標示）

- 未與 bird2/frr 對照：VM 未安裝且無 CAP_NET_ADMIN/raw socket 權限
  建立真鄰居；假 peer 為手寫 python socket，僅驗證 wire format 互通
- BGP：4-byte AS 只解析不協商、無 route refresh/ORF/MP-BGP、
  選路簡化（無 weight/eBGP>iBGP/IGP metric）、單 peer、無 hold timer
- OSPF：不接 IP proto 89 raw socket、無 DR/BDR 完整選舉、
  無 LSA aging/refresh/flooding、單一骨幹 area
- 路由寫入核心未實測（權限擋），僅編碼骨架
