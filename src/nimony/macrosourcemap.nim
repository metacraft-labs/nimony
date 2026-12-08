#       Nimony
# (c) Copyright 2024-2026 Andreas Rumpf
#
# See the file "license.txt", included in this
# distribution, for details about the copyright.

## Schema-2 macro/template sourcemap generation (`expanded.nim` +
## `macro_sourcemap_<mod>.json`) for CodeTracer when `--sourcemap:on` is set.

import std / [sets, os, strutils]
include ".." / lib / nifprelude
include ".." / lib / compat2
import ".." / lib / [vfs, comesfrom]
import nimony_model, nifconfig, langmodes, programs, semdata, semos, renderer

const
  DontExpandDebug = [
    "!=", ">=", ">", "<=", "<", "==", "+", "-", "*", "/",
    "in", "notin", "isnot", "[]", "[]=", "..", "..<", "..^", "^",
    "assert", "assertImpl", "sysAssert", "builtin", "echo", "debugEcho",
    "sizeof", "len", "ord", "isNil", "runnableExamples", "uncheckedBorrow",
    "dotdotImpl", "dotdotLessImpl", ">=%", "+!", "ones"
  ]

proc resolveSourcePath(p: string): string =
  if p.len == 0: return ""
  let rf = realFile(p)
  if rf.len == 0: return ""
  try:
    result = normalizedPath(absolutePath(rf))
  except:
    result = rf

proc isCoreStdlibFile(p: string): bool =
  let norm = resolveSourcePath(p).replace('\\', '/')
  if norm.endsWith("/lib/std/system.nim") or
     norm.endsWith("/lib/std/syncio.nim") or
     norm.endsWith("/lib/std/assertions.nim") or
     "/lib/std/system/" in norm:
    return true
  result = false

proc shouldRecordExpansion*(c: SemContext; name: string; defFile: string;
                            fromMacro: bool): bool =
  if not c.g.config.sourceMap: return false
  if IsSystem in c.moduleFlags: return false
  if c.g.config.nifcachePath.len == 0: return false
  if c.routine != nil and c.routine.kind in {TemplateY, MacroY}:
    return false
  if c.thisModulePath.len > 0 and isToolchainFile(c.thisModulePath):
    return false
  if not fromMacro:
    if name in DontExpandDebug:
      return false
    if defFile.len > 0 and isCoreStdlibFile(defFile):
      return false
  result = true

proc initMacroSourcemap*(c: var SemContext) =
  if c.macroSourcemap != nil: return
  let expandedPath = resolveSourcePath(c.g.config.nifcachePath / "expanded.nim")
  c.macroSourcemap = MacroSourcemapState(
    expandedFilename: expandedPath,
    expandedFileId: pool.filenames.getOrIncl(expandedPath),
    expansions: @[],
    locations: initOrderedTable[int, MacroExpansionLocInfo](),
    expressionLocations: initOrderedTable[(int, int), MacroExpansionLocInfo](),
    topLevelLines: initOrderedTable[int, (string, int)](),
    definitionLines: initTable[string, HashSet[int]]()
  )

proc computeDefLastLine*(decl: Cursor): int =
  result = 0
  if not decl.info.isValid: return
  let defFile = decl.info.file
  result = int(decl.info.line)
  var n = decl
  var togo = subtreeWidth(n)
  while togo > 0:
    if n.info.isValid and n.info.file == defFile:
      if int(n.info.line) > result:
        result = int(n.info.line)
    let w = tokenWidth(n)
    dec togo, w
    if togo > 0: inc n

