import std / [assertions, json, os, osproc, strutils, sets]
import "../../src/lengc/sourcemap_vlq"

proc decodeVLQ(s: string): seq[int] =
  result = @[]
  var b64Table: array[128, int]
  for i, c in alphabet:
    b64Table[c.ord] = i
  var shift = 0
  var value = 0
  for c in s:
    let v = b64Table[c.ord]
    value += (v and valueMask) shl shift
    if (v and continuationBit) != 0:
      shift += 5
      continue
    result.add((value shr 1) * (if (value and 1) != 0: -1 else: 1))
    shift = 0
    value = 0

proc arg(name: string): string =
  let prefix = "--" & name & ":"
  for p in commandLineParams():
    if p.startsWith(prefix): return p[prefix.len .. ^1]
  result = ""

let binDir = if arg("bindir").len > 0: arg("bindir") else: getCurrentDir() / "bin"
let nimonyExe = binDir / "nimony".addFileExt(ExeExt)
let workDir = (if arg("cachedir").len > 0: arg("cachedir") else: "nimcache") / "macrosourcemap_test"
removeDir(workDir)
createDir(workDir)

# 1. End-to-end test: nested templates + real multi-statement macro expansion
let progPath = workDir / "tmacro_sourcemap.nim"
let cacheDir = workDir / "cache"
let exeOut = workDir / "tmacro_sourcemap".addFileExt(ExeExt)

writeFile(progPath, """import std/[syncio, macros]

template innerAdd(acc: var int; delta: int) =
  acc = acc + delta
  acc = acc + 1

template outerAdd(acc, delta: untyped) =
  innerAdd(acc, delta)

macro addTwice(acc: untyped; amount: untyped): untyped =
  result = newStmtList()
  result.add parseStmt(acc.strVal & " = " & acc.strVal & " + " & $amount.intVal)
  result.add parseStmt(acc.strVal & " = " & acc.strVal & " + " & $amount.intVal)

proc runWork(seed: int): int =
  var total = seed
  outerAdd(total, 5)
  addTwice(total, 10)
  result = total

let answer = runWork(1)
echo answer
""")

let cmd = quoteShell(nimonyExe) & " c -g --sourcemap:on --silentMake --nimcache:" &
          quoteShell(cacheDir) & " -o:" & quoteShell(exeOut) & " " & quoteShell(progPath)
let (buildOut, buildCode) = execCmdEx(cmd)
assert buildCode == 0, "nimony build failed:\n" & buildOut

let (runOut, runCode) = execCmdEx(quoteShell(exeOut))
# 1 + 5 + 1 + 10 + 10 = 27
assert runCode == 0 and runOut.strip == "27", "unexpected output: " & runOut

# Verify expanded.nim exists and has readable rendered Nim code
let expandedPath = normalizedPath(absolutePath(cacheDir / "expanded.nim"))
assert fileExists(expandedPath), "missing expanded.nim at " & expandedPath
let expandedSrc = readFile(expandedPath)
assert "# outerAdd expansion" in expandedSrc, "missing outerAdd header in expanded.nim:\n" & expandedSrc
assert "# innerAdd expansion" in expandedSrc, "missing innerAdd header in expanded.nim:\n" & expandedSrc
assert "# addTwice expansion" in expandedSrc, "missing addTwice header in expanded.nim:\n" & expandedSrc
assert "total = total + 10" in expandedSrc, "missing rendered macro stmt in expanded.nim:\n" & expandedSrc

# Locate and validate Schema-2 macro_sourcemap_*.json
var smFiles: seq[string] = @[]
for path in walkDirRec(cacheDir):
  let fn = extractFilename(path)
  if fn.startsWith("macro_sourcemap_") and fn.endsWith(".json"):
    smFiles.add path
assert smFiles.len > 0, "no macro_sourcemap_*.json emitted in " & cacheDir

var foundOuter = false
var foundInner = false
var foundAddTwice = false
var outerExpId = -1
var innerExpId = -1
var addTwiceFirst = -1
var addTwiceLast = -1
var innerFirst = -1
var innerLast = -1
var progAbs = normalizedPath(absolutePath(progPath))

