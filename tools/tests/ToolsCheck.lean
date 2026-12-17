import Tools

/-! tools 純函數測試：wc/head/tail/sort/uniq/grep 固定樣本。
    跑法：lake env lean --run tools/tests/ToolsCheck.lean -/

open Tools

def checks : List (String × Bool) :=
  [ ("wc empty", wcCounts "" == (0, 0, 0))
  , ("wc one line", wcCounts "hello world\n" == (1, 2, 12))
  , ("wc no trailing nl", wcCounts "a b c" == (0, 3, 5))
  , ("wc multi", wcCounts "one\ntwo three\n\nfour\n" == (4, 4, 20))
  , ("wc tabs/cr", countWords "a\tb\r\nc" == 3)
  , ("wc leading spaces", countWords "   hi  there  " == 2)
  , ("wc utf8 bytes", countBytes "中文\n" == 7)
  , ("wc lines only nl", countLines "\n\n\n" == 3)
  , ("head 2", takeLines 2 "a\nb\nc\n" == "a\nb")
  , ("head 0", takeLines 0 "a\nb\n" == "")
  , ("head over", takeLines 10 "a\nb\n" == "a\nb\n")
  , ("head no trailing", takeLines 1 "abc" == "abc")
  , ("tail 2", dropLines 2 "a\nb\nc\n" == "b\nc")
  , ("tail 1", dropLines 1 "a\nb\nc\n" == "c")
  , ("tail over", dropLines 10 "a\nb\n" == "a\nb")
  , ("tail no trailing", dropLines 1 "a\nb" == "b")
  , ("sort lex", sortLines false false ["banana", "apple", "cherry"]
      == ["apple", "banana", "cherry"])
  , ("sort rev", sortLines false true ["a", "c", "b"] == ["c", "b", "a"])
  , ("sort numeric", sortLines true false ["10 x", "2 y", "-3 z", "1"]
      == ["-3 z", "1", "2 y", "10 x"])
  , ("sort numeric tie", sortLines true false ["2 b", "2 a"] == ["2 a", "2 b"])
  , ("sort empty", sortLines false false [] == [])
  , ("leadingInt", leadingInt "  -42abc" == -42 && leadingInt "abc" == 0
      && leadingInt "+7" == 7)
  , ("uniq basic", uniqLines ["a", "a", "b", "b", "b", "a"] == ["a", "b", "a"])
  , ("uniq counts", uniqCounts ["a", "a", "b"] == [(2, "a"), (1, "b")])
  , ("uniq empty", uniqLines [] == [] && uniqCounts [] == [])
  , ("grep basic", grepLines false "an" ["banana", "apple", "cherry"]
      == [(1, "banana")])
  , ("grep case", grepLines false "AN" ["banana"] == []
      && grepLines true "AN" ["banana"] == [(1, "banana")])
  , ("grep empty pattern", grepLines false "" ["a", "b"] == [(1, "a"), (2, "b")])
  , ("grep no match", grepLines false "z" ["a", "b"] == [])
  , ("textLines trailing", textLines "a\nb\n" == ["a", "b"]
      && textLines "" == [] && textLines "a\n\nb" == ["a", "", "b"])
  -- 第三批（v0.7）
  , ("sha256 empty", sha256Hex ByteArray.empty ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
  , ("sha256 abc", sha256Hex "abc".toUTF8 ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  , ("sha256 56a pad edge", sha256Hex (String.ofList (List.replicate 56 'a')).toUTF8 ==
      "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")
  , ("sha256 1000a", sha256Hex (String.ofList (List.replicate 1000 'a')).toUTF8 ==
      "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
  , ("md5 empty", md5Hex ByteArray.empty == "d41d8cd98f00b204e9800998ecf8427e")
  , ("md5 64a", md5Hex (String.ofList (List.replicate 64 'a')).toUTF8 ==
      "014842d480b571495a4a0363793f7367")
  , ("base64 enc", base64Encode "hello world\n".toUTF8 == "aGVsbG8gd29ybGQK"
      && base64Encode ByteArray.empty == "" && base64Encode "f".toUTF8 == "Zg=="
      && base64Encode "fo".toUTF8 == "Zm8=")
  , ("base64 dec", base64Decode "aGVsbG8gd29ybGQK" == some "hello world\n".toUTF8
      && base64Decode "!!!" == none)
  , ("base64 wrap", wrapColumns 4 "abcdefghij" == "abcd\nefgh\nij")
  , ("hexdump", hexdumpC "Hi\n".toUTF8 ==
      "00000000  48 69 0a                                          |Hi.|\n00000003")
  , ("file magic", fileMagic "%PDF-1.7".toUTF8 == "PDF document"
      && fileMagic ByteArray.empty == "empty"
      && fileMagic "plain text\n".toUTF8 == "ASCII text"
      && fileMagic (ByteArray.mk #[0x7f, 0x45, 0x4c, 0x46, 2, 1]) ==
         "ELF 64-bit LSB executable")
  , ("cut fields", cutFields ':' [1, 3] false "a:b:c" == some "a:c"
      && cutFields ':' [2] false "nodelim" == some "nodelim"
      && cutFields ':' [2] true "nodelim" == none)
  , ("cut chars", cutChars [2, 4] "abcd" == "bd"
      && parseFieldList "1,3-5" == some [1, 3, 4, 5]
      && parseFieldList "0" == none)
  , ("tr upper", trTranslate (expandTrSet "a-z") (expandTrSet "A-Z") "hello" == "HELLO")
  , ("tr delete/squeeze", trDelete (expandTrSet "aeiou") "hello" == "hll"
      && trSqueeze (expandTrSet "a") "aaabaaa" == "aba")
  , ("tr class/escape", trTranslate (expandTrSet "[:lower:]") (expandTrSet "[:upper:]") "aBc" == "ABC"
      && expandTrSet "\\n\\t" == ['\n', '\t'])
  , ("paste", pasteLines "\t" [["a", "b"], ["1"]] == ["a\t1", "b\t"]
      && pasteSerial "," [["a", "b"], ["1", "2"]] == ["a,b", "1,2"])
  , ("seq", seqList 1 2 7 == [1, 3, 5, 7] && seqList 5 (-2) 1 == [5, 3, 1]
      && seqList 1 1 0 == [])
  , ("date epoch", formatDate 0 "%Y-%m-%d %H:%M:%S %a" == "1970-01-01 00:00:00 Thu")
  , ("date known", formatDate 1700000000 "%F %T %A" == "2023-11-14 22:13:20 Tuesday")
  , ("diff same", unifiedDiff "a" "b" ["x", "y"] ["x", "y"] == "")
  , ("diff change", unifiedDiff "a" "b" ["1", "2", "3"] ["1", "X", "3"] ==
      "--- a\n+++ b\n@@ -1,3 +1,3 @@\n 1\n-2\n+X\n 3\n")
  , ("patch apply", match applyPatch ["1", "2", "3"]
      (unifiedDiff "a" "b" ["1", "2", "3"] ["1", "X", "3", "4"]) with
      | .ok ls => ls == ["1", "X", "3", "4"] | .error _ => false)
  , ("patch mismatch", match applyPatch ["9"]
      (unifiedDiff "a" "b" ["1"] ["2"]) with | .error _ => true | .ok _ => false)
  , ("xargs split", xargsSplit "a 'b c' \"d e\" f\\ g" == ["a", "b c", "d e", "f g"])
  , ("find size spec", parseSizeSpec "+1k" == some ('+', 1024)
      && sizeMatches ('+', 1024) 1025 && !sizeMatches ('+', 1024) 1024
      && parseSizeSpec "2c" == some ('=', 2))
  , ("find mtime spec", mtimeMatches ('-', 1) 100000 100000
      && mtimeMatches ('+', 1) (86400 * 5) 0)  -- 第四批（v0.9）
  , ("regex basic", match Regex.parse "^a(b|c)+d$" with
      | .ok re => re.fullMatch "abcbd" && !re.fullMatch "ad" | .error _ => false)
  , ("regex class", match Regex.parse "[0-9]{2,3}" with
      | .ok re => re.isMatch "x123y" && !re.isMatch "x1y" | .error _ => false)
  , ("regex neg class", match Regex.parse "^[^0-9]+$" with
      | .ok re => re.fullMatch "abc" && !re.fullMatch "a1" | .error _ => false)
  , ("regex escape", match Regex.parse "\\d+\\s\\w+" with
      | .ok re => re.isMatch "42 answer" | .error _ => false)
  , ("regex posix", match Regex.parse "[[:upper:]][[:lower:]]+" with
      | .ok re => re.isMatch "Hello" | .error _ => false)
  , ("regex replace", match Regex.parse "[0-9]+" with
      | .ok re => re.replaceAll "<&>" "a12b3" == "a<12>b<3>" | .error _ => false)
  , ("regex bad", match Regex.parse "(abc" with | .error _ => true | .ok _ => false)
  , ("sed subst", match parseSed "s/foo/bar/g" with
      | .ok cmds => sedRun cmds false ["foo foo", "baz"] == ["bar bar", "baz"]
      | .error _ => false)
  , ("sed addr delete", match parseSed "2d" with
      | .ok cmds => sedRun cmds false ["a", "b", "c"] == ["a", "c"]
      | .error _ => false)
  , ("sed -n regex p", match parseSed "/b/p" with
      | .ok cmds => sedRun cmds true ["a", "b", "cb"] == ["b", "cb"]
      | .error _ => false)
  , ("sed range", match parseSed "2,3d" with
      | .ok cmds => sedRun cmds false ["1", "2", "3", "4"] == ["1", "4"]
      | .error _ => false)
  , ("awk fields", match parseAwk "{print $2, $NF, NR}" with
      | .ok rules => awkRun rules none ["a b c", "x y"] == ["b c 1", "y y 2"]
      | .error _ => false)
  , ("awk pattern", match parseAwk "/err/ {print NR}" with
      | .ok rules => awkRun rules none ["ok", "err here", "err"] == ["2", "3"]
      | .error _ => false)
  , ("awk -F", match parseAwk "$1 == \"a\" {print $2}" with
      | .ok rules => awkRun rules (some ':') ["a:1", "b:2"] == ["1"]
      | .error _ => false)
  , ("cron step", match parseCron "*/15 9-17 * * MON-FRI" with
      | .ok c => c.minutes == [0, 15, 30, 45] && c.dows == [1, 2, 3, 4, 5]
      | .error _ => false)
  , ("cron next step", match parseCron "*/20 * * * *" with
      | .ok c => cronNext c 0 == some 1200 | .error _ => false)
  , ("gzip roundtrip big", match gzipDecompress
        (gzipCompress (ByteArray.mk (Array.replicate 70000 65))) with
      | .ok d => d.size == 70000 | .error _ => false)
  , ("tar roundtrip2", match (tarCreate
        [TarEntry.mk "dir/" 493 0 '5' ByteArray.empty,
         TarEntry.mk "dir/a.txt" 420 0 '0' "hello\n".toUTF8]).bind tarParse with
      | .ok es => es.map (·.name) == ["dir/", "dir/a.txt"]
      | .error _ => false)
  ]

def main : IO UInt32 := do
  let mut passed := 0
  for (name, ok) in checks do
    if ok then passed := passed + 1; IO.println s!"PASS {name}"
    else IO.println s!"FAIL {name}"
  IO.println s!"{passed}/{checks.length} passed"
  return if passed == checks.length then 0 else 1
