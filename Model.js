// Colour maths for the Hue picker's view. Hue is 0..360, everything else 0..1.

function clamp(v, lo, hi) { return Math.max(lo, Math.min(hi, v)) }

function hslToRgb(h, s, l) {
  h = ((h % 360) + 360) % 360
  var c = (1 - Math.abs(2 * l - 1)) * s
  var hp = h / 60
  var x = c * (1 - Math.abs(hp % 2 - 1))
  var r = 0, g = 0, b = 0
  if (hp < 1) { r = c; g = x }
  else if (hp < 2) { r = x; g = c }
  else if (hp < 3) { g = c; b = x }
  else if (hp < 4) { g = x; b = c }
  else if (hp < 5) { r = x; b = c }
  else { r = c; b = x }
  var m = l - c / 2
  return { r: r + m, g: g + m, b: b + m }
}

function rgbToHsl(r, g, b) {
  var max = Math.max(r, g, b), min = Math.min(r, g, b)
  var l = (max + min) / 2
  var d = max - min
  if (d < 1e-6) return { h: 0, s: 0, l: l }
  var s = d / (1 - Math.abs(2 * l - 1))
  var h
  if (max === r) h = ((g - b) / d) % 6
  else if (max === g) h = (b - r) / d + 2
  else h = (r - g) / d + 4
  h *= 60
  if (h < 0) h += 360
  return { h: h, s: clamp(s, 0, 1), l: clamp(l, 0, 1) }
}

function hex2(v) {
  var n = clamp(Math.round(v * 255), 0, 255)
  return (n < 16 ? "0" : "") + n.toString(16)
}

function toHex(rgb) { return "#" + hex2(rgb.r) + hex2(rgb.g) + hex2(rgb.b) }
