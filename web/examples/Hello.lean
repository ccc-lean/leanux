import Web

/-- 最小範例：照 roadmap 寫法。 -/
def app : Web.App := Web.router [
  Web.get "/" fun _ => return Web.html "<h1>Hello Lean</h1>",
  Web.get "/user/:id" fun req => return Web.text s!"user {req.param "id"}",
  Web.post "/echo" fun req => return Web.text req.body
]

def main (args : List String) : IO Unit := do
  let port := (args.head?.bind (·.toNat?)).getD 8080
  Web.serve port app