for smFile in smFiles:
  let j = parseJson(readFile(smFile))
  assert j["schema"].getInt == 2, "expected schema 2 in " & smFile
  assert j["expandedFilename"].getStr == expandedPath,
    "expandedFilename mismatch: " & j["expandedFilename"].getStr & " vs " & expandedPath
  assert j["expansions"].kind == JArray
  assert j["locations"].kind == JObject
  assert j["expressionLocations"].kind == JObject
  assert j["expandedEntries"].kind == JObject
  assert j["topLevelLines"].kind == JObject

  if j["expansions"].len == 0: continue

  for e in j["expansions"]:
    let name = e["name"].getStr
    assert e["path"].getStr == expandedPath
    assert e["firstLine"].getInt > 0
    assert e["lastLine"].getInt >= e["firstLine"].getInt
    assert e["site"]["file"].getStr.len > 0
    assert e["site"]["line"].getInt > 0
    assert e["site"]["col"].getInt >= 0
    assert e["definition"]["file"].getStr == progAbs
    assert e["definition"]["line"].getInt > 0
    assert e["definition"]["col"].getInt >= 0
    if name == "outerAdd":
      foundOuter = true
      outerExpId = e["id"].getInt
      assert e["parentId"].getInt == -1
      assert e["fromMacro"].getBool == false
      assert e["site"]["file"].getStr == progAbs
      assert e["site"]["line"].getInt == 17
      assert e["definition"]["line"].getInt == 7
    elif name == "innerAdd":
      foundInner = true
      innerExpId = e["id"].getInt
      innerFirst = e["firstLine"].getInt
      innerLast = e["lastLine"].getInt
      assert e["fromMacro"].getBool == false
      assert e["site"]["file"].getStr == expandedPath
      assert e["definition"]["line"].getInt == 3
    elif name == "addTwice":
      foundAddTwice = true
      addTwiceFirst = e["firstLine"].getInt
      addTwiceLast = e["lastLine"].getInt
      assert e["parentId"].getInt == -1
      assert e["fromMacro"].getBool == true
      assert e["site"]["file"].getStr == progAbs
      assert e["site"]["line"].getInt == 18
      assert e["definition"]["line"].getInt == 10
      assert addTwiceLast - addTwiceFirst >= 2,
        "expected multi-line addTwice expansion, got " & $addTwiceFirst & ".." & $addTwiceLast

  if foundOuter and foundInner and foundAddTwice:
    # Check nested parentId and entryExpandedLine chaining
    for e in j["expansions"]:
      if e["name"].getStr == "innerAdd":
        assert e["parentId"].getInt == outerExpId,
          "expected innerAdd.parentId == outerExpId (" & $outerExpId & "), got " & $e["parentId"].getInt

    var foundChainedOuterLoc = false
    var addTwiceLocLines = initHashSet[int]()
    for lineKey, loc in j["locations"].pairs:
      let ln = parseInt(lineKey)
      let expId = loc["expansionId"].getInt
      if expId == outerExpId and loc["entryExpandedLine"].getInt > 0:
        let entryLn = loc["entryExpandedLine"].getInt
        assert entryLn > innerFirst and entryLn <= innerLast,
          "outerAdd entryExpandedLine " & $entryLn & " outside innerAdd " & $innerFirst & ".." & $innerLast
        assert loc["entryExpandedCol"].getInt >= 0
        foundChainedOuterLoc = true
      if ln > addTwiceFirst and ln <= addTwiceLast:
        addTwiceLocLines.incl ln

    assert foundChainedOuterLoc, "missing chained entryExpandedLine on outerAdd location"
    assert addTwiceLocLines.len >= 2,
      "expected >= 2 distinct lines in locations for addTwice, got " & $addTwiceLocLines

    # Check expressionLocations has line:col entries
    assert j["expressionLocations"].len > 0, "expected non-empty expressionLocations"
    for key, _ in j["expressionLocations"].pairs:
      let parts = key.split(':')
      assert parts.len == 2 and parseInt(parts[0]) > 0 and parseInt(parts[1]) >= 0

    # Check expandedEntries maps call-site lines 17 (outerAdd -> innerAdd) and 18 (addTwice)
    assert j["expandedEntries"].hasKey(progAbs),
      "expandedEntries missing " & progAbs
    let progEntries = j["expandedEntries"][progAbs]
    assert progEntries.hasKey("17"), "expandedEntries missing outerAdd site line 17"
    assert progEntries.hasKey("18"), "expandedEntries missing addTwice site line 18"
    let entry17 = progEntries["17"].getInt
    assert entry17 > innerFirst and entry17 <= innerLast,
      "expandedEntries[17]=" & $entry17 & " should resolve to deepest innerAdd line"

