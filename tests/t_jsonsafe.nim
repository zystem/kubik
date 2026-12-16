import std/[json, strutils, math]
import unittest2
import kubik/jsonsafe

suite "jsonsafe":
  test "parseJsonText reads what parseJson reads":
    let j = parseJsonText("""{"a":[1,2.5,"x",true,null],"b":{"c":-3},"big":18446744073709551615}""")
    check j["a"][0].getInt == 1 and j["a"][1].getFloat == 2.5 and j["a"][2].getStr == "x"
    check j["a"][3].getBool and j["a"][4].kind == JNull and j["b"]["c"].getInt == -3
    check j["big"].kind == JFloat           # above int64: a float, never a wrap

  test "a number of many digits is a number, not undefined behaviour":
    let j = parseJsonText("[" & '9'.repeat(40) & "," & '7'.repeat(25) & ".5]")
    check j.len == 2 and j[0].getFloat > 1e39
    expect JsonParsingError: discard parseJsonText("[1e400]")     # not finite: refused

  test "text that is not JSON raises JsonParsingError":
    for t in ["", "{", "[1,]", "nul", "{\"a\":1} x"]:
      expect JsonParsingError: discard parseJsonText(t)

  test "nesting deeper than the limit raises, not a stack overflow":
    expect JsonParsingError: discard parseJsonText('['.repeat(100000) & ']'.repeat(100000))

  test "parseDecimal":
    var v: float
    check parseDecimal("12.5", v) == 4 and v == 12.5
    check parseDecimal("-3e2x", v) == 4 and v == -300.0
    check parseDecimal("7e", v) == 1 and v == 7.0           # the "e" has no digits: not a part of it
    check parseDecimal("250m", v, 0) == 3 and v == 250.0
    for t in ["", "NaN", "inf", "+Inf", ".", "-", "e5", "0x10", "1e999"]:
      check parseDecimal(t, v) == 0 or t == "0x10"
    check parseDecimal("0x10", v) == 1 and v == 0.0          # only "0"
    check parseDecimal('9'.repeat(30) & "1", v) > 0 and v > 1e30
    check parseDecimal('9'.repeat(500), v) == 0              # too long to be a number

  test "kindOf and elemsOf accept nil":
    let n: JsonNode = nil
    check kindOf(n) == JNull
    var c = 0
    for e in elemsOf(n): inc c
    for e in elemsOf(parseJson("{}")): inc c
    check c == 0

  test "at walks a path and gives nil when a step is not an object":
    let j = parseJson("""{"a": {"b": "x"}, "n": 5}""")
    check at(j, "a", "b").getStr == "x"
    check at(j, "a", "z").isNil
    check at(j, "n", "b").isNil
    check at(nil, "a").isNil
    check at(j).getStr == ""

  test "clampInt64 and clampInt do not overflow":
    check clampInt64(1.7e22) == high(int64)
    check clampInt64(-1.7e22) == low(int64)
    check clampInt64(Nan) == 0
    check clampInt64(12.9) == 12
    check clampInt(-3.5) == -3
