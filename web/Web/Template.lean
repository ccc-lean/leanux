import Web.Json

/-! # Web.Template — 簡易模板（leanux v0.5）
    語法比照 leanai Web 框架：`{{var}}`（自動 HTML 跳脫）、
    `{{#each items}}...{{/each}}`（迴圈內以欄位名存取、{{this}} 為元素本身）、
    `{{#if cond}}...{{/if}}`。上下文為 Json 物件。 -/
namespace Web

/-- 去頭尾空白（Lean 4.36 無 String.trim）。 -/
def trimWs (s : String) : String :=
  String.ofList ((s.toList.dropWhile (· == ' ')).reverse.dropWhile (· == ' ') |>.reverse)

/-- HTML 跳脫：& < > " ' 全換成 entity。 -/
def escapeHtml (s : String) : String := Id.run do
  let mut out := ""
  for c in s.toList do
    out := out ++ match c with
      | '&' => "&amp;" | '<' => "&lt;" | '>' => "&gt;"
      | '"' => "&quot;" | '\'' => "&#39;"
      | c => String.ofList [c]
  return out

theorem escapeHtml_sample : escapeHtml "<a href=\"x\">&'</a>" =
    "&lt;a href=&quot;x&quot;&gt;&amp;&#39;&lt;/a&gt;" := by native_decide

private def jsonToString : Json → String
  | .null => ""
  | .bool b => if b then "true" else "false"
  | .num raw => raw
  | .str s => s
  | j => Json.render j

private def truthy : Json → Bool
  | .null => false
  | .bool b => b
  | .str s => !s.isEmpty
  | .arr items => !items.isEmpty
  | _ => true

/-- 在上下文查值：先找 this、再找欄位。 -/
private def lookup (ctx : Json) (name : String) : Json :=
  if name == "this" then ctx else (ctx.get? name).getD .null

/-- 找子串位置（字元索引）。 -/
private def findSub (cs pat : List Char) : Option Nat := Id.run do
  let mut i := 0
  let mut rest := cs
  while !rest.isEmpty do
    if pat.isPrefixOf rest then return some i
    rest := rest.tail!
    i := i + 1
  return none

/-- 渲染模板（fuel 防遞迴失控；語法錯誤時原樣輸出剩餘文字）。 -/
private def renderTpl : Nat → List Char → Json → String
  | 0, cs, _ => String.ofList cs
  | fuel + 1, cs, ctx =>
    match findSub cs "{{".toList with
    | none => String.ofList cs
    | some i =>
      let before := String.ofList (cs.take i)
      let rest := cs.drop (i + 2)
      match findSub rest "}}".toList with
      | none => String.ofList cs
      | some j =>
        let tag := trimWs (String.ofList (rest.take j))
        let after := rest.drop (j + 2)
        if tag.startsWith "#each " then
          let name := trimWs (String.ofList (tag.toList.drop 6))
          match findSub after "{{/each}}".toList with
          | none => before ++ renderTpl fuel after ctx
          | some k =>
            let inner := after.take k
            let tail := after.drop (k + 9)
            let items := match lookup ctx name with
              | .arr xs => xs | _ => []
            before ++ String.join (items.map (renderTpl fuel inner))
              ++ renderTpl fuel tail ctx
        else if tag.startsWith "#if " then
          let name := trimWs (String.ofList (tag.toList.drop 4))
          match findSub after "{{/if}}".toList with
          | none => before ++ renderTpl fuel after ctx
          | some k =>
            let inner := after.take k
            let tail := after.drop (k + 7)
            before ++ (if truthy (lookup ctx name)
                        then renderTpl fuel inner ctx else "")
              ++ renderTpl fuel tail ctx
        else
          before ++ escapeHtml (jsonToString (lookup ctx tag))
            ++ renderTpl fuel after ctx

/-- 渲染模板字串，上下文為 Json（通常 .obj）。 -/
def template (tpl : String) (ctx : Json) : String :=
  renderTpl (tpl.length + 1) tpl.toList ctx

end Web
