import Web

/-! REST + JWT 認證範例（v0.9）：HMAC-SHA256 純 Lean。
    POST /login {"user":"amy"} → {"token": "..."}
    GET /me（Authorization: Bearer <token>）→ {"user":"amy"}
    執行：./jwtapi [port] -/

def secret : String := "leanux-demo-secret-change-me"

def unauthorized : Web.Response :=
  Web.status 401 (Web.json (.obj [("error", .str "unauthorized")]))

def app : Web.App := Web.routerWithDocs [
  (Web.post "/login" fun req => do
    match req.json.bind (·.get? "user") |>.bind Web.Json.asString? with
    | some user =>
      let token := Web.jwtSign secret
        (.obj [("user", .str user), ("role", .str "member")])
      return Web.json (.obj [("token", .str token)])
    | none =>
      return Web.status 400 (Web.json (.obj [("error", .str "user required")]))).doc "登入取得 JWT",
  (Web.get "/me" fun req => do
    let auth := req.header "authorization"
    if !auth.startsWith "Bearer " then return unauthorized
    let token := String.ofList (auth.toList.drop 7)
    match Web.jwtVerify secret token with
    | some payload => return Web.json payload
    | none => return unauthorized).doc "以 JWT 取得目前使用者"
] "JWT API 範例"

def main (args : List String) : IO Unit :=
  Web.serve ((args.head?.bind (·.toNat?)).getD 8080) app
