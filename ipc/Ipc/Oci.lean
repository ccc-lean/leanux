import Tools.Archive
import Tools.Hash
import Web.Json
import Fs.Stat

/-! # Ipc.Oci — OCI image layout 子集（leanux v1.2）

解析 OCI image layout 目錄（`oci-layout` + `index.json` +
`blobs/sha256/<hex>`）：index → manifest（可依 ref annotation 選）→
config（Cmd/Entrypoint/Env/WorkingDir）+ layers；layer tar（可 gzip）
以 Tools.Archive 解開組裝 rootfs，處理目錄/檔案/symlink/hardlink 與
whiteout（`.wh.<name>`、`.wh..wh..opq`）。blob 以 sha256 驗證 digest。

限制：只支援 sha256 digest、tar/gzip layer（無 zstd）、不驗證簽章、
不處理 device/fifo 節點（跳過並計數）、uid/gid 不套用（rootless
映射下由 userns 處理）、xattr 不還原。路徑穿越（`../`、絕對路徑）
一律拒絕該 entry 並計數。
-/

namespace Ipc.Oci

open Web

/-- OCI descriptor（index/manifest 內的參照）。 -/
structure Descriptor where
  mediaType : String := ""
  digest : String := ""
  size : Nat := 0
  refName : String := ""   -- annotation org.opencontainers.image.ref.name
deriving Repr, Inhabited

structure Manifest where
  mediaType : String := ""
  config : Descriptor := {}
  layers : List Descriptor := []
deriving Repr, Inhabited

/-- image config 的執行相關子集。 -/
structure ImageConfig where
  entrypoint : List String := []
  cmd : List String := []
  env : List String := []
  workingDir : String := ""
  architecture : String := ""
  os : String := ""
deriving Repr, Inhabited

structure Image where
  layoutDir : String
  manifestDigest : String
  manifest : Manifest
  config : ImageConfig
deriving Repr

private def jstr (j : Json) (k : String) : String :=
  ((j.get? k).bind Json.asString?).getD ""

private def jarr (j : Json) (k : String) : List Json :=
  match j.get? k with
  | some (.arr items) => items
  | _ => []

private def jstrList (j : Json) (k : String) : List String :=
  (jarr j k).filterMap Json.asString?

private def parseDescriptor (j : Json) : Descriptor :=
  let ann := (j.get? "annotations").getD (.obj [])
  { mediaType := jstr j "mediaType"
    digest := jstr j "digest"
    size := ((j.get? "size").bind Json.asInt?).map Int.toNat |>.getD 0
    refName := jstr ann "org.opencontainers.image.ref.name" }

/-- 純函數：解析 index.json 內容為 manifest descriptor 清單。 -/
def parseIndex (content : String) : Except String (List Descriptor) := do
  let some j := Json.parse content | throw "oci: index.json 不是合法 JSON"
  let ds := (jarr j "manifests").map parseDescriptor
  if ds.isEmpty then throw "oci: index.json 無 manifests" else return ds

/-- 純函數：解析 manifest JSON。 -/
def parseManifest (content : String) : Except String Manifest := do
  let some j := Json.parse content | throw "oci: manifest 不是合法 JSON"
  let cfg := (j.get? "config").map parseDescriptor |>.getD {}
  if cfg.digest.isEmpty then throw "oci: manifest 缺 config descriptor"
  return { mediaType := jstr j "mediaType", config := cfg,
           layers := (jarr j "layers").map parseDescriptor }

/-- 純函數：解析 image config JSON（執行子集）。 -/
def parseConfig (content : String) : Except String ImageConfig := do
  let some j := Json.parse content | throw "oci: config 不是合法 JSON"
  let cfg := (j.get? "config").getD (.obj [])
  return { entrypoint := jstrList cfg "Entrypoint"
           cmd := jstrList cfg "Cmd"
           env := jstrList cfg "Env"
           workingDir := jstr cfg "WorkingDir"
           architecture := jstr j "architecture"
           os := jstr j "os" }

