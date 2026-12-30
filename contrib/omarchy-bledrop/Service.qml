import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import "Model.js" as Model

// Owns bledropd for the whole shell: one status poll and one daemon, however
// many bars draw the widget. The bar widget and panel only read `status` and
// call the functions below. The daemon is a detached process, so reloading
// this service (plugin update, rescan) leaves receiving as it was.
Item {
  id: root

  // Injected by omarchy-shell.
  property var shell: null
  property var manifest: null

  // The bar widget hands its settings over (see BarWidget.qml). Until one
  // does, the bundled binary and a 5 s idle poll are used.
  property string bledropdOverride: ""
  property int refreshIntervalSec: 5

  readonly property string bundledBledropd: localPath("bin/bledropd")
  readonly property string bledropdPath: bledropdOverride.length ? bledropdOverride : bundledBledropd
  readonly property string sendPath: localPath("bin/sidepass-send")

  property var status: Model.parseStatus("")
  property bool refreshPending: false
  property bool armReceive: false
  property int armTries: 0

  function localPath(rel) {
    var text = String(Qt.resolvedUrl(rel))
    if (text.indexOf("file://") === 0) text = decodeURIComponent(text.slice(7))
    return text
  }

  function configure(path, intervalSec) {
    var p = String(path || "")
    root.bledropdOverride = (p.length && p !== "bledropd") ? p : ""
    var n = parseInt(String(intervalSec), 10)
    if (!isFinite(n)) n = 5
    root.refreshIntervalSec = Math.max(2, Math.min(120, n))
  }

  function refresh() {
    if (statusProc.running) {
      refreshPending = true
      return
    }
    statusProc.command = [bledropdPath, "status"]
    statusProc.running = true
  }

  function ensureDaemon() {
    if (status.running || status.missing || armReceive) return
    armReceive = true
    armTries = 0
    Commons.Util.execArgv([bledropdPath, "--no-tray"])
  }

  function control(args) {
    if (controlProc.running) return false
    controlProc.command = [bledropdPath].concat(args)
    controlProc.running = true
    return true
  }

  function setReceive(on) {
    if (!on) {
      armReceive = false
      control(["receive", "off"])
      return
    }
    if (!status.running) {
      ensureDaemon()
      return
    }
    if (!status.receive) control(["receive", "on"])
  }

  function resume() {
    control(["resume"])
  }

  // Desk send. bledropd picks the receiver in a notification and reports the
  // outcome the same way, so nothing waits on these here.
  function sendClipboard() {
    Commons.Util.execArgv([sendPath, "clipboard"])
  }

  function sendFiles() {
    Commons.Util.execArgv([sendPath, "files"])
  }

  // A desk send that pairs to send a secret waits for the code the receiver
  // shows; the panel's field answers it. Not through control(): the answer
  // must not wait for another command to finish.
  function answerCode(code) {
    if (!Model.codeReady(code)) return false
    Commons.Util.execArgv([bledropdPath, "code", String(code)])
    Qt.callLater(root.refresh)
    return true
  }

  function cancelCode() {
    Commons.Util.execArgv([bledropdPath, "code", "--cancel"])
    Qt.callLater(root.refresh)
  }

  // Plugin owns bledropd lifecycle via ensureDaemon() / --no-tray.
  // Do not call `bledropd login on` (systemd user unit): it races this spawn.

  Process {
    id: statusProc
    stdout: StdioCollector {}
    stderr: StdioCollector {}
    onExited: function(exitCode) {
      var text = String(stdout.text || "")
      // 127: the wrapper found no bledropd for this machine (see bin/bledropd).
      if (exitCode === 0 && text.length)
        root.status = Model.parseStatus(text)
      else if (exitCode === 127)
        root.status = Model.parseStatus("running=false\nmissing=true\n")
      else if (exitCode !== 0)
        root.status = Model.parseStatus("running=false\n")
      if (!root.status.running && root.status.receive && !root.status.missing)
        root.ensureDaemon()
      if (root.armReceive && root.status.running && !controlProc.running) {
        root.armReceive = false
        root.control(["receive", "on"])
      }
      if (root.refreshPending) {
        root.refreshPending = false
        Qt.callLater(root.refresh)
      }
    }
  }

  Process {
    id: controlProc
    onExited: function() {
      Qt.callLater(root.refresh)
    }
  }

  Timer {
    interval: root.status.running ? 500 : root.refreshIntervalSec * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    interval: 300
    repeat: true
    running: root.armReceive
    onTriggered: {
      root.armTries += 1
      if (root.armTries > 20) {
        root.armReceive = false
        return
      }
      root.refresh()
    }
  }

  // omarchy-shell io.github.zerg000000.sidepass <method> [arg], for keybindings and scripts.
  ShellIpc {
    target: "io.github.zerg000000.sidepass"

    // The same key=value lines as `bledropd status`, as last read.
    function status(): string {
      return root.status.raw
    }

    // on, off or toggle. Answers the state asked for.
    function receive(state: string): string {
      var want = String(state || "").toLowerCase()
      var on
      if (want === "on" || want === "true") on = true
      else if (want === "off" || want === "false") on = false
      else if (want === "toggle") on = !root.status.receive
      else return "unknown"
      root.setReceive(on)
      return on ? "on" : "off"
    }

    function resume(): string {
      root.resume()
      return "ok"
    }

    function sendClipboard(): string {
      root.sendClipboard()
      return "ok"
    }

    function sendFiles(): string {
      root.sendFiles()
      return "ok"
    }

    function refresh(): string {
      root.refresh()
      return "ok"
    }
  }
}
