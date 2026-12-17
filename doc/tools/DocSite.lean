/-!
# DocSite — leanux 文件網站產生器（v0.8）

把 tutorial 章節 + 各層 README（markdown 子集）轉成靜態 HTML 到
`doc/site/`（gitignored），含索引頁與導覽，並檢查內部連結。

用法（在 repo 根目錄）：
  lake env lean --run doc/tools/DocSite.lean
或直接：
  lean --run doc/tools/DocSite.lean

markdown 子集：標題、段落、清單、表格、程式碼區塊、引用、分隔線、
行內 `code` / **bold** / [text](url)。指向已收錄 .md 的相對連結
改寫為對應 .html；指向未收錄檔案的相對連結降為純文字（不產生壞連結）。
-/

namespace DocSite

/-- 一頁：標題、來源路徑（repo 相對）、輸出檔名。 -/
structure Page where
  title : String
  src : String
  out : String
deriving Repr

def pages : List Page := [
  ⟨"00 導覽", "doc/tutorial/00-overview.md", "tutorial-00.html"⟩,
  ⟨"01 sys 與 proc", "doc/tutorial/01-sys-proc.md", "tutorial-01.html"⟩,
  ⟨"02 tools 工具箱", "doc/tutorial/02-tools.md", "tutorial-02.html"⟩,
  ⟨"03 net 與 fs", "doc/tutorial/03-net-fs.md", "tutorial-03.html"⟩,
  ⟨"04 srv 高效能 server", "doc/tutorial/04-srv.md", "tutorial-04.html"⟩,
  ⟨"05 網站框架 Web", "doc/tutorial/05-web.md", "tutorial-05.html"⟩,
  ⟨"06 TLS 與 HTTP/2", "doc/tutorial/06-tls-h2.md", "tutorial-06.html"⟩,
  ⟨"07 svc/pkg/tty/dbus", "doc/tutorial/07-svc-pkg-tty.md", "tutorial-07.html"⟩,
  ⟨"08 ipc 與容器", "doc/tutorial/08-ipc-container.md", "tutorial-08.html"⟩,
  ⟨"09 旗艦應用", "doc/tutorial/09-apps.md", "tutorial-09.html"⟩,
  ⟨"10 資料層", "doc/tutorial/10-data.md", "tutorial-10.html"⟩,
  ⟨"11 核心介面", "doc/tutorial/11-kern.md", "tutorial-11.html"⟩,
  ⟨"12 網路協定", "doc/tutorial/12-proto.md", "tutorial-12.html"⟩,
  ⟨"13 系統管理", "doc/tutorial/13-admin.md", "tutorial-13.html"⟩,
  ⟨"roadmap", "doc/roadmap.md", "roadmap.html"⟩,
  ⟨"README（總覽）", "README.md", "readme-root.html"⟩,
  ⟨"sys README", "sys/README.md", "readme-sys.html"⟩,
  ⟨"proc README", "proc/README.md", "readme-proc.html"⟩,
  ⟨"tools README", "tools/README.md", "readme-tools.html"⟩,
  ⟨"net README", "net/README.md", "readme-net.html"⟩,
  ⟨"fs README", "fs/README.md", "readme-fs.html"⟩,
  ⟨"srv README", "srv/README.md", "readme-srv.html"⟩,
  ⟨"srv 效能", "srv/README-perf.md", "readme-srv-perf.html"⟩,
  ⟨"srv proxy/cache", "srv/README-proxycache.md", "readme-srv-proxycache.html"⟩,
  ⟨"srv io_uring", "srv/README-uring.md", "readme-srv-uring.html"⟩,
  ⟨"srv TLS", "srv/README-tls.md", "readme-srv-tls.html"⟩,
  ⟨"srv HTTP/2", "srv/README-h2.md", "readme-srv-h2.html"⟩,
  ⟨"web README", "web/README.md", "readme-web.html"⟩,
  ⟨"svc README", "svc/README.md", "readme-svc.html"⟩,
  ⟨"svc dbus/沙箱", "svc/README-dbus.md", "readme-svc-dbus.html"⟩,
  ⟨"pkg README", "pkg/README.md", "readme-pkg.html"⟩,
  ⟨"tty README", "tty/README.md", "readme-tty.html"⟩,
  ⟨"ipc README", "ipc/README.md", "readme-ipc.html"⟩,
  ⟨"lean-top README", "app/README-top.md", "readme-app-top.html"⟩,
  ⟨"lean-sh README", "app/README-sh.md", "readme-app-sh.html"⟩,
  ⟨"log README", "app/README-log.md", "readme-app-log.html"⟩,
  ⟨"eBPF README", "app/README-bpf.md", "readme-app-bpf.html"⟩,
  ⟨"data README", "data/README.md", "readme-data.html"⟩,
  ⟨"data PG 評估", "data/README-pg-eval.md", "readme-data-pg.html"⟩,
  ⟨"kern ptrace/ELF", "kern/README-ptrace-elf.md", "readme-kern-ptrace.html"⟩,
  ⟨"kern FUSE", "kern/README-fuse.md", "readme-kern-fuse.html"⟩,
  ⟨"kern perf", "kern/README-perf.md", "readme-kern-perf.html"⟩,
  ⟨"proto README", "proto/README.md", "readme-proto.html"⟩,
  ⟨"proto 路由", "proto/README-route.md", "readme-proto-route.html"⟩,
  ⟨"proto Net2", "proto/README-net2.md", "readme-proto-net2.html"⟩,
  ⟨"admin README", "admin/README.md", "readme-admin.html"⟩,
  ⟨"admin SAT", "admin/README-sat.md", "readme-admin-sat.html"⟩,
  ⟨"svc 桌面服務", "svc/README-desktop.md", "readme-svc-desktop.html"⟩
]