assert foundOuter and foundInner and foundAddTwice,
  "missing expected expansions (outer=" & $foundOuter & " inner=" & $foundInner & " addTwice=" & $foundAddTwice & ")"

# Verify .c.map maps generated C lines to BOTH expanded.nim (multi-line for macro + nested template) AND user .nim, with zero #line directives
var mappedUserLines = initHashSet[int]()
var mappedExpandedLines = initHashSet[int]()
for path in walkDirRec(cacheDir):
  if path.endsWith(".c"):
    let cSrc = readFile(path)
    assert "\n#line " notin cSrc and not cSrc.startsWith("#line "), "unexpected #line in " & path
  elif path.endsWith(".c.map"):
    let j = parseJson(readFile(path))
    assert j["version"].getInt == 3
    var sources: seq[string] = @[]
    for s in j["sources"]:
      sources.add s.getStr
    var srcIdx = 0
    var origLine = 0
    var origCol = 0
    for lineStr in j["mappings"].getStr.split(';'):
      var genCol = 0
      for seg in lineStr.split(','):
        if seg.len == 0: continue
        let fields = decodeVLQ(seg)
        genCol += fields[0]
        srcIdx += fields[1]
        origLine += fields[2]
        origCol += fields[3]
        if sources[srcIdx] == progAbs:
          mappedUserLines.incl(origLine + 1)
        elif sources[srcIdx] == expandedPath:
          mappedExpandedLines.incl(origLine + 1)

assert 16 in mappedUserLines and 19 in mappedUserLines,
  "expected user .nim lines 16 and 19 in .c.map, got " & $mappedUserLines
var addTwiceCMapLines = 0
for ln in mappedExpandedLines:
  if ln > addTwiceFirst and ln <= addTwiceLast:
    inc addTwiceCMapLines
assert addTwiceCMapLines >= 2,
  "expected >= 2 distinct addTwice lines in .c.map (line-by-line macro stepping), got " &
  $addTwiceCMapLines & " (mappedExpandedLines=" & $mappedExpandedLines &
  ", addTwice=" & $addTwiceFirst & ".." & $addTwiceLast & ")"

var innerCMapLines = 0
for ln in mappedExpandedLines:
  if ln > innerFirst and ln <= innerLast:
    inc innerCMapLines
assert innerCMapLines >= 2,
  "expected >= 2 distinct innerAdd lines in .c.map, got " & $innerCMapLines

# 2. Verify empty expanded.nim + Schema-2 JSON auto-creation when no user macros/templates expand
let emptyProg = workDir / "tplain.nim"
let emptyCache = workDir / "cache_empty"
let emptyExe = workDir / "tplain".addFileExt(ExeExt)
writeFile(emptyProg, """import std/syncio
let x = 40 + 2
echo x
""")
let emptyCmd = quoteShell(nimonyExe) & " c -g --sourcemap:on --silentMake --nimcache:" &
               quoteShell(emptyCache) & " -o:" & quoteShell(emptyExe) & " " & quoteShell(emptyProg)
let (eOut, eCode) = execCmdEx(emptyCmd)
assert eCode == 0, "empty sourcemap build failed:\n" & eOut
assert fileExists(emptyCache / "expanded.nim"), "expanded.nim should be auto-created even when empty"
var foundEmptySm = false
for path in walkDirRec(emptyCache):
  let fn = extractFilename(path)
  if fn.startsWith("macro_sourcemap_") and fn.endsWith(".json"):
    let j = parseJson(readFile(path))
    assert j["schema"].getInt == 2
    assert j["expansions"].kind == JArray and j["expansions"].len == 0
    foundEmptySm = true
assert foundEmptySm, "expected empty Schema-2 macro_sourcemap_*.json"