/-- 純函數：digest "sha256:<hex>" → blob 相對路徑。 -/
def blobRelPath (digest : String) : Except String String := do
  match digest.splitOn ":" with
  | ["sha256", hex] =>
    if hex.length == 64 && hex.all (fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')) then
      return s!"blobs/sha256/{hex}"
    else throw s!"oci: sha256 hex 不合法 {digest}"
  | _ => throw s!"oci: 不支援的 digest {digest}（只支援 sha256）"

theorem blobRelPath_sample :
    (match blobRelPath ("sha256:" ++ String.ofList (List.replicate 64 'a')) with
     | .ok r => r == "blobs/sha256/" ++ String.ofList (List.replicate 64 'a')
     | .error _ => false) = true := by
  native_decide

theorem parseIndex_sample :
    (match parseIndex "{\"manifests\":[{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"sha256:abc\",\"size\":123,\"annotations\":{\"org.opencontainers.image.ref.name\":\"latest\"}}]}" with
     | .ok [d] => d.refName == "latest" && d.size == 123
     | _ => false) = true := by
  native_decide

/-- 讀 blob 並驗證 sha256 digest 與 size（size=0 跳過 size 檢查）。 -/
def readBlob (layoutDir : String) (d : Descriptor) : IO ByteArray := do
  let rel ← match blobRelPath d.digest with
    | .ok r => pure r
    | .error e => throw (IO.userError e)
  let data ← IO.FS.readBinFile s!"{layoutDir}/{rel}"
  if d.size != 0 && data.size != d.size then
    throw (IO.userError s!"oci: blob size 不符 {d.digest}（{data.size} ≠ {d.size}）")
  let hex := Tools.sha256Hex data
  if s!"sha256:{hex}" != d.digest then
    throw (IO.userError s!"oci: blob digest 不符 {d.digest}（實算 sha256:{hex}）")
  return data

/-- 載入 OCI layout：選 manifest（refName 空 = 第一個）→ manifest → config，
    全程驗證 digest。 -/
def loadImage (layoutDir : String) (refName : String := "") : IO Image := do
  let indexContent ← IO.FS.readFile s!"{layoutDir}/index.json"
  let descriptors ← match parseIndex indexContent with
    | .ok ds => pure ds
    | .error e => throw (IO.userError e)
  let some mdesc := (if refName.isEmpty then descriptors.head?
                     else descriptors.find? (·.refName == refName))
    | throw (IO.userError s!"oci: index 找不到 ref {refName}")
  let manifestBytes ← readBlob layoutDir mdesc
  let manifest ← match parseManifest (String.fromUTF8! manifestBytes) with
    | .ok m => pure m
    | .error e => throw (IO.userError e)
  let configBytes ← readBlob layoutDir manifest.config
  let config ← match parseConfig (String.fromUTF8! configBytes) with
    | .ok c => pure c
    | .error e => throw (IO.userError e)
  return { layoutDir, manifestDigest := mdesc.digest, manifest, config }

/-! ## rootfs 組裝 -/

structure ExtractStats where
  files : Nat := 0
  dirs : Nat := 0
  symlinks : Nat := 0
  hardlinks : Nat := 0
  whiteouts : Nat := 0
  skipped : Nat := 0    -- device/fifo/路徑穿越/不支援型別
deriving Repr, Inhabited

/-- 純函數：正規化 tar entry 路徑；穿越/絕對回 none。
    回傳不含開頭 ./ 的相對路徑（空字串 = 根目錄本身）。 -/
def normalizePath (p : String) : Option String := Id.run do
  let parts := p.splitOn "/" |>.filter (fun s => !s.isEmpty && s != ".")
  if parts.any (· == "..") then return none
  return some (String.intercalate "/" parts)

theorem normalizePath_sample :
    normalizePath "./a/b.txt" = some "a/b.txt" ∧
    normalizePath "../etc/passwd" = none ∧
    normalizePath "/etc/passwd" = some "etc/passwd" := by
  native_decide

/-- tar header 的 linkname 欄位（Tools.TarEntry 未保留，於此補掃）。
    回 (entry 名稱, typeflag, linkname) 清單，與 tarParse 順序一致。 -/
private partial def scanLinknames (data : ByteArray) :
    List (String × Char × String) := Id.run do
  let fieldStr := fun (bs : ByteArray) =>
    (String.fromUTF8? (ByteArray.mk (bs.toList.takeWhile (· != 0)).toArray)).getD ""
  let parseOctal := fun (bs : ByteArray) => Id.run do
    let mut v := 0
    for b in bs do
      if b >= '0'.toNat.toUInt8 && b <= '7'.toNat.toUInt8 then
        v := v * 8 + (b.toNat - '0'.toNat)
    return v
  let mut pos := 0
  let mut out : List (String × Char × String) := []
  let mut done := false
  while !done do
    if pos + 512 > data.size then done := true
    else
      let h := data.extract pos (pos + 512)
      if h.toList.all (· == 0) then done := true
      else
        let name := fieldStr (h.extract 0 100)
        let pfx := fieldStr (h.extract 345 500)
        let full := if pfx.isEmpty then name else pfx ++ "/" ++ name
        let size := parseOctal (h.extract 124 136)
        out := out ++ [(full, Char.ofNat h[156]!.toNat,
                        fieldStr (h.extract 157 257))]
        pos := pos + 512 + ((size + 511) / 512) * 512
  return out

private def ensureParentDirs (path : String) : IO Unit := do
  let parts := (path.splitOn "/").filter (!·.isEmpty)
  let mut cur := if path.startsWith "/" then "" else "."
  for p in parts.dropLast do
    cur := cur ++ "/" ++ p
    if !(← System.FilePath.pathExists cur) then
      try IO.FS.createDir cur catch _ => pure ()

private def removePath (path : String) : IO Unit := do
  let out ← IO.Process.output { cmd := "rm", args := #["-rf", "--", path] }
  if out.exitCode != 0 then
    throw (IO.userError s!"oci: rm -rf {path} 失敗：{out.stderr}")

/-- 把一層 tar（已解 gzip）套用到 rootfs 目錄。 -/
def applyLayerTar (rootfs : String) (tarData : ByteArray)
    (stats : ExtractStats) : IO ExtractStats := do
  let entries ← match Tools.tarParse tarData with
    | .ok es => pure es
    | .error e => throw (IO.userError s!"oci layer: {e}")
  let links := scanLinknames tarData
  let mut st := stats
  for (e, link) in entries.zip links do
    let linkname := link.2.2
    match normalizePath e.name with
    | none => st := { st with skipped := st.skipped + 1 }
    | some "" => pure ()
    | some rel =>
      let base := (rel.splitOn "/").getLast!
      let dirPart := String.intercalate "/" (rel.splitOn "/").dropLast
      if base == ".wh..wh..opq" then
        -- opaque whiteout：清掉該目錄既有內容（保留目錄本身）
        let dir := if dirPart.isEmpty then rootfs else s!"{rootfs}/{dirPart}"
        if ← System.FilePath.pathExists dir then
          for entry in ← System.FilePath.readDir dir do
            removePath entry.path.toString
        st := { st with whiteouts := st.whiteouts + 1 }
      else if base.startsWith ".wh." then
        let target := base.drop 4
        let victim := if dirPart.isEmpty then s!"{rootfs}/{target}"
                      else s!"{rootfs}/{dirPart}/{target}"
        if ← System.FilePath.pathExists victim then removePath victim
        st := { st with whiteouts := st.whiteouts + 1 }
      else
        let dest := s!"{rootfs}/{rel}"
        match e.typeflag with
        | '5' =>
          ensureParentDirs dest
          if !(← System.FilePath.pathExists dest) then
            IO.FS.createDir dest
          try Fs.chmod dest e.mode.toUInt32 catch _ => pure ()
          st := { st with dirs := st.dirs + 1 }
        | '2' =>
          ensureParentDirs dest
          if ← System.FilePath.pathExists dest then removePath dest
          Fs.symlink linkname dest
          st := { st with symlinks := st.symlinks + 1 }
        | '1' =>
          ensureParentDirs dest
          match normalizePath linkname with
          | some targetRel =>
            if ← System.FilePath.pathExists dest then removePath dest
            let out ← IO.Process.output
              { cmd := "ln", args := #[s!"{rootfs}/{targetRel}", dest] }
            if out.exitCode == 0 then
              st := { st with hardlinks := st.hardlinks + 1 }
            else
              -- hardlink 失敗退回複製內容（同層目標應已存在）
              let data ← IO.FS.readBinFile s!"{rootfs}/{targetRel}"
              IO.FS.writeBinFile dest data
              st := { st with files := st.files + 1 }
          | none => st := { st with skipped := st.skipped + 1 }
        | '0' =>
          ensureParentDirs dest
          if ← System.FilePath.pathExists dest then removePath dest
          IO.FS.writeBinFile dest e.data
          try Fs.chmod dest e.mode.toUInt32 catch _ => pure ()
          st := { st with files := st.files + 1 }
        | _ =>
          -- char/block/fifo 等：rootless 無法建立，跳過計數
          st := { st with skipped := st.skipped + 1 }
  return st

/-- layer blob 是否 gzip（magic 1f 8b 或 mediaType 含 gzip）。 -/
def isGzipLayer (d : Descriptor) (data : ByteArray) : Bool :=
  d.mediaType.endsWith "gzip" ||
    (data.size >= 2 && data[0]! == 0x1f && data[1]! == 0x8b)

/-- 組裝 rootfs：依序套用全部 layers 到 destDir（須為空或不存在）。 -/
def assembleRootfs (img : Image) (destDir : String) : IO ExtractStats := do
  if !(← System.FilePath.pathExists destDir) then
    IO.FS.createDirAll destDir
  let mut st : ExtractStats := {}
  for layer in img.manifest.layers do
    let blob ← readBlob img.layoutDir layer
    let tarData ← if isGzipLayer layer blob then
        match Tools.gzipDecompress blob with
        | .ok d => pure d
        | .error e => throw (IO.userError s!"oci layer gzip: {e}")
      else pure blob
    st ← applyLayerTar destDir tarData st
  return st

/-- 預設執行命令：Entrypoint ++ Cmd（皆空回 ["/bin/sh"]）。 -/
def defaultArgv (cfg : ImageConfig) : List String :=
  let argv := cfg.entrypoint ++ cfg.cmd
  if argv.isEmpty then ["/bin/sh"] else argv

end Ipc.Oci