def esc (s : String) : String :=
  s.replace "&" "&amp;" |>.replace "<" "&lt;" |>.replace ">" "&gt;"
   |>.replace "\"" "&quot;"

/-- 正規化相對路徑（處理 . 與 ..）。 -/
def normalize (parts : List String) : List String :=
  parts.foldl (fun acc p =>
    if p == "." || p.isEmpty then acc
    else if p == ".." then acc.dropLast
    else acc ++ [p]) []

/-- 把 src 頁中的相對連結解析為 repo 相對路徑。 -/
def resolveLink (srcDir url : String) : String :=
  let base := if srcDir.isEmpty then [] else srcDir.splitOn "/"
  String.intercalate "/" (normalize (base ++ url.splitOn "/"))

def srcDirOf (src : String) : String :=
  String.intercalate "/" (src.splitOn "/").dropLast

/-- 連結改寫：外部連結保留；已收錄 .md → .html；其他相對連結降為文字。 -/
def rewriteLink (srcDir url : String) : Option String :=
  if url.startsWith "http://" || url.startsWith "https://" ||
     url.startsWith "mailto:" || url.startsWith "#" then some url
  else
    let path := (url.splitOn "#").head!
    let resolved := resolveLink srcDir path
    match pages.find? (·.src == resolved) with
    | some p => some p.out
    | none => none

def findBoldClose : List Char → Option (List Char × List Char)
  | '*' :: '*' :: rest => some ([], rest)
  | c :: rest => (findBoldClose rest).map fun (inner, r) => (c :: inner, r)
  | [] => none

