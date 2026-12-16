## Reading JSON and numbers that come from a server we do not control.
##
## * `parseJsonText` reads JSON with yyjson and builds the `JsonNode` tree from it.
##   Nim's own `parseJson` reads a number with `parseFloat`, whose loop overflows a
##   signed integer on 19 or more digits (undefined behaviour in C; found by the
##   fuzz targets, 2026-12-16, Nim 2.4.0). yyjson has no such fault and is the
##   parser kubeclient already uses.
## * `parseDecimal` is `parseutils.parseFloat` for text that is a plain decimal
##   number, converted by the C library's `strtod`.
## * `kindOf` and `elemsOf`: `n{"key"}` is `nil` when the key is missing, and
##   `nil.kind`, `nil.len` or a `for` over `nil` reads through a null pointer.

import std/[json, math]
from yyjson import nil     # qualified only: its `float`, `bool`, `int64` would hide the system ones

const
  MaxDepth = 512          ## nesting of arrays and objects; deeper is an error
  MaxNumberChars = 400    ## a decimal number longer than this is not a number

proc clampInt64*(v: float): int64 =
  ## `int64(v)` is undefined behaviour for a value outside the range (a metric
  ## line can say 1.7e22) and for NaN; here those give the end of the range and 0.
  if v != v: 0'i64
  elif v >= 9.2e18: high(int64)
  elif v <= -9.2e18: low(int64)
  else: int64(v)

proc clampInt*(v: float): int = int(clampInt64(v))

proc kindOf*(n: JsonNode): JsonNodeKind =
  if n.isNil: JNull else: n.kind

proc at*(n: JsonNode, keys: varargs[string]): JsonNode =
  ## Like std `n{k1, k2}`: `nil` when a key is missing or a step is not an object.
  ## The std one leaks the node under ORC when it returns early (`result = n; return nil`).
  var cur = n
  for k in keys:
    if cur.isNil or cur.kind != JObject: return nil
    if not cur.hasKey(k): return nil
    cur = cur[k]
  cur

iterator elemsOf*(n: JsonNode): JsonNode =
  ## The elements of an array; nothing for `nil` or anything that is not an array.
  if not n.isNil and n.kind == JArray:
    for e in n.elems: yield e

proc toNode(v: yyjson.JsonVal, depth: int): JsonNode =
  if depth > MaxDepth:
    raise newException(JsonParsingError, "JSON is nested deeper than " & $MaxDepth)
  case yyjson.kind(v)
  of yyjson.jkBool: result = newJBool(yyjson.bool(v))
  of yyjson.jkNumber:
    if yyjson.isSInt(v): result = newJInt(yyjson.int64(v))
    elif yyjson.isUInt(v):
      let u = yyjson.uint64(v)
      result = (if u <= uint64(high(int64)): newJInt(int64(u)) else: newJFloat(float(u)))
    else: result = newJFloat(yyjson.float(v))
  of yyjson.jkString: result = newJString(yyjson.str(v))
  of yyjson.jkArray:
    result = newJArray()
    for e in yyjson.items(v): result.add toNode(e, depth + 1)
  of yyjson.jkObject:
    result = newJObject()
    for k, e in yyjson.pairs(v): result[$k] = toNode(e, depth + 1)
  else: result = newJNull()

proc parseJsonText*(text: string): JsonNode =
  ## Raises `JsonParsingError` (a `ValueError`) for text that is not JSON.
  var doc: yyjson.JsonDoc
  try: doc = yyjson.readJson(text)
  except yyjson.JsonError as e: raise newException(JsonParsingError, e.msg)
  defer: yyjson.close(doc)
  result = toNode(yyjson.root(doc), 0)

proc strtod(s: cstring, endp: pointer): cdouble {.importc: "strtod", header: "<stdlib.h>".}

proc parseDecimal*(s: string, v: var float, start = 0): int =
  ## Like `parseutils.parseFloat`: reads `[+-]digits[.digits][e[+-]digits]` from
  ## `start` and gives the number of characters used, 0 when there is no number or
  ## the value is not finite. "NaN", "inf", hexadecimal and "1_000" are not numbers.
  var i = start
  proc digits(): int =
    while i < s.len and s[i] in {'0' .. '9'}:
      inc i
      inc result
  if i < s.len and s[i] in {'+', '-'}: inc i
  var n = digits()
  if i < s.len and s[i] == '.':
    inc i
    n += digits()
  if n == 0: return 0
  if i < s.len and s[i] in {'e', 'E'}:
    let save = i
    inc i
    if i < s.len and s[i] in {'+', '-'}: inc i
    if digits() == 0: i = save
  if i - start > MaxNumberChars: return 0
  let x = strtod(cstring(s[start ..< i]), nil)
  if classify(x) in {fcNan, fcInf, fcNegInf}: return 0
  v = x
  i - start
