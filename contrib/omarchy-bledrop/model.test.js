// Regression: bledropd status text is untrusted. Markup must not survive parseStatus.
const fs = require("fs")
const path = require("path")
const assert = require("assert")
const src = fs.readFileSync(path.join(__dirname, "Model.js"), "utf8").replace(".pragma library", "")
eval(src)

const nasty = 'name=<img src="https://example.invalid/tracker">\nkey=68f53e51&<b>\nrunning=true\nadvertising=true\n'
const parsed = parseStatus(nasty)
if (parsed.name.includes("<") || parsed.name.includes(">") || parsed.name.includes("&")) {
  console.error("name leaked markup", parsed.name)
  process.exit(1)
}
if (parsed.key !== "68f53e51b") {
  console.error("key", parsed.key)
  process.exit(1)
}
if (barLabel(parsed) !== "\u{F046B}") {
  console.error("label", barLabel(parsed))
  process.exit(1)
}
const off = parseStatus("key=68f53e51\nreceive=false\nadvertising=false\n")
if (barLabel(off) !== "\u{F0F21}" || tone(off) !== "off") {
  console.error("off", barLabel(off), tone(off))
  process.exit(1)
}
const down = parseStatus("running=false\n")
if (barLabel(down) !== "\u{F046B}" || tone(down) !== "down") {
  console.error("down", down, tone(down))
  process.exit(1)
}
const long = parseStatus("name=" + "a".repeat(80) + "\nkey=68f53e51\n")
if (long.name.length !== 64) {
  console.error("len", long.name.length)
  process.exit(1)
}
const xfer = parseStatus(
  "name=akyl\nkey=68f53e51\nrunning=true\n" +
  "xfer=1|receiving|1536|4096|Pixel&<b>|files|1|shot<a>.jpg\n" +
  "xfer=2|fetching|10|100|Other|secret|0|\n" +
  "xfer=short\n"
)
if (xfer.transfers.length !== 2) {
  console.error("xfer count", xfer.transfers)
  process.exit(1)
}
if (xfer.transfers[0].label !== "shota.jpg" || xfer.transfers[0].from !== "Pixelb") {
  console.error("xfer markup", xfer.transfers[0])
  process.exit(1)
}
if (xfer.transfers[0].done !== 1536 || xfer.transfers[0].total !== 4096 || xfer.transfers[0].count !== 1) {
  console.error("xfer bytes", xfer.transfers[0])
  process.exit(1)
}
if (formatBytes(1536) !== "1.5 KB" || transferFraction(xfer.transfers[1]) !== 0.1) {
  console.error("xfer format", formatBytes(1536), transferFraction(xfer.transfers[1]))
  process.exit(1)
}
const strings = { t: function (key) { return key } }
if (transferTitle(strings, xfer.transfers[0]) !== "shota.jpg") {
  console.error("file title", transferTitle(strings, xfer.transfers[0]))
  process.exit(1)
}
if (transferTitle(strings, xfer.transfers[1]) !== "transfer.secret") {
  console.error("secret title")
  process.exit(1)
}
const counted = {
  t: function (key) { return { arg: function (n) { return key + " " + n } } }
}
if (transferLine(counted, xfer) !== "transfer.count 2") {
  console.error("line", transferLine(counted, xfer))
  process.exit(1)
}
const many = { kind: "files", count: 3, label: "", done: 1, total: 2 }
if (transferTitle(counted, many) !== "transfer.files 3") {
  console.error("files title", transferTitle(counted, many))
  process.exit(1)
}

// QML's String.arg: fill the lowest-numbered %N.
String.prototype.arg = function (value) {
  const marks = this.match(/%\d+/g) || []
  const lowest = marks.map(m => Number(m.slice(1))).sort((a, b) => a - b)[0]
  return lowest === undefined ? String(this) : this.split("%" + lowest).join(String(value))
}
const en = JSON.parse(fs.readFileSync(path.join(__dirname, "i18n", "en.json"), "utf8"))