/-- 行內渲染：`code`、**bold**、[text](url)，其餘跳脫。 -/
partial def inline (srcDir : String) (s : String) : String :=
  let chars := s.toList
  let rec go : List Char → String
    | [] => ""
    | '`' :: rest =>
      match rest.span (· != '`') with
      | (code, '`' :: rest') =>
        "<code>" ++ esc (String.ofList code) ++ "</code>" ++ go rest'
      | _ => esc "`" ++ go rest
    | '*' :: '*' :: rest =>
      match findBoldClose rest with
      | some (inner, rest') =>
        "<strong>" ++ go inner ++ "</strong>" ++ go rest'
      | none => esc "**" ++ go rest
    | '[' :: rest =>
      match rest.span (· != ']') with
      | (text, ']' :: '(' :: rest') =>
        match rest'.span (· != ')') with
        | (url, ')' :: rest'') =>
          let t := go text
          match rewriteLink srcDir (String.ofList url) with
          | some href => "<a href=\"" ++ esc href ++ "\">" ++ t ++ "</a>" ++ go rest''
          | none => t ++ go rest''
        | _ => esc "[" ++ go rest
      | _ => esc "[" ++ go rest
    | c :: rest => esc (String.singleton c) ++ go rest
  go chars

def trim (s : String) : String := s.trimAscii.toString

def isTableSep (s : String) : Bool :=
  let t := trim s
  t.startsWith "|" && t.all (fun c => c == '|' || c == '-' || c == ':' || c == ' ')

def tableCells (s : String) : List String :=
  (trim s).splitOn "|" |>.map trim |>.filter (fun c => !c.isEmpty)

/-- markdown 子集 → HTML body。 -/
def render (srcDir md : String) : String := Id.run do
  let lines := md.splitOn "\n"
  let mut out : List String := []
  let mut inCode := false
  let mut codeBuf : List String := []
  let mut inList := false
  let mut para : List String := []
  let flushPara : List String → List String → List String := fun out para =>
    if para.isEmpty then out
    else out ++ ["<p>" ++ inline srcDir (String.intercalate " " para.reverse) ++ "</p>"]
  let closeList : List String → Bool → List String := fun out inList =>
    if inList then out ++ ["</ul>"] else out
  let mut i := 0
  while i < lines.length do
    let line := lines[i]!
    let t := trim line
    if inCode then
      if t.startsWith "```" then
        out := out ++ ["<pre><code>" ++ esc (String.intercalate "\n" codeBuf.reverse) ++ "\n</code></pre>"]
        codeBuf := []
        inCode := false
      else
        codeBuf := line :: codeBuf
    else if t.startsWith "```" then
      out := flushPara out para; para := []
      out := closeList out inList; inList := false
      inCode := true
    else if t.isEmpty then
      out := flushPara out para; para := []
      out := closeList out inList; inList := false
    else if t.startsWith "#" then
      out := flushPara out para; para := []
      out := closeList out inList; inList := false
      let level := (t.toList.takeWhile (· == '#')).length
      let text := trim (t.drop level).toString
      out := out ++ [s!"<h{level}>{inline srcDir text}</h{level}>"]
    else if t == "---" || t == "***" then
      out := flushPara out para; para := []
      out := closeList out inList; inList := false
      out := out ++ ["<hr>"]
    else if t.startsWith "|" then
      out := flushPara out para; para := []
      out := closeList out inList; inList := false
      -- 收集整個表格
      let mut rows : List (List String) := []
      let mut j := i
      while j < lines.length && (trim lines[j]!).startsWith "|" do
        if !isTableSep lines[j]! then rows := rows ++ [tableCells lines[j]!]
        j := j + 1
      i := j - 1
      match rows with
      | [] => pure ()
      | header :: body =>
        let th := String.join (header.map fun c => "<th>" ++ inline srcDir c ++ "</th>")
        let trs := body.map fun r =>
          "<tr>" ++ String.join (r.map fun c => "<td>" ++ inline srcDir c ++ "</td>") ++ "</tr>"
        out := out ++ ["<table><thead><tr>" ++ th ++ "</tr></thead><tbody>"
          ++ String.join trs ++ "</tbody></table>"]
    else if t.startsWith "- " || t.startsWith "* " then
      out := flushPara out para; para := []
      if !inList then out := out ++ ["<ul>"]; inList := true
      out := out ++ ["<li>" ++ inline srcDir (trim (t.drop 2).toString) ++ "</li>"]
    else if t.startsWith "> " then
      out := flushPara out para; para := []
      out := closeList out inList; inList := false
      out := out ++ ["<blockquote>" ++ inline srcDir (trim (t.drop 2).toString) ++ "</blockquote>"]
    else
      out := closeList out inList; inList := false
      para := t :: para
    i := i + 1
  out := flushPara out para
  out := closeList out inList
  if inCode then
    out := out ++ ["<pre><code>" ++ esc (String.intercalate "\n" codeBuf.reverse) ++ "\n</code></pre>"]
  return String.intercalate "\n" out

def css : String := "
body{font-family:system-ui,'Noto Sans TC',sans-serif;max-width:880px;margin:0 auto;
padding:1rem 1.2rem 3rem;line-height:1.7;color:#1a1a1a}
nav{border-bottom:2px solid #333;padding:.6rem 0;margin-bottom:1.2rem;font-size:.92rem}
nav a{margin-right:.7rem;color:#0645ad;text-decoration:none}
nav a:hover{text-decoration:underline}
pre{background:#f4f4f4;border:1px solid #ddd;border-radius:6px;padding:.8rem;overflow-x:auto}
code{font-family:ui-monospace,Menlo,monospace;font-size:.92em}
p code,li code,td code{background:#f0f0f0;padding:.05em .3em;border-radius:4px}
table{border-collapse:collapse;margin:1rem 0}
th,td{border:1px solid #ccc;padding:.35rem .6rem;text-align:left}
th{background:#f4f4f4}
blockquote{border-left:4px solid #ccc;margin-left:0;padding-left:1rem;color:#444}
@media (prefers-color-scheme:dark){
body{background:#161616;color:#e6e6e6}nav{border-color:#888}
pre,th{background:#222;border-color:#444}p code,li code,td code{background:#2a2a2a}
th,td{border-color:#444}nav a{color:#7ab8ff}}
"

def nav : String :=
  "<nav><a href=\"index.html\"><strong>leanux 文件</strong></a>"
  ++ String.join (pages.map fun p =>
      "<a href=\"" ++ p.out ++ "\">" ++ esc p.title ++ "</a>")
  ++ "</nav>"

def pageHtml (title body : String) : String :=
  "<!DOCTYPE html>\n<html lang=\"zh-Hant\"><head><meta charset=\"utf-8\">"
  ++ "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
  ++ "<title>" ++ esc title ++ " — leanux</title><style>" ++ css
  ++ "</style></head><body>" ++ nav ++ "<main>" ++ body ++ "</main></body></html>\n"

def indexBody : String :=
  "<h1>leanux 文件</h1>\n<p>Lean 的 Linux 系統層：系統程式設計、"
  ++ "系統工具與高效能 server。先讀教學，再查各層 README。</p>\n"
  ++ "<h2>教學</h2><ul>"
  ++ String.join ((pages.filter (·.src.startsWith "doc/tutorial/")).map fun p =>
      "<li><a href=\"" ++ p.out ++ "\">" ++ esc p.title ++ "</a></li>")
  ++ "</ul><h2>各層 README 與 roadmap</h2><ul>"
  ++ String.join ((pages.filter (fun p => !p.src.startsWith "doc/tutorial/")).map fun p =>
      "<li><a href=\"" ++ p.out ++ "\">" ++ esc p.title ++ "</a></li>")
  ++ "</ul>"

/-- 收集 HTML 中的內部 href（.html 檔名）。 -/
def internalHrefs (html : String) : List String :=
  (html.splitOn "href=\"").tail!.filterMap fun part =>
    let url := (part.splitOn "\"").head!
    if url.endsWith ".html" && !url.contains ':' then some url else none

end DocSite

open DocSite

def main : IO UInt32 := do
  let siteDir : System.FilePath := "doc/site"
  IO.FS.createDirAll siteDir
  let mut generated : List String := ["index.html"]
  let mut allHtml : List (String × String) := []
  for p in pages do
    let md ← IO.FS.readFile p.src
    let html := pageHtml p.title (render (srcDirOf p.src) md)
    IO.FS.writeFile (siteDir / p.out) html
    generated := p.out :: generated
    allHtml := (p.out, html) :: allHtml
  let index := pageHtml "文件首頁" indexBody
  IO.FS.writeFile (siteDir / "index.html") index
  allHtml := ("index.html", index) :: allHtml
  -- 連結檢查：所有內部 href 必須指向已產生的頁
  let mut broken : List String := []
  let mut linkCount := 0
  for (file, html) in allHtml do
    for href in internalHrefs html do
      linkCount := linkCount + 1
      unless generated.contains href do
        broken := s!"{file} -> {href}" :: broken
  IO.println s!"產生 {generated.length} 頁（含索引）到 doc/site/"
  IO.println s!"內部連結 {linkCount} 條，壞連結 {broken.length} 條"
  for b in broken do IO.eprintln s!"  BROKEN: {b}"
  return if broken.isEmpty then 0 else 1
