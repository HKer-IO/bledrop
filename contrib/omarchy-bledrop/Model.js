.pragma library

// Drop markup and controls from bledropd status fields before any Text sees them.
function field(value, maxLen) {
  var s = String(value || "")
  var out = ""
  for (var i = 0; i < s.length && out.length < maxLen; i++) {
    var c = s.charCodeAt(i)
    if (c < 32 || c === 127) continue
    var ch = s.charAt(i)
    if (ch === "<" || ch === ">" || ch === "&") continue
    out += ch
  }
  return out
}

// bledropd status keys that hold true/false under the same name as the status field.
var FLAGS = ["receive", "login", "locked", "session", "paused", "advertising", "running", "missing"]

function parseStatus(text) {
  var out = {
    name: "",
    key: "",
    receive: false,
    login: false,
    locked: false,
    session: false,
    canPrompt: false,
    paused: false,
    advertising: false,
    running: false,
    missing: false,
    transfers: [],
    // A desk send that pairs to send a secret waits for the code this receiver shows.
    codeWanted: "",
    codeAgain: false,
    raw: String(text || "")
  }
  var lines = out.raw.split(/\r?\n/)
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i]
    var eq = line.indexOf("=")
    if (eq <= 0) continue
    var k = line.slice(0, eq).trim()
    var v = line.slice(eq + 1).trim()
    if (k === "name") out.name = field(v, 64)
    else if (k === "key") out.key = field(v, 16)
    else if (k === "can_prompt") out.canPrompt = v === "true"
    else if (k === "code_wanted") out.codeWanted = field(v, 64)
    else if (k === "code_again") out.codeAgain = v === "true"
    else if (FLAGS.indexOf(k) >= 0) out[k] = v === "true"
    else if (k === "xfer") {
      var row = parseXfer(v)
      if (row) out.transfers.push(row)
    }
  }
  // Live `bledropd status` always prints key=…; treat that as running.
  if (out.key.length > 0) out.running = true
  return out
}

// The mark the phone and Mac apps wear: a dot with arcs leaving it. Struck through when
// Receive is off. The widget dims it while nothing is advertising.
var MARK = "\u{F046B}"
var MARK_OFF = "\u{F0F21}"

function barLabel(status) {
  if (status && status.running && !status.advertising && !status.receive) return MARK_OFF
  return MARK
}

// The first gate that keeps bledropd from advertising, in the daemon's order.
function tone(status) {
  if (!status || !status.running) return status && status.missing ? "missing" : "down"
  if (status.advertising) return "advertising"
  if (!status.receive) return "off"
  if (status.paused) return "paused"
  if (status.locked) return "locked"
  if (!status.session) return "away"
  if (!status.canPrompt) return "noPrompt"
  return "idle"
}

function amount(text) {
  var n = Number(text)
  return isFinite(n) && n >= 0 ? n : 0
}

// xfer=<id>|<phase>|<done>|<total>|<from>|<kind>|<count>|<label>
function parseXfer(value) {
  var parts = String(value || "").split("|")
  if (parts.length < 8) return null
  var kind = parts[5] === "secret" || parts[5] === "files" ? parts[5] : ""
  return {
    id: field(parts[0], 16),
    phase: parts[1] === "fetching" ? "fetching" : "receiving",
    done: amount(parts[2]),
    total: amount(parts[3]),
    from: field(parts[4], 40),
    kind: kind,
    count: amount(parts[6]),
    label: field(parts[7], 80)
  }
}

function transferTitle(strings, row) {
  if (!row) return ""
  if (row.kind === "secret") return strings.t("transfer.secret")
  if (row.kind === "files" && row.count > 1) return strings.t("transfer.files").arg(row.count)
  if (row.label) return row.label
  return strings.t("transfer.unknown")
}

function transferFraction(row) {
  if (!row || !row.total) return 0
  var fraction = row.done / row.total
  if (fraction < 0) return 0
  if (fraction > 1) return 1
  return fraction
}

function formatBytes(n) {
  n = Math.max(0, Number(n) || 0)
  var units = ["B", "KB", "MB", "GB"]
  var i = 0
  var value = n
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024
    i++
  }
  var text = i === 0 ? String(Math.round(value)) : String(Math.round(value * 10) / 10)
  return text + " " + units[i]
}

function transferLine(strings, status) {
  var list = status && status.transfers ? status.transfers : []
  if (!list.length) return ""
  if (list.length === 1) {
    var row = list[0]
    return transferTitle(strings, row) + " " + Math.round(transferFraction(row) * 100) + "%"
  }
  return strings.t("transfer.count").arg(list.length)
}

// What the code field may hand to `bledropd code`: digits and spaces, with 6 digits.
function codeReady(text) {
  var s = String(text || "")
  return /^[0-9 ]+$/.test(s) && s.replace(/ /g, "").length === 6
}

function summary(strings, status) {
  return strings.t("state." + tone(status))
}

function identity(strings, status) {
  if (!status || !status.key) return ""
  if (!status.name) return status.key
  return strings.t("identity").arg(status.name).arg(status.key)
}

function tooltip(strings, status) {
  return [identity(strings, status), summary(strings, status), transferLine(strings, status)]
    .filter(function (part) { return part.length > 0 })
    .join(" · ")
}