// A catalog that lacks a key, or drops %1, shows the user a hole where a value belongs.
const marks = (text) => (String(text).match(/%\d/g) || []).sort().join()
for (const file of fs.readdirSync(path.join(__dirname, "i18n"))) {
  const catalog = JSON.parse(fs.readFileSync(path.join(__dirname, "i18n", file), "utf8"))
  assert.deepStrictEqual(Object.keys(catalog).sort(), Object.keys(en).sort(), file + ": keys differ from en.json")
  for (const key of Object.keys(en)) {
    assert.ok(String(catalog[key]).trim(), file + " " + key + ": empty")
    assert.strictEqual(marks(catalog[key]), marks(en[key]), file + " " + key + ": placeholders differ")
  }
}
const english = { t: function (key) { return en[key] } }
const live = "name=akyl\nkey=68f53e51\nreceive=true\nlogin=false\nlocked=false\nsession=true\ncan_prompt=true\n"
const cases = [
  ["paused=false\nadvertising=true\n", "advertising", "akyl · 68f53e51 · " + en["state.advertising"]],
  ["paused=true\nadvertising=false\n", "paused", "akyl · 68f53e51 · " + en["state.paused"]],
]
for (const [tail, want, tip] of cases) {
  const s = parseStatus(live + tail)
  if (tone(s) !== want || tooltip(english, s) !== tip) {
    console.error("live", want, tone(s), tooltip(english, s))
    process.exit(1)
  }
}
const reasons = [
  ["receive=false\npaused=true\n", "off", en["state.off"]],
  ["locked=true\nsession=false\ncan_prompt=false\n", "locked", en["state.locked"]],
  ["session=false\ncan_prompt=false\n", "away", en["state.away"]],
  ["can_prompt=false\n", "noPrompt", en["state.noPrompt"]],
]
for (const [override, want, text] of reasons) {
  const s = parseStatus(live + override + "advertising=false\n")
  if (tone(s) !== want || summary(english, s) !== text) {
    console.error("reason", want, tone(s), summary(english, s))
    process.exit(1)
  }
}
const daemonDown = parseStatus("running=false\nreceive=true\nlogin=false\n")
if (identity(english, daemonDown) !== "" || tooltip(english, daemonDown) !== en["state.down"]) {
  console.error("down tooltip", tooltip(english, daemonDown))
  process.exit(1)
}
const moving = parseStatus(live + "advertising=true\nxfer=1|receiving|50|200|Pixel|files|1|shot.jpg\n")
if (tooltip(english, moving) !== "akyl · 68f53e51 · " + en["state.advertising"] + " · shot.jpg 25%") {
  console.error("xfer tooltip", tooltip(english, moving))
  process.exit(1)
}
if (identity(english, parseStatus("key=68f53e51\n")) !== "68f53e51") {
  console.error("nameless identity")
  process.exit(1)
}
const flags = parseStatus("receive=true\nlogin=true\nlocked=true\nsession=true\ncan_prompt=true\npaused=true\nadvertising=true\nrunning=true\n")
for (const name of ["receive", "login", "locked", "session", "canPrompt", "paused", "advertising", "running"]) {
  if (flags[name] !== true || parseStatus(name + "=yes\n")[name] !== false) {
    console.error("flag", name, flags[name])
    process.exit(1)
  }
}
// Status keys are untrusted too: only the known ones may set a field.
const blank = JSON.stringify(parseStatus(""))
for (const key of ["toString", "constructor", "__proto__", "hasOwnProperty", "length", "0", "transfers", "raw", "canPrompt", "can_prompt2"]) {
  const got = parseStatus(key + "=true\n")
  got.raw = ""
  if (JSON.stringify(got) !== blank || got.toString !== Object.prototype.toString || Object.getPrototypeOf(got) !== Object.prototype) {
    console.error("unknown key changed status", key, got)
    process.exit(1)
  }
}
const odd = parseXfer("1|receiving|-5|abc|a|files|Infinity|x")
if (odd.done !== 0 || odd.total !== 0 || odd.count !== 0 || parseXfer("1|receiving|0x10| 7 |a|files|1e3|x").count !== 1000) {
  console.error("xfer numbers", odd)
  process.exit(1)
}
// No bledropd for this machine: the plugin's wrapper exits 127 and the service says so.
const missing = parseStatus("running=false\nmissing=true\n")
if (tone(missing) !== "missing" || missing.running) {
  console.error("missing", missing, tone(missing))
  process.exit(1)
}
if (tone(parseStatus("running=false\n")) !== "down") {
  console.error("down without missing")
  process.exit(1)
}
// A desk send waiting for a pairing code: the field shows, and its name is as untrusted as any.
const asking = parseStatus(live + "code_wanted=Pixel <b>9</b>\ncode_again=true\n")
if (asking.codeWanted !== "Pixel b9/b" || asking.codeAgain !== true || parseStatus(live).codeWanted !== "") {
  console.error("code wanted", asking.codeWanted, asking.codeAgain)
  process.exit(1)
}
for (const [typed, ok] of [["123456", true], ["123 456", true], ["12345", false], ["1234567", false], ["12a456", false], ["", false], ["123456\n", false]]) {
  if (codeReady(typed) !== ok) {
    console.error("codeReady", JSON.stringify(typed))
    process.exit(1)
  }
}
console.log("model ok")
