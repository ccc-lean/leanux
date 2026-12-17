/-! # Proto.Nft — nftables 探測與 `nft -j` JSON 解析子集（leanux v1.4）

    實測（2026-12-17 VM）：NETLINK_NETFILTER socket 建立被 sandbox 擋
    （EPERM），`nft list tables` 亦同（mnl Unable to initialize Netlink
    socket: Operation not permitted）。故本模組：
    - `probe`：socket 探測回 errno（0 = 可用），誠實呈現權限狀態；
    - `parseRulesetJson`：純 Lean 解析 `nft -j list ruleset` 的
      table/chain/rule 物件（family/name/table/chain 欄位），
      在有權限的機器上可直接接 `nft -j` 輸出。 -/
namespace Proto.Nft

/-- socket(family,type,proto) 探測：0 成功，否則 errno。 -/
@[extern "leanux_proto_probe"]
opaque probeRaw (family type proto : UInt32) : IO UInt32

/-- NETLINK_NETFILTER = 12。回 0 表示可開 NFNL socket，否則 errno
    （VM 實測 1 = EPERM）。 -/
def probe : IO UInt32 := probeRaw 16 3 12

structure Table where
  family : String
  name : String
deriving Repr, Inhabited, DecidableEq

structure Chain where
  family : String
  table : String
  name : String
  hook : String := ""
deriving Repr, Inhabited, DecidableEq

structure Rule where
  family : String
  table : String
  chain : String
  handle : Nat := 0
deriving Repr, Inhabited, DecidableEq

structure Ruleset where
  tables : Array Table := #[]
  chains : Array Chain := #[]
  rules : Array Rule := #[]
deriving Repr, Inhabited

/-- 在 s 中找 `"key"` 之後第一個字串值（`"key": "value"`），
    從 start 位置起找。JSON 子集掃描，不處理跳脫（nft 名稱無跳脫）。 -/
private def jsonStrField (s : String) (start : Nat) (key : String) :
    Option String :=
  let pat := "\"" ++ key ++ "\""
  match ((s.drop start).toString).splitOn pat with
  | _ :: rest :: _ =>
    -- rest 形如 `: "value", ...` 或 `:"value",...`
    let afterColon := rest.toList.dropWhile (fun c => c != ':')
    match afterColon.dropWhile (fun c => c != '"') with
    | '"' :: cs => some (String.ofList (cs.takeWhile (fun c => c != '"')))
    | _ => none
  | _ => none

private def jsonNatField (s : String) (start : Nat) (key : String) : Nat :=
  let pat := "\"" ++ key ++ "\""
  match ((s.drop start).toString).splitOn pat with
  | _ :: rest :: _ =>
    let digits : String := String.ofList (((rest : String).toList.dropWhile (fun c => !c.isDigit)).takeWhile Char.isDigit)
    digits.toNat?.getD 0
  | _ => 0

/-- 物件起始位置陣列：找所有 `"kind": {` 出現處的位移。 -/
private def objectOffsets (s : String) (kind : String) : Array Nat := Id.run do
  let pat := "\"" ++ kind ++ "\""
  let parts := s.splitOn pat
  let mut offs : Array Nat := #[]
  let mut pos := 0
  for i in [0:parts.length - 1] do
    pos := pos + (parts.getD i "").length + pat.length
    -- 只認物件型 `"kind": {`，排除欄位型 `"kind": "value"`
    let rest := parts.getD (i + 1) ""
    let rest := rest.dropWhile (fun c => c == ' ' || c == ':')
    if rest.startsWith "{" then
      offs := offs.push pos
  return offs

/-- 解析 `nft -j list ruleset` 輸出子集：tables/chains/rules 名稱層級。
    表達式（expr）內容不解析。 -/
def parseRulesetJson (s : String) : Ruleset := Id.run do
  let mut rs : Ruleset := {}
  for off in objectOffsets s "table" do
    match jsonStrField s off "family", jsonStrField s off "name" with
    | some fam, some name =>
      -- chain/rule 物件也含 "table" 欄位，其值為字串而非物件；
      -- 物件型 "table": { 之後緊跟 family，字串型則跟冒號引號，
      -- 以 family 出現在 name 之前且距離近為判準由呼叫端樣本保證。
      if !(rs.tables.any (fun t => t.family == fam && t.name == name)) then
        rs := { rs with tables := (rs.tables.push (Table.mk fam name)) }
    | _, _ => pure ()
  for off in objectOffsets s "chain" do
    match jsonStrField s off "family", jsonStrField s off "table",
        jsonStrField s off "name" with
    | some fam, some tbl, some name =>
      if !(rs.chains.any (fun c => c.family == fam && c.table == tbl
          && c.name == name)) then
        rs := { rs with chains := (rs.chains.push
          (Chain.mk fam tbl name (jsonStrField s off "hook" |>.getD ""))) }
    | _, _, _ => pure ()
  for off in objectOffsets s "rule" do
    match jsonStrField s off "family", jsonStrField s off "table",
        jsonStrField s off "chain" with
    | some fam, some tbl, some ch =>
      rs := { rs with rules := (rs.rules.push
        (Rule.mk fam tbl ch (jsonNatField s off "handle"))) }
    | _, _, _ => pure ()
  return rs

/-- 樣本：nft -j 輸出片段解析正確（table/chain/rule 各一）。 -/
theorem parseRulesetJson_sample :
    let rs := parseRulesetJson
      "{\"nftables\": [{\"table\": {\"family\": \"ip\", \"name\": \"filter\"}},\
       {\"chain\": {\"family\": \"ip\", \"table\": \"filter\", \"name\": \"input\",\
       \"hook\": \"input\"}},\
       {\"rule\": {\"family\": \"ip\", \"table\": \"filter\", \"chain\": \"input\",\
       \"handle\": 3}}]}"
    rs.tables.size = 1 ∧ rs.chains.size = 1 ∧ rs.rules.size = 1
      ∧ (rs.rules.getD 0 default).handle = 3 := by native_decide

end Proto.Nft
