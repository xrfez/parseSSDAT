## The GGA text sentence of a `.dat` header record: finds the first well-formed
## sentence and reads its position, fix quality, satellite count, HDOP, altitude and
## geoid separation. It knows nothing of the file's blocks; `decode` calls it on the
## header text.

import std/strutils
import ./types

const Pow10 =
  [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15]

func decimal(t: string, a, b: int, signed: bool, v: var float64): bool =
  ## `t[a ..< b]` as a plain decimal number: digits, one point, a sign when
  ## `signed`, at most 15 digits. Exact: the quotient of two exactly held numbers.
  result = false
  var i = a
  var neg = false
  if signed and i < b and t[i] in {'-', '+'}:
    neg = t[i] == '-'
    inc i
  var mant = 0'i64
  var digits = 0
  var frac = 0
  var point = false
  var ok = true
  while i < b and ok:
    let c = t[i]
    if c in Digits:
      inc digits
      ok = digits <= 15
      if ok:
        mant = mant * 10 + int64(ord(c) - ord('0'))
        if point:
          inc frac
    elif c == '.' and not point:
      point = true
    else:
      ok = false
    inc i
  if ok and digits > 0:
    v = float64(mant) / Pow10[frac]
    if neg:
      v = -v
    result = true

func fieldAt(t: string, s0, stop, i: int, a, b: var int): bool =
  ## The range `a ..< b` of comma-separated field `i` of `t[s0 ..< stop]`.
  var idx = 0
  var j = s0
  a = s0
  result = false
  while j <= stop and not result:
    if j == stop or t[j] == ',':
      if idx == i:
        b = j
        result = true
      else:
        inc idx
        a = j + 1
    inc j

func degMin(t: string, a, b, degDigits, maxDeg: int, v: var float64): bool =
  ## `ddmm.mmmm` (or `dddmm.mmmm`) as unsigned decimal degrees.
  result = false
  if b - a >= degDigits + 2 and b - a <= 24 and t[a + degDigits] in Digits:
    var deg = 0
    var ok = true
    for i in a ..< a + degDigits:
      if t[i] in Digits:
        deg = deg * 10 + (ord(t[i]) - ord('0'))
      else:
        ok = false
    var minutes = 0.0
    if ok and decimal(t, a + degDigits, b, false, minutes) and minutes < 60 and
        deg <= maxDeg and (deg < maxDeg or minutes == 0):
      v = float64(deg) + minutes / 60
      result = true

func optDecimal(t: string, s0, stop, i: int, v: var float64): bool =
  ## Field `i` as a signed number; an empty or absent field is 0 and fine.
  var a, b: int
  v = 0
  result = not fieldAt(t, s0, stop, i, a, b) or a == b or decimal(t, a, b, true, v)

func optCount(t: string, s0, stop, i: int, v: var int): bool =
  var a, b: int
  v = 0
  result = true
  if fieldAt(t, s0, stop, i, a, b) and a < b:
    result = b - a <= 6 # the length first: a longer run of digits would overflow `v`
    if result:
      for j in a ..< b:
        if t[j] in Digits:
          v = v * 10 + (ord(t[j]) - ord('0'))
        else:
          result = false

func hemisphere(t: string, s0, stop, i: int, plus, minus: char): int =
  ## 1 for `plus`, -1 for `minus`, 0 when field `i` is neither.
  var a, b: int
  result = 0
  if fieldAt(t, s0, stop, i, a, b) and b - a == 1:
    if t[a] == plus:
      result = 1
    elif t[a] == minus:
      result = -1

func parseGga*(text: string): DatGga =
  ## The first well-formed GGA sentence in `text` (the GNSS text of the header
  ## record). A sentence that is missing, cut off or malformed gives `valid = false`;
  ## the sentence's own checksum is not checked. An empty altitude, geoid
  ## separation, satellite count or HDOP field reads as 0. Allocates nothing.
  result = DatGga()
  var at = text.find("GGA,")
  while at >= 0 and not result.valid:
    if at >= 3 and text[at - 3] == '$':
      let s0 = at + 4
      var stop = s0
      while stop < text.len and text[stop] notin {'*', '\r', '\n', '$'}:
        inc stop
      # fields: 0 time, 1 latitude, 2 N/S, 3 longitude, 4 E/W, 5 quality, 6 satellites,
      # 7 HDOP, 8 altitude, 9 unit, 10 geoid separation
      var g = DatGga()
      var lat, lon: float64
      var a, b, c, d: int
      let ns = hemisphere(text, s0, stop, 2, 'N', 'S')
      let ew = hemisphere(text, s0, stop, 4, 'E', 'W')
      if ns != 0 and ew != 0 and fieldAt(text, s0, stop, 5, a, b) and a < b and
          fieldAt(text, s0, stop, 1, c, d) and degMin(text, c, d, 2, 90, lat):
        var e, f: int
        if fieldAt(text, s0, stop, 3, e, f) and degMin(text, e, f, 3, 180, lon) and
            optCount(text, s0, stop, 5, g.fixQuality) and
            optCount(text, s0, stop, 6, g.satellites) and
            optDecimal(text, s0, stop, 7, g.hdop) and
            optDecimal(text, s0, stop, 8, g.altitudeM) and
            optDecimal(text, s0, stop, 10, g.geoidSeparationM):
          g.latitudeDeg = float64(ns) * lat
          g.longitudeDeg = float64(ew) * lon
          g.valid = true
          result = g
    at = text.find("GGA,", at + 1)
