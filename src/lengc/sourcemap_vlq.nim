## Base64 VLQ encoder for Source Map V3.
##
## Produces standard Source Map V3 base64 VLQ byte sequences compatible with
## Chrome DevTools, Firefox, Nim's JS/C sourcemaps, and CodeTracer's
## `codetracer-native-backend/src/sourcemap.rs`.

const
  alphabet* = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  continuationBit* = 1 shl 5
  valueMask* = continuationBit - 1   # 0b11111 — bottom 5 bits per digit

func encodeVLQ*(n: int): string =
  ## Encode a signed integer as base64 VLQ.
  ##
  ## Layout of the first digit's 5 value bits:
  ##   bit 0: sign (1 = negative)
  ##   bits 1..4: low 4 magnitude bits
  ## Subsequent digits carry 5 magnitude bits each.
  ## The high bit (`continuationBit`) of every non-final digit is set.
  result = ""
  var value =
    if n < 0: ((-n) shl 1) or 1
    else: n shl 1
  while true:
    var digit = value and valueMask
    value = value shr 5
    if value > 0:
      digit = digit or continuationBit
    result.add alphabet[digit]
    if value == 0: break

func encodeSegment*(generatedCol, sourceIdx, originalLine, originalCol: int;
                    nameIdx: int = -1): string =
  ## Encode one Source Map V3 mapping segment.
  ##
  ## All five fields are RELATIVE to the previous segment's values
  ## (or to zero for the first segment in the file), except
  ## `generatedCol` which resets to zero at every `;` line boundary.
  ## Pass `nameIdx = -1` to omit the optional 5th VLQ.
  result = encodeVLQ(generatedCol)
  result.add encodeVLQ(sourceIdx)
  result.add encodeVLQ(originalLine)
  result.add encodeVLQ(originalCol)
  if nameIdx >= 0:
    result.add encodeVLQ(nameIdx)

when defined(nimSourcemapVlqTest):
  import std/assertions

  func decodeVLQ*(s: string): seq[int] =
    result = @[]
    var b64Table: array[128, int] = default(array[128, int])
    for i, c in alphabet:
      b64Table[c.ord] = i
    var
      shift = 0
      value = 0
    for c in s:
      let v = b64Table[c.ord]
      value += (v and valueMask) shl shift
      if (v and continuationBit) != 0:
        shift += 5
        continue
      result.add((value shr 1) * (if (value and 1) != 0: -1 else: 1))
      shift = 0
      value = 0

  static:
    doAssert encodeVLQ(0) == "A"
    doAssert encodeVLQ(1) == "C"
    doAssert encodeVLQ(15) == "e"
    doAssert encodeVLQ(16).len == 2
    for n in [0, 1, -1, 15, 16, -16, 17, 100, -100, 1_000, -1_000,
              1_000_000, -1_000_000]:
      let encoded = encodeVLQ(n)
      let decoded = decodeVLQ(encoded)
      doAssert decoded.len == 1
      doAssert decoded[0] == n
    let seg = encodeSegment(10, 0, 5, 7)
    doAssert decodeVLQ(seg) == @[10, 0, 5, 7]
    let segNamed = encodeSegment(2, 1, -3, 4, 0)
    doAssert decodeVLQ(segNamed) == @[2, 1, -3, 4, 0]
