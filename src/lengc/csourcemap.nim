## Source Map V3 (.c.map) generator for lengc's C/C++ backend.
##
## Emits standard Source Map V3 JSON alongside `#line`-free generated C files
## when `--sourcemap:on` is set:
##
##   {
##     "version": 3,
##     "file": "<basename of the .c>",
##     "sources": ["<abs path to .nim>", ...],
##     "sourcesContent": null,
##     "names": [],
##     "mappings": "<base64-VLQ mappings>"
##   }

import std / [tables]
import ".." / lib / nifcoreparse
import sourcemap_vlq

type
  V3SourceMap* = object
    file*: string
    sources*: seq[string]
    sourceIndex*: Table[string, int]
    mappings*: string
    # Running V3 delta state across the file (0-based):
    prevSourceIdx: int
    prevOrigLine: int
    prevOrigCol: int
    # Per-line V3 state (reset at each `;`):
    curLine: int
    prevGenCol: int
    hasSegOnLine: bool
    # Deduplication within the same generated line:
    lastLine: int
    lastFile: FileId
    lastOrigLine: int32
    lastOrigCol: int32

proc initV3SourceMap*(file: string): V3SourceMap =
  V3SourceMap(
    file: file,
    sources: @[],
    sourceIndex: initTable[string, int](),
    mappings: "",
    lastLine: -1
  )

proc getOrAddSource*(sm: var V3SourceMap; path: string): int =
  let existing = sm.sourceIndex.getOrDefault(path, -1)
  if existing >= 0:
    return existing
  result = sm.sources.len
  sm.sources.add path
  sm.sourceIndex[path] = result

proc recordSegment*(sm: var V3SourceMap; genLine, genCol: int;
                    file: FileId; filePath: string;
                    origLine, origCol: int32) =
  ## Record one mapping segment at 0-based generated position `(genLine, genCol)`
  ## pointing to 1-based `origLine` and 0-based `origCol` in `filePath`.
  if filePath.len == 0 or origLine <= 0:
    return
  if genLine < sm.curLine:
    return

  # Deduplicate consecutive segments on the same generated line that point to
  # the exact same Nim source position, while always emitting a fresh segment
  # on each new generated line so line-exact consumers see `own_segment = true`.
  if genLine == sm.lastLine and
     file == sm.lastFile and
     origLine == sm.lastOrigLine and
     origCol == sm.lastOrigCol:
    return

  # Keep generated columns strictly increasing within each line.
  if genLine == sm.curLine and sm.hasSegOnLine and genCol <= sm.prevGenCol:
    return

  while sm.curLine < genLine:
    sm.mappings.add ';'
    inc sm.curLine
    sm.prevGenCol = 0
    sm.hasSegOnLine = false

  if sm.hasSegOnLine:
    sm.mappings.add ','

  let srcIdx = sm.getOrAddSource(filePath)
  let origLine0 = int(origLine) - 1
  let origCol0 = if origCol >= 0: int(origCol) else: 0

  sm.mappings.add encodeSegment(
    genCol - sm.prevGenCol,
    srcIdx - sm.prevSourceIdx,
    origLine0 - sm.prevOrigLine,
    origCol0 - sm.prevOrigCol
  )

  sm.prevGenCol = genCol
  sm.prevSourceIdx = srcIdx
  sm.prevOrigLine = origLine0
  sm.prevOrigCol = origCol0
  sm.hasSegOnLine = true

  sm.lastLine = genLine
  sm.lastFile = file
  sm.lastOrigLine = origLine
  sm.lastOrigCol = origCol

func addJsonString(dest: var string; s: string) =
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

func serialize*(sm: V3SourceMap): string =
  result = "{\n"
  result.add "  \"version\": 3,\n"
  result.add "  \"file\": "
  result.addJsonString sm.file
  result.add ",\n"
  result.add "  \"sources\": ["
  if sm.sources.len > 0:
    result.add "\n"
    for i in 0 ..< sm.sources.len:
      result.add "    "
      result.addJsonString sm.sources[i]
      if i + 1 < sm.sources.len:
        result.add ","
      result.add "\n"
    result.add "  "
  result.add "],\n"
  result.add "  \"sourcesContent\": null,\n"
  result.add "  \"names\": [],\n"
  result.add "  \"mappings\": "
  result.addJsonString sm.mappings
  result.add "\n}\n"