proc reseedTree(dest: var TokenBuf; n: var Cursor; baseUid: int;
                nodePos: seq[RenderedNodePos]; expandedFileId: nifpools.FileId;
                fallbackInfo: NifLineInfo) =
  if not n.hasMore: return
  let idx = (toUniqueId(n) - baseUid) div sizeof(NifToken)
  var newInfo = fallbackInfo
  if idx >= 0 and idx < nodePos.len and nodePos[idx].line > 0:
    newInfo = NifLineInfo(file: expandedFileId,
                          line: nodePos[idx].line,
                          col: nodePos[idx].col)
  case n.kind
  of TagLit:
    dest.addParLe(n.cursorTagId, newInfo)
    n.into:
      while n.hasMore:
        reseedTree(dest, n, baseUid, nodePos, expandedFileId, newInfo)
      dest.addParRi(newInfo)
  of IntLit:    dest.addIntLit(intVal(n), newInfo); inc n
  of UIntLit:   dest.addUIntLit(uintVal(n), newInfo); inc n
  of FloatLit:  dest.addFloatLit(floatVal(n), newInfo); inc n
  of CharLit:   dest.addCharLit(charLit(n), newInfo); inc n
  of StrLit:    dest.addStrLit(strVal(n), newInfo); inc n
  of Symbol:    dest.addSymUse(n.symId, newInfo); inc n
  of SymbolDef: dest.addSymDef(n.symId, newInfo); inc n
  of Ident:     dest.addIdent(n.strId, newInfo); inc n
  of DotToken:  dest.addDotToken(newInfo); inc n
  else:
    dest.takeTree n

proc reseedMacroBuffer*(buf: var TokenBuf; nodePos: seq[RenderedNodePos];
                        expandedFileId: nifpools.FileId; fallbackInfo: NifLineInfo) =
  var res = createTokenBuf(buf.len + 16)
  var n = beginRead(buf)
  let baseUid = toUniqueId(n)
  while n.hasMore:
    reseedTree(res, n, baseUid, nodePos, expandedFileId, fallbackInfo)
  endRead(n)
  buf = ensureMove res

proc countExistingLines(content: string): int =
  if content.len == 0: return 0
  for ch in content:
    if ch == '\n': inc result
  if content[^1] != '\n':
    inc result

proc acquireExpandedLock(lockDir: string): bool =
  for _ in 0 ..< 400:
    if vfsTryLock(lockDir):
      return true
    sleep(5)
  result = false

