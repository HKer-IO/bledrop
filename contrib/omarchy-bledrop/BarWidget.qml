import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

BarWidget {
  id: root
  moduleName: "io.github.zerg000000.sidepass"

  // Service.qml owns bledropd and the status poll. Each bar on each monitor
  // builds its own copy of this widget; they all read the one service.
  readonly property var service: root.bar && root.bar.shell
    ? root.bar.shell.serviceFor("io.github.zerg000000.sidepass") : null
  readonly property var status: service ? service.status : Model.parseStatus("")
  readonly property string bledropdPath: service ? service.bledropdPath : "bledropd"

  readonly property bool opened: panelLoader.item ? panelLoader.item.opened === true : false
  readonly property bool popoutSwitchClosing: panelLoader.item ? panelLoader.item.popoutSwitchClosing === true : false
  readonly property string displayText: Model.barLabel(status)
  readonly property string summaryText: {
    var _lang = strings.language
    return Model.tooltip(strings, status)
  }

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }
  readonly property color markColor: {
    var ink = root.bar ? root.bar.barForeground : Commons.Color.foreground
    if (status.advertising) return ink
    return Qt.darker(ink, status.running ? 1.45 : 1.8)
  }

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function refresh() {
    if (service) service.refresh()
  }

  function pushSettings() {
    if (service) service.configure(setting("bledropdPath", ""), setting("refreshIntervalSec", 5))
  }

  function open() {
    if (panelLoader.item) panelLoader.item.open()
  }

  function close() {
    if (panelLoader.item) panelLoader.item.close()
  }

  function toggle() {
    if (panelLoader.item) panelLoader.item.toggle()
  }

  function closeForPopoutSwitch() {
    if (panelLoader.item) panelLoader.item.closeForPopoutSwitch()
  }

  function injectPanel() {
    if (!panelLoader.item) return
    panelLoader.item.bar = root.bar
    panelLoader.item.settings = root.settings
    panelLoader.item.anchorItem = button
    panelLoader.item.hostWidget = root
    panelLoader.item.status = root.status
    panelLoader.item.bledropdPath = root.bledropdPath
  }

  function setReceive(on) {
    if (service) service.setReceive(on)
  }

  function resume() {
    if (service) service.resume()
  }

  function sendClipboard() {
    if (service) service.sendClipboard()
  }

  function answerCode(code) {
    return service ? service.answerCode(code) : false
  }

  function cancelCode() {
    if (service) service.cancelCode()
  }

  function sendFiles() {
    if (service) service.sendFiles()
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onBarChanged: injectPanel()
  onSettingsChanged: {
    pushSettings()
    injectPanel()
  }
  onServiceChanged: pushSettings()
  onStatusChanged: injectPanel()

  Loader {
    id: panelLoader
    active: true
    source: Qt.resolvedUrl("Panel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      Qt.callLater(root.injectPanel)
    }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.displayText
    tooltipText: root.summaryText
    foreground: root.markColor
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.LeftButton) root.toggle()
      else if (buttonCode === Qt.RightButton) root.setReceive(!root.status.receive)
    }
  }
}
