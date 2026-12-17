import Web

/-! 生產化範例（v1.8）：設定檔 + serveProd
    （access log JSON / /metrics / rate limit / SIGTERM drain 全自動）。
    用法：prod [prod.conf]，設定格式見 web/prod.conf.example。 -/

def app : Web.App := Web.router [
  Web.get "/" fun _ => return Web.html "<h1>Hello Lean (prod)</h1>",
  Web.get "/user/:id" fun req => return Web.text s!"user {req.param "id"}"
]

def main (args : List String) : IO UInt32 := do
  let cfg ← match args with
    | path :: _ => Web.loadConfig path
    | [] => pure { port := 8080, rate := 600, rateBurst := 60 }
  let _ ← Web.serveProd cfg app
  return 0