proc recordMacroExpansion*(c: var SemContext; expandedBuf: var TokenBuf;
                           name: string; callInfo, defInfo: NifLineInfo;
                           fromMacro: bool; defLastLine: int = 0): bool =
  ## Render `expandedBuf` into `<nimcache>/expanded.nim`, record Schema-2
  ## expansion/location metadata on `c.macroSourcemap`, and re-seed every
  ## token in `expandedBuf` to its corresponding `expanded.nim:(line, col)`.
  if expandedBuf.len == 0: return false
  let rawDefFile = if defInfo.isValid: getFile(defInfo) else: ""
  if not shouldRecordExpansion(c, name, rawDefFile, fromMacro):
    return false

  initMacroSourcemap(c)
  let sm = c.macroSourcemap
  let expandedPath = sm.expandedFilename

  let siteFromExpanded = callInfo.isValid and callInfo.file == sm.expandedFileId
  let siteFile =
    if siteFromExpanded: expandedPath
    elif callInfo.isValid: resolveSourcePath(getFile(callInfo))
    else: ""
  let siteLine = if callInfo.isValid: int(callInfo.line) else: 0
  let siteCol = if callInfo.isValid and callInfo.col >= 0: int(callInfo.col) else: 0

  let defFile =
    if rawDefFile.len > 0: resolveSourcePath(rawDefFile)
    else: ""
  let defLine = if defInfo.isValid: int(defInfo.line) else: 0
  let defCol = if defInfo.isValid and defInfo.col >= 0: int(defInfo.col) else: 0

  var parentId = -1
  if siteFromExpanded and siteLine in sm.locations:
    parentId = sm.locations[siteLine].expansionId

  if defFile.len > 0 and defLine > 0:
    if defFile notin sm.definitionLines:
      sm.definitionLines[defFile] = initHashSet[int]()
    let lastDef = max(defLine, defLastLine)
    for ln in defLine .. lastDef:
      sm.definitionLines[defFile].incl ln

  let parentDir = splitFile(expandedPath).dir
  if parentDir.len > 0:
    try: createDir(parentDir)
    except: discard

  let lockDir = expandedPath & ".lock"
  let locked = acquireExpandedLock(lockDir)
  var rendered: MacroRenderResult
  try:
    var existing = ""
    if vfsExists(expandedPath):
      try: existing = vfsRead(expandedPath)
      except: existing = ""
    let existingLines = countExistingLines(existing)
    let startLine = existingLines + 1
    let header = "# " & name & " expansion"
    rendered = renderMacroSourcemap(expandedBuf, header, startLine)

    var updated = existing
    if updated.len > 0 and updated[^1] != '\n':
      updated.add '\n'
    updated.add rendered.source
    updated.add "\n\n"
    try:
      vfsWrite(expandedPath, updated)
    except:
      discard
  finally:
    if locked:
      vfsUnlock(lockDir)

  let expId = sm.expansions.len
  sm.expansions.add MacroExpansionRecord(
    id: expId,
    parentId: parentId,
    path: expandedPath,
    firstLine: rendered.firstLine,
    lastLine: rendered.lastLine,
    site: MacroPos(file: siteFile, line: siteLine, col: siteCol),
    definition: MacroPos(file: defFile, line: defLine, col: defCol),
    name: name,
    fromMacro: fromMacro
  )

  var firstBodyLine = -1
  var firstBodyCol = -1
  for loc in rendered.locations:
    if loc.line <= 0: continue
    if firstBodyLine < 0 and loc.line > rendered.firstLine:
      firstBodyLine = loc.line
      firstBodyCol = max(0, loc.col)
    if loc.line notin sm.locations:
      sm.locations[loc.line] = MacroExpansionLocInfo(
        siteFile: siteFile,
        siteLine: siteLine,
        siteCol: siteCol,
        expansionId: expId,
        entryExpandedLine: -1,
        entryExpandedCol: -1
      )
    let exprKey = (loc.line, max(0, loc.col))
    if exprKey notin sm.expressionLocations:
      sm.expressionLocations[exprKey] = MacroExpansionLocInfo(
        siteFile: siteFile,
        siteLine: siteLine,
        siteCol: siteCol,
        expansionId: expId,
        entryExpandedLine: -1,
        entryExpandedCol: -1
      )
    if not siteFromExpanded and loc.origInfo.isValid and
        loc.origInfo.file != sm.expandedFileId:
      let origPath = resolveSourcePath(getFile(loc.origInfo))
      let origLine = int(loc.origInfo.line)
      if origPath.len > 0 and origLine > 0:
        let isFromDef = origPath in sm.definitionLines and
          origLine in sm.definitionLines[origPath]
        if not isFromDef and loc.line notin sm.topLevelLines:
          sm.topLevelLines[loc.line] = (origPath, origLine)

  if firstBodyLine < 0:
    firstBodyLine =
      if rendered.lastLine > rendered.firstLine: rendered.firstLine + 1
      else: rendered.firstLine
    firstBodyCol = 0
    if firstBodyLine notin sm.locations:
      sm.locations[firstBodyLine] = MacroExpansionLocInfo(
        siteFile: siteFile,
        siteLine: siteLine,
        siteCol: siteCol,
        expansionId: expId,
        entryExpandedLine: -1,
        entryExpandedCol: -1
      )

  # Chain nested expansion entry point onto the parent expansion layer.
  if siteFromExpanded and firstBodyLine > 0:
    if siteLine in sm.locations and sm.locations[siteLine].entryExpandedLine == -1:
      sm.locations[siteLine].entryExpandedLine = firstBodyLine
      sm.locations[siteLine].entryExpandedCol = firstBodyCol
    let parentKey = (siteLine, siteCol)
    if parentKey in sm.expressionLocations and
        sm.expressionLocations[parentKey].entryExpandedLine == -1:
      sm.expressionLocations[parentKey].entryExpandedLine = firstBodyLine
      sm.expressionLocations[parentKey].entryExpandedCol = firstBodyCol

  let fallbackInfo = NifLineInfo(
    file: sm.expandedFileId,
    line: int32(firstBodyLine),
    col: int32(max(0, firstBodyCol))
  )
  reseedMacroBuffer(expandedBuf, rendered.nodePos, sm.expandedFileId, fallbackInfo)
  result = true

