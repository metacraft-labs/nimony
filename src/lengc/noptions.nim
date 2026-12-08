import std/[tables, syncio] # syncio: `quit` is not in Nimony's `system`

type
  Backend* = enum
    backendInvalid = "" # for parseEnum
    backendC = "c"
    backendCpp = "cpp"

  Option* = enum
    optLineDir
    optSourceMap

  OptimizeLevel* = enum
    None, Speed, Size

  SystemCC* = enum
    ccNone, ccGcc, ccCLang

  Action* = enum
    atNone, atC, atCpp, atNative, atLLVM

  AppType* = enum
    appConsole = "console"   # executable with console
    appGui = "gui"           # executable with GUI (no console on Windows)
    appLib = "lib"           # dynamic library (dll/so/dylib)
    appStaticLib = "staticlib" # static library (.a/.lib)

  ConfigRef* {.acyclic.} = ref object ## every global configuration
    cCompiler*: SystemCC
    backend*: Backend
    options*: set[Option]
    optimizeLevel*: OptimizeLevel
    nifcacheDir*: string
    outputFile*: string
    appType*: AppType
    mm*: string

  State* = object
    config*: ConfigRef
    bits*: int
    facts*: seq[string]   ## platform facts (`--os`/`--cpu`/`--plat`) for
                          ## Leng's `(defined "a" ...)`

  ActionTable* = OrderedTable[Action, seq[string]]

func initActionTable*(): ActionTable {.inline.} =
  result = initOrderedTable[Action, seq[string]]()

template getoptimizeLevelFlag*(config: ConfigRef): string =
  case config.optimizeLevel
  of Speed:
    "-O3"
  of Size:
    "-Os"
  of None:
    ""

template getCompilerConfig*(config: ConfigRef): (string, string) =
  case config.cCompiler
  of ccGcc:
    ("gcc", "g++")
  of ccCLang:
    ("clang", "clang++")
  else:
    quit "unreachable"

const ExtAction*: array[Action, string] = ["", ".c", ".cpp", ".S", ".ll"]

func sanitizeJsonStr(s: string): string =
  result = ""
  for ch in s:
    case ch
    of '"', '\\':
      result.add '\\'
      result.add ch
    of '\0'..'\31':
      discard
    else:
      result.add ch

func nimRuntimePayload*(mm: string): string =
  ## Magic-prefixed NUL-terminated JSON metadata embedded once per binary in
  ## `.note.nim.runtime` (ELF) / `__TEXT,__nim_runtime` (Mach-O) / `.nimrt` (PE).
  let mmVal = if mm.len > 0: sanitizeJsonStr(mm) else: "atomicarc"
  result = "NIMRT\0{\"runtime\":\"nimony\",\"abi\":1,\"mm\":\"" & mmVal &
    "\",\"string\":\"sso16\",\"seq\":\"direct\",\"ref\":\"header\",\"mangling\":\"lengc\"}\0"

func nimRuntimeProducer*(mm: string): string =
  ## DWARF DW_AT_producer string emitted by lengc's LLVM backend.
  if mm.len > 0:
    "Nimony (lengc) mm=" & sanitizeJsonStr(mm)
  else:
    "Nimony (lengc)"


