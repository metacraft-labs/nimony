import std / [assertions, json, os, osproc, strutils]

proc arg(name: string): string =
  let prefix = "--" & name & ":"
  for p in commandLineParams():
    if p.startsWith(prefix): return p[prefix.len .. ^1]
  result = ""

let binDir = if arg("bindir").len > 0: arg("bindir") else: getCurrentDir() / "bin"
let nimonyExe = binDir / "nimony".addFileExt(ExeExt)
let workDir = (if arg("cachedir").len > 0: arg("cachedir") else: "nimcache") / "plugindebug_test"
removeDir(workDir)
createDir(workDir)

let cacheDir = workDir / "cache"
let manifestPath = workDir / "manifest.json"
let exeOut = workDir / "thello".addFileExt(ExeExt)
let macroTest = getCurrentDir() / "tests" / "nimony" / "macros" / "thello.nim"

let cmd = quoteShell(nimonyExe) & " c --pluginDebug --pluginManifest:" &
          quoteShell(manifestPath) & " --silentMake --nimcache:" &
          quoteShell(cacheDir) & " -o:" & quoteShell(exeOut) & " " &
          quoteShell(macroTest)
let (buildOut, buildCode) = execCmdEx(cmd)
assert buildCode == 0, "nimony build failed:\n" & buildOut

let (runOut, runCode) = execCmdEx(quoteShell(exeOut))
assert runCode == 0 and "hello from macro!" in runOut and "12" in runOut,
  "unexpected output: " & runOut

assert fileExists(manifestPath), "manifest not created: " & manifestPath
let entries = parseJson(readFile(manifestPath))
assert entries.kind == JArray

var seenHello = false
var seenPair = false
for e in entries:
  if e["kind"].getStr != "macro": continue
  let name = e["name"].getStr
  let exePath = e["exePath"].getStr
  let inputNif = e["inputNif"].getStr
  let outputNif = e["outputNif"].getStr
  assert fileExists(exePath), "missing macro exe: " & exePath
  assert fileExists(inputNif), "missing inputNif: " & inputNif
  assert fileExists(outputNif), "missing outputNif: " & outputNif
  assert e["siteFile"].getStr.endsWith("thello.nim")
  assert e["defFile"].getStr.endsWith("thello.nim")
  assert e["siteLine"].getInt > 0
  assert e["siteCol"].getInt > 0
  assert e["defLine"].getInt > 0

  # Re-running `<exePath> <inputNif> <outTmp>` must reproduce the exact expansion.
  let outTmp = workDir / ("repro_" & name & ".out.nif")
  let (reproOut, reproCode) = execCmdEx(
    quoteShell(exePath) & " " & quoteShell(inputNif) & " " & quoteShell(outTmp))
  assert reproCode == 0, "macro repro failed: " & reproOut
  assert readFile(outTmp) == readFile(outputNif), "macro repro output differed for " & name
  if name == "hello":
    assert e["siteLine"].getInt == 9 and e["defLine"].getInt == 6
    seenHello = true
  elif name == "pair":
    assert e["siteLine"].getInt == 15 and e["defLine"].getInt == 12
    seenPair = true

assert seenHello and seenPair, "expected both hello and pair macro entries in manifest"

# Verify `--sourcemap:on` emitted `.c.map` files inside the macro host cache.
var foundCMap = false
for path in walkDirRec(cacheDir):
  if path.endsWith(".c.map"):
    foundCMap = true
    break
assert foundCMap, "expected .c.map files inside macro host cache"