func addJsonStr(dest: var string; s: string) =
  const Hex = "0123456789abcdef"
  dest.add '"'
  for ch in s:
    case ch
    of '"': dest.add "\\\""
    of '\\': dest.add "\\\\"
    of '\b': dest.add "\\b"
    of '\f': dest.add "\\f"
    of '\n': dest.add "\\n"
    of '\r': dest.add "\\r"
    of '\t': dest.add "\\t"
    of '\0'..'\7', '\11', '\14'..'\31':
      let b = ord(ch)
      dest.add "\\u00"
      dest.add Hex[(b shr 4) and 0xF]
      dest.add Hex[b and 0xF]
    else:
      dest.add ch
  dest.add '"'

func addPosObj(dest: var string; p: MacroPos) =
  dest.add "{\"file\":"
  dest.addJsonStr p.file
  dest.add ",\"line\":"
  dest.add $p.line
  dest.add ",\"col\":"
  dest.add $p.col
  dest.add "}"

func addLocInfoObj(dest: var string; ei: MacroExpansionLocInfo) =
  dest.add "{\"siteFile\":"
  dest.addJsonStr ei.siteFile
  dest.add ",\"siteLine\":"
  dest.add $ei.siteLine
  dest.add ",\"siteCol\":"
  dest.add $ei.siteCol
  dest.add ",\"expansionId\":"
  dest.add $ei.expansionId
  dest.add ",\"entryExpandedLine\":"
  dest.add $ei.entryExpandedLine
  dest.add ",\"entryExpandedCol\":"
  dest.add $ei.entryExpandedCol
  dest.add "}"

