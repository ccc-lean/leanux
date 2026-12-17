import Web.Core

/-! # Web.Typed — 型別化路由 + OpenAPI 文件（leanux v0.9）
    `Web.getNat "/user/:id" (fun id req => ...)`：參數非 Nat 回 422。
    路由註冊表自動產生 openapi.json 與 /docs HTML 頁（子集）。 -/
namespace Web

/-- 參數以 Nat 解讀（失敗 none）。 -/
def Request.paramNat? (req : Request) (name : String) : Option Nat :=
  (req.param name).toNat?

def Request.paramInt? (req : Request) (name : String) : Option Int :=
  (req.param name).toInt?

private def firstParamName (pattern : String) : String :=
  ((pattern.splitOn "/").find? (·.startsWith ":")).map
    (fun s => String.ofList (s.toList.drop 1)) |>.getD "id"

private def unprocessable (name value ty : String) : Response :=
  status 422 (json (.obj [("error", .str "unprocessable_entity"),
    ("param", .str name), ("value", .str value), ("expected", .str ty)]))

/-- 型別化 GET：路徑第一個 :param 以 Nat 傳入 handler，失敗 422。 -/
def getNat (pattern : String) (h : Nat → Handler) (summary : String := "") : Route :=
  let name := firstParamName pattern
  { method := "GET", pattern, summary, typedParams := [(name, "integer")],
    handler := fun req => match req.paramNat? name with
      | some n => h n req
      | none => return unprocessable name (req.param name) "integer" }

def postNat (pattern : String) (h : Nat → Handler) (summary : String := "") : Route :=
  let name := firstParamName pattern
  { method := "POST", pattern, summary, typedParams := [(name, "integer")],
    handler := fun req => match req.paramNat? name with
      | some n => h n req
      | none => return unprocessable name (req.param name) "integer" }

def getInt (pattern : String) (h : Int → Handler) (summary : String := "") : Route :=
  let name := firstParamName pattern
  { method := "GET", pattern, summary, typedParams := [(name, "integer")],
    handler := fun req => match req.paramInt? name with
      | some n => h n req
      | none => return unprocessable name (req.param name) "integer" }

/-- 為一般路由附加摘要（OpenAPI 用）。 -/
def Route.doc (route : Route) (summary : String) : Route :=
  { route with summary }

/-! ## OpenAPI 產生（子集：paths/parameters/responses 200） -/

private def openApiPath (pattern : String) : String :=
  String.intercalate "/" ((pattern.splitOn "/").map fun seg =>
    if seg.startsWith ":" then "{" ++ String.ofList (seg.toList.drop 1) ++ "}"
    else seg)

private def routeParams (route : Route) : List Json :=
  ((route.pattern.splitOn "/").filter (·.startsWith ":")).map fun seg =>
    let name := String.ofList (seg.toList.drop 1)
    let ty := ((route.typedParams.find? (·.1 == name)).map (·.2)).getD "string"
    .obj [("name", .str name), ("in", .str "path"), ("required", .bool true),
          ("schema", .obj [("type", .str ty)])]

/-- 由路由表產生 OpenAPI 3.0 文件（Json）。 -/
def openApiJson (routes : List Route) (title : String := "leanux web API")
    (version : String := "0.9.0") : Json :=
  let paths : List (String × Json) := routes.foldl (fun acc route =>
    let path := openApiPath route.pattern
    let op : Json := .obj [
      ("summary", .str (if route.summary.isEmpty then route.pattern else route.summary)),
      ("parameters", .arr (routeParams route)),
      ("responses", .obj [("200", .obj [("description", .str "OK")]),
                          ("422", .obj [("description", .str "Unprocessable Entity")])])]
    match acc.find? (·.1 == path) with
    | some (_, .obj ops) =>
      (path, .obj (ops ++ [(route.method.toLower, op)])) :: acc.filter (·.1 != path)
    | _ => (path, .obj [(route.method.toLower, op)]) :: acc) []
  .obj [("openapi", .str "3.0.0"),
        ("info", .obj [("title", .str title), ("version", .str version)]),
        ("paths", .obj paths.reverse)]

private def docsHtml (routes : List Route) (title : String) : String :=
  let rows := String.join (routes.map fun r =>
    s!"<tr><td><code>{r.method}</code></td><td><code>{r.pattern}</code></td>" ++
    s!"<td>{r.summary}</td></tr>")
  "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>" ++ title ++
  "</title><style>body{font-family:sans-serif;margin:2em}table{border-collapse:collapse}" ++
  "td{border:1px solid #ccc;padding:4px 10px}</style></head><body><h1>" ++ title ++
  "</h1><p>OpenAPI: <a href=\"/openapi.json\">/openapi.json</a></p><table>" ++
  "<tr><td><b>Method</b></td><td><b>Path</b></td><td><b>Summary</b></td></tr>" ++
  rows ++ "</table></body></html>"

/-- 路由器 + 自動文件：額外掛 /openapi.json 與 /docs。 -/
def routerWithDocs (routes : List Route) (title : String := "leanux web API") : App :=
  router (routes ++ [
    get "/openapi.json" fun _ => return json (openApiJson routes title),
    get "/docs" fun _ => return html (docsHtml routes title)])

end Web
