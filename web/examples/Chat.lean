import Web

/-! 聊天室範例（v0.9）：WebSocket 廣播 + SSE 推播 + 首頁。
    執行：./chat [port]，瀏覽器開 http://127.0.0.1:8080/ -/

def indexHtml : String :=
  "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>leanux chat</title></head>" ++
  "<body><h1>leanux 聊天室</h1><ul id=\"log\"></ul>" ++
  "<input id=\"msg\" placeholder=\"輸入訊息\"><button onclick=\"send()\">送出</button>" ++
  "<script>const ws=new WebSocket('ws://'+location.host+'/chat');" ++
  "ws.onmessage=e=>{const li=document.createElement('li');li.textContent=e.data;" ++
  "document.getElementById('log').appendChild(li)};" ++
  "function send(){const i=document.getElementById('msg');ws.send(i.value);i.value=''}" ++
  "</script></body></html>"

def main (args : List String) : IO Unit := do
  let port := (args.head?.bind (·.toNat?)).getD 8080
  let hub ← Web.WsHub.new
  let app := Web.routerWithDocs [
    (Web.get "/" fun _ => return Web.html indexHtml).doc "聊天室首頁",
    Web.getNat "/user/:id" (fun id _ => return Web.text s!"user {id}") "型別化路由範例"
  ]
  Web.serveFull port app
    [Web.ws "/chat" fun _ conn => do
      let id ← hub.join conn.stream
      hub.broadcast s!"#{id} 加入（共 {← hub.count} 人）"
      let mut running := true
      while running do
        match ← conn.recvText with
        | some msg => hub.broadcast s!"#{id}: {msg}"
        | none => running := false
      hub.leave id
      hub.broadcast s!"#{id} 離開"]
    [Web.sse "/events" fun _ emit => do
      for i in List.range 3 do
        emit s!"tick {i}"
        IO.sleep 500]