proc writeMacroSourcemap*(c: var SemContext; modulePath: string) =
  ## Emit `<nimcache>/macro_sourcemap_<mod>.json` (Schema 2) and ensure
  ## `<nimcache>/expanded.nim` exists on disk even if no expansions occurred.
  if not c.g.config.sourceMap: return
  if IsSystem in c.moduleFlags: return
  if c.g.config.nifcachePath.len == 0: return
  let modPath = if modulePath.len > 0: modulePath else: c.thisModulePath
  if modPath.len > 0 and isToolchainFile(modPath):
    return

  initMacroSourcemap(c)
  let sm = c.macroSourcemap

  # Auto-create `expanded.nim` even when empty so downstream consumers always
  # find the referenced `expandedFilename`.
  let expandedPath = sm.expandedFilename
  let parentDir = splitFile(expandedPath).dir
  if parentDir.len > 0:
    try: createDir(parentDir)
    except: discard
  if not vfsExists(expandedPath):
    let lockDir = expandedPath & ".lock"
    let locked = acquireExpandedLock(lockDir)
    try:
      if not vfsExists(expandedPath):
        try: vfsWrite(expandedPath, "")
        except: discard
    finally:
      if locked:
        vfsUnlock(lockDir)

  # Build `expandedEntries`: original path -> original line -> deepest expanded line.
  var expandedEntries = initOrderedTable[string, OrderedTable[int, int]]()
  for line, ei in sm.locations:
    var entryLine = line
    var cur = ei
    var guard = 0
    while cur.entryExpandedLine > 0 and guard < 64:
      inc guard
      if cur.entryExpandedLine in sm.locations:
        entryLine = cur.entryExpandedLine
        cur = sm.locations[entryLine]
      else:
        entryLine = cur.entryExpandedLine
        break
    if ei.siteFile.len > 0 and ei.siteLine > 0:
      if ei.siteFile != expandedPath or ei.siteLine != entryLine:
        if ei.siteFile notin expandedEntries:
          expandedEntries[ei.siteFile] = initOrderedTable[int, int]()
        if ei.siteLine notin expandedEntries[ei.siteFile]:
          expandedEntries[ei.siteFile][ei.siteLine] = entryLine

  for expLine, orig in sm.topLevelLines:
    let origFile = orig[0]
    let origLine = orig[1]
    if origFile.len > 0 and origLine > 0:
      if origFile notin expandedEntries:
        expandedEntries[origFile] = initOrderedTable[int, int]()
      if origLine notin expandedEntries[origFile]:
        expandedEntries[origFile][origLine] = expLine

  # Serialize exact CodeTracer Schema-2 JSON.
  var j = "{\n"
  j.add "  \"schema\": 2,\n"

  # expansions[]
  j.add "  \"expansions\": ["
  if sm.expansions.len > 0:
    j.add "\n"
    for i, e in sm.expansions:
      j.add "    {\"id\":"
      j.add $e.id
      j.add ",\"parentId\":"
      j.add $e.parentId
      j.add ",\"path\":"
      j.addJsonStr e.path
      j.add ",\"firstLine\":"
      j.add $e.firstLine
      j.add ",\"lastLine\":"
      j.add $e.lastLine
      j.add ",\"site\":"
      j.addPosObj e.site
      j.add ",\"definition\":"
      j.addPosObj e.definition
      j.add ",\"name\":"
      j.addJsonStr e.name
      j.add ",\"fromMacro\":"
      j.add(if e.fromMacro: "true" else: "false")
      j.add "}"
      if i + 1 < sm.expansions.len: j.add ","
      j.add "\n"
    j.add "  "
  j.add "],\n"

  # locations{}
  j.add "  \"locations\": {"
  if sm.locations.len > 0:
    j.add "\n"
    var idx = 0
    for line, ei in sm.locations:
      j.add "    "
      j.addJsonStr $line
      j.add ": "
      j.addLocInfoObj ei
      inc idx
      if idx < sm.locations.len: j.add ","
      j.add "\n"
    j.add "  "
  j.add "},\n"

  # expressionLocations{}
  j.add "  \"expressionLocations\": {"
  if sm.expressionLocations.len > 0:
    j.add "\n"
    var idx = 0
    for key, ei in sm.expressionLocations:
      j.add "    "
      j.addJsonStr($key[0] & ":" & $key[1])
      j.add ": "
      j.addLocInfoObj ei
      inc idx
      if idx < sm.expressionLocations.len: j.add ","
      j.add "\n"
    j.add "  "
  j.add "},\n"

  # expandedEntries{}
  j.add "  \"expandedEntries\": {"
  if expandedEntries.len > 0:
    j.add "\n"
    var fIdx = 0
    for srcPath, lineMap in expandedEntries:
      j.add "    "
      j.addJsonStr srcPath
      j.add ": {"
      var lIdx = 0
      for origLine, expLine in lineMap:
        j.addJsonStr $origLine
        j.add ":"
        j.add $expLine
        inc lIdx
        if lIdx < lineMap.len: j.add ","
      j.add "}"
      inc fIdx
      if fIdx < expandedEntries.len: j.add ","
      j.add "\n"
    j.add "  "
  j.add "},\n"

  # expandedFilename
  j.add "  \"expandedFilename\": "
  j.addJsonStr expandedPath
  j.add ",\n"

  # topLevelLines{}
  j.add "  \"topLevelLines\": {"
  if sm.topLevelLines.len > 0:
    j.add "\n"
    var idx = 0
    for expLine, orig in sm.topLevelLines:
      j.add "    "
      j.addJsonStr $expLine
      j.add ": ["
      j.addJsonStr orig[0]
      j.add ","
      j.add $orig[1]
      j.add "]"
      inc idx
      if idx < sm.topLevelLines.len: j.add ","
      j.add "\n"
    j.add "  "
  j.add "}\n"
  j.add "}\n"

  let outJson = c.g.config.nifcachePath / ("macro_sourcemap_" & c.thisModuleSuffix & ".json")
  try:
    vfsWrite(outJson, j)
  except:
    discard
