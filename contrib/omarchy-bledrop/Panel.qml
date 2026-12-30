import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "io.github.zerg000000.sidepass"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null
  property var status: Model.parseStatus("")
  property string bledropdPath: "bledropd"

  readonly property color contentForeground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color dim: Qt.darker(contentForeground, 1.55)
  readonly property string contentFontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property string summaryText: {
    var _lang = strings.language
    return Model.summary(strings, status)
  }
  readonly property string identityText: {
    var _lang = strings.language
    return Model.identity(strings, status)
  }
  readonly property bool paused: Model.tone(status) === "paused"
  readonly property string heroIcon: Model.barLabel(status)
  readonly property string toggleHint: status.receive ? strings.t("turnOff") : strings.t("turnOn")

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function open() {
    if (hostWidget && hostWidget.refresh) hostWidget.refresh()
    root.controller.show()
  }

  function close() {
    root.controller.hide()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.hostWidget || root, direction)
    return false
  }

  function toggleReceive() {
    if (hostWidget && hostWidget.setReceive)
      hostWidget.setReceive(!status.receive)
  }

  function resume() {
    if (paused && hostWidget && hostWidget.resume)
      hostWidget.resume()
  }

  // The receiver is picked in a notification and the file chooser is its own
  // window, so the panel gets out of their way.
  function sendClipboard() {
    if (!hostWidget || !hostWidget.sendClipboard) return
    root.close()
    hostWidget.sendClipboard()
  }

  readonly property bool codeWanted: status.codeWanted.length > 0

  function answerCode() {
    if (hostWidget && hostWidget.answerCode && hostWidget.answerCode(codeField.text))
      codeField.text = ""
  }

  function cancelCode() {
    if (hostWidget && hostWidget.cancelCode) hostWidget.cancelCode()
    codeField.text = ""
  }

  // The field takes the keys while a send waits for its code.
  onCodeWantedChanged: if (codeWanted && root.opened) codeField.forceActiveFocus()
  onOpenedChanged: if (codeWanted && root.opened) codeField.forceActiveFocus()

  function sendFiles() {
    if (!hostWidget || !hostWidget.sendFiles) return
    root.close()
    hostWidget.sendFiles()
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.hostWidget || root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(340))
    contentHeight: panel.fittedContentHeight(content.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "a" || t === "A") root.toggleReceive()
        else if (t === "r" || t === "R") root.resume()
        else if (t === "s" || t === "S") root.sendClipboard()
        else if (t === "f" || t === "F") root.sendFiles()
      }

      Column {
        id: content
        width: parent.width

        Item {
          width: parent.width
          implicitHeight: Math.max(heroMark.implicitHeight, heroLabels.implicitHeight, powerSwitch.implicitHeight)

          Text {
            id: heroMark
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            text: root.heroIcon
            color: root.contentForeground
            font.family: root.contentFontFamily
            font.pixelSize: Style.font.display
            opacity: root.status.receive ? 1.0 : 0.5
          }

          ToggleSwitch {
            id: powerSwitch
            checked: root.status.receive
            foreground: root.contentForeground
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            onToggled: root.toggleReceive()

            PanelToolTip {
              visible: powerSwitch.containsMouse
              text: root.toggleHint
              fontFamily: root.contentFontFamily
            }
          }

          Column {
            id: heroLabels
            anchors.left: heroMark.right
            anchors.leftMargin: Style.heroTitleInset(heroMark.width)
            anchors.right: parent.right
            anchors.rightMargin: powerSwitch.width + Style.space(12)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: strings.t("title")
              color: root.contentForeground
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.title
              font.bold: true
              elide: Text.ElideRight
            }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: root.summaryText.toUpperCase()
              color: Qt.darker(root.contentForeground, 1.4)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
              elide: Text.ElideRight
            }

            Text {
              width: parent.width
              visible: text.length > 0
              textFormat: Text.PlainText
              text: root.identityText
              color: Qt.darker(root.contentForeground, 1.4)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.bodySmall
              elide: Text.ElideRight
            }
          }
        }

        Item {
          width: parent.width
          visible: root.paused
          implicitHeight: actions.implicitHeight + Style.space(12)

          Row {
            id: actions
            anchors.left: parent.left
            anchors.leftMargin: heroLabels.x
            anchors.bottom: parent.bottom
            spacing: Style.space(8)

            Button {
              visible: root.paused
              text: strings.t("resume")
              bordered: true
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
              onClicked: root.resume()
            }
          }
        }

        // A desk send pairing to send a secret: the code the receiver shows.
        Column {
          width: parent.width
          visible: root.codeWanted
          spacing: Style.space(6)
          topPadding: Style.space(12)
          leftPadding: heroLabels.x

          Text {
            width: parent.width - parent.leftPadding
            textFormat: Text.PlainText
            text: strings.t("code.hint").arg(root.status.codeWanted)
            color: root.contentForeground
            font.family: root.contentFontFamily
            font.pixelSize: Style.font.body
            font.bold: true
            elide: Text.ElideRight
          }

          Row {
            spacing: Style.space(8)

            TextField {
              id: codeField
              width: Style.space(120)
              placeholderText: "000000"
              inputMethodHints: Qt.ImhDigitsOnly
              maximumLength: 7
              validator: RegularExpressionValidator { regularExpression: /[0-9 ]{0,7}/ }
              foreground: root.contentForeground
              font.family: root.contentFontFamily
              onAccepted: root.answerCode()
              Keys.onEscapePressed: root.cancelCode()
            }

            Button {
              text: strings.t("code.send")
              bordered: true
              enabled: Model.codeReady(codeField.text)
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
              onClicked: root.answerCode()
            }

            Button {
              text: strings.t("code.cancel")
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
              onClicked: root.cancelCode()
            }
          }
        }

        Item {
          width: parent.width
          implicitHeight: sendRow.implicitHeight + Style.space(12)

          // Flow, not Row: some languages make the two labels too wide for one line.
          Flow {
            id: sendRow
            anchors.left: parent.left
            anchors.leftMargin: heroLabels.x
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            spacing: Style.space(8)

            Button {
              text: strings.t("send.clipboard")
              bordered: true
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
              onClicked: root.sendClipboard()
            }

            Button {
              text: strings.t("send.files")
              bordered: true
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
              onClicked: root.sendFiles()
            }
          }
        }

        Repeater {
          model: root.status.transfers || []

          Column {
            width: content.width
            spacing: Style.space(2)
            topPadding: Style.space(12)

            Row {
              width: parent.width
              spacing: Style.space(8)

              Text {
                width: parent.width - percentText.width - parent.spacing
                textFormat: Text.PlainText
                text: Model.transferTitle(strings, modelData)
                color: root.contentForeground
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.body
                font.bold: true
                elide: Text.ElideRight
              }

              Text {
                id: percentText
                textFormat: Text.PlainText
                text: Math.round(Model.transferFraction(modelData) * 100) + "%"
                color: root.contentForeground
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.body
              }
            }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: {
                var phase = modelData.phase === "fetching"
                  ? strings.t("transfer.fetching")
                  : strings.t("transfer.receiving")
                var who = modelData.from ? modelData.from + " · " : ""
                var amount = modelData.label === "Key exchange"
                  ? Math.round(modelData.done) + "/" + Math.round(modelData.total)
                  : Model.formatBytes(modelData.done) + " / " + Model.formatBytes(modelData.total)
                return (phase + " · " + who + amount).toUpperCase()
              }
              color: Qt.darker(root.contentForeground, 1.4)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
              elide: Text.ElideRight
            }

            Item {
              width: parent.width
              implicitHeight: Style.space(8)

              Rectangle {
                id: track
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                height: Style.space(6)
                radius: height / 2
                color: Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.12)
              }

              Rectangle {
                anchors.left: track.left
                anchors.verticalCenter: track.verticalCenter
                height: track.height
                radius: track.radius
                color: root.contentForeground
                width: Math.max(track.height, track.width * Model.transferFraction(modelData))

                Behavior on width {
                  NumberAnimation { duration: Style.duration(240); easing.type: Easing.OutCubic }
                }
              }
            }
          }
        }
      }
    }
  }
}
