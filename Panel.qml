import QtQuick
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import qs.Commons as Commons
import "Model.js" as Model

// A Photoshop-style HSL picker for one Philips Hue room. The bar shows a light
// bulb; the panel it opens has a saturation/lightness field with a hue strip
// beside it, H, S and L sliders, a brightness slider and On/Off buttons, and
// rows of preset swatches with a trash can.
//
// The room itself is owned by the huelight daemon (github.com/scottwis/
// huelight, `huelight serve`): its lights, presets, keys, undo history and
// state file. This panel is a view of it, as the terminal picker is. It
// sends commands over the daemon's socket and draws the state the daemon
// publishes; nothing here decides what the lights do.
//
// Keyboard: j/k (or arrows) walk the sliders, the power buttons and the
// preset slots; h/l nudge a slider, move between On and Off, or step along
// the slots. Space or Enter picks a filled slot, saves the swatch into an
// empty one, or presses a power button. Delete clears a slot. Shift with an
// arrow swaps the slot under the cursor with its neighbour. Super+Z and
// Super+Y undo and redo. Dot then a character gives the preset under the
// cursor (or the selected one) that character as its key, shown inside the
// slot; dot dot clears it; pressing the key applies the preset.
Panel {
  id: root
  moduleName: "scott.huelight"
  ipcTarget: "scott.huelight"
  // The panel answers its own IPC so it can add methods to open/close:
  //   omarchy-shell scott.huelight setHsl 275 100 25
  //   omarchy-shell scott.huelight brightness 40
  //   omarchy-shell scott.huelight power off
  //   omarchy-shell scott.huelight state
  // A call that changes something answers with the command it sent to
  // the daemon; the change itself shows in `state` once the daemon has
  // answered.
  manageIpc: false

  function sent() { return JSON.stringify(lastCmd) }

  // ---- The daemon ----
  // Connected while the panel is open, and for a moment after a command
  // arrives while it is closed (an IPC call), so the daemon reads the
  // bridge only while someone is looking. systemd starts the daemon on the
  // first connection; a failed connection is tried again once a second.
  readonly property string socketPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/huelight.sock"
  readonly property bool wantLink: opened || hold.running
  property bool linked: false     // a state has arrived on this connection
  property bool linkDown: false   // the last connection attempt failed
  property var pending: []        // lines to send once the connection is up
  property var lastCmd: null      // the last command sent, for the state() IPC

  Socket {
    id: link
    path: root.socketPath
    parser: SplitParser { onRead: function(line) { root.onLine(line) } }
    onConnectedChanged: {
      if (connected) {
        root.linkDown = false
        for (var i = 0; i < root.pending.length; i++) write(root.pending[i])
        root.pending = []
        flush()
      } else {
        root.linked = false
        root.follow = null   // the move's answer will not come
        if (root.wantLink) retry.restart()
      }
    }
    onError: function(err) { root.linkDown = true; if (root.wantLink) retry.restart() }
  }
  onWantLinkChanged: {
    if (wantLink) { if (!link.connected) link.connected = true }
    else { link.connected = false; pending = []; linked = false }
  }
  Timer { id: retry; interval: 1000; onTriggered: if (root.wantLink && !link.connected) link.connected = true }
  Timer { id: hold; interval: 10000 }

  // send hands a command to the daemon, or keeps it for when the
  // connection is up.
  property int nextId: 0

  // A command sent with an id is answered with a state carrying it as
  // reply, which tells the answer from a state that was already on its way.
  function send(cmd) {
    lastCmd = cmd
    var line = JSON.stringify(cmd) + "\n"
    if (!opened) hold.restart()
    if (link.connected) { link.write(line); link.flush() }
    else { pending = pending.concat([line]); if (!link.connected) link.connected = true }
  }

  function onLine(line) {
    var st
    try { st = JSON.parse(String(line)) } catch (e) { return }
    if (!st || typeof st !== "object") return
    if (st.error) { console.warn("huelight: " + st.error); return }
    if (!Array.isArray(st.presets)) return
    applyState(st)
  }

  // ---- The state the daemon publishes ----
  property string room: ""
  property var rooms: []
  property real hue: 30        // 0..360
  property real sat: 0.2       // 0..1
  property real light: 0.9     // 0..1
  property bool white: false   // the shown colour is the default preset's temperature, not an xy colour
  property int brightnessLevel: 100
  property bool lightsOn: true
  property var presets: [null, null, null, null, null, null]   // slot 0 is the default preset, kept apart
  property string defaultKey: ""
  property int selectedPreset: -1
  property bool canUndo: false
  property bool canRedo: false
  property bool reading: false
  property bool unreachable: false
  property string status: ""
  readonly property int presetColumns: 6
  readonly property var defaultPreset: ({ h: 39, s: 1, l: 0.74, b: 100 })

  function applyState(st) {
    linked = true
    room = String(st.room || "")
    rooms = Array.isArray(st.rooms) ? st.rooms.map(function(r) { return String(r).slice(0, 64) }) : []
    hue = Number(st.hue) || 0
    sat = Model.clamp(Number(st.sat) || 0, 0, 1)
    light = Model.clamp(Number(st.light) || 0, 0, 1)
    white = !!st.white
    brightnessLevel = Math.round(Model.clamp(Number(st.brightness) || 1, 1, 100))
    lightsOn = !!st.on
    var list = st.presets.slice(0, 600).map(function(p, i) { return i === 0 || !p ? null : cleanPreset(p) })
    presets = list
    defaultKey = st.presets[0] && typeof st.presets[0].key === "string" ? st.presets[0].key : ""
    selectedPreset = Number.isInteger(st.selected) ? st.selected : -1
    canUndo = !!st.canUndo
    canRedo = !!st.canRedo
    reading = !!st.reading
    var bridge = String(st.bridge || "ok")
    unreachable = !!st.unreachable || (bridge !== "ok" && bridge !== "unpaired")
    status = String(st.status || "")
    if (!setupForced) configured = bridge !== "unpaired"
    setupPhase = st.pairing ? String(st.pairing) : "idle"
    setupNote = String(st.pairNote || "")
    setupFound = String(st.pairBridge || "")
    setupWait = Number(st.pairWait) || 0
    if (setupPhase !== "idle") pairSeen = true
    if (setupForced && pairSeen && setupPhase === "idle" && bridge === "ok") {
      // The re-pair asked for is done (or was stopped): back to the picker.
      setupForced = false
      configured = true
    }
    if (follow && st.reply === followId) {
      // The state answering a keyboard move: the cursor goes to where the
      // preset landed.
      var at = indexOfPreset(follow, followAt)
      cursorIndex = at >= 0 ? at : Model.clamp(followAt, 0, presets.length - 1)
      follow = null
    }
    if (cursorSection === "preset") cursorIndex = Model.clamp(cursorIndex, 0, presets.length - 1)
  }

  function cleanPreset(p) {
    var out = { h: Model.clamp(Number(p.h) || 0, 0, 360), s: Model.clamp(Number(p.s) || 0, 0, 1), l: Model.clamp(Number(p.l) || 0, 0, 1) }
    if (isFinite(p.b)) out.b = Math.round(Model.clamp(Number(p.b), 1, 100))
    if (typeof p.key === "string" && p.key) out.key = p.key.slice(0, 1)
    return out
  }

  readonly property var rgb: Model.hslToRgb(hue, sat, light)
  readonly property color swatch: Qt.rgba(rgb.r, rgb.g, rgb.b, 1)
  readonly property string hex: Model.toHex(rgb)
  readonly property color pureHue: Qt.hsla(hue / 360, 1, 0.5, 1)
  readonly property color fg: bar ? bar.foreground : Commons.Color.popups.text
  readonly property color bg: bar ? bar.background : Commons.Color.popups.background
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // A colour well that fills from the bottom up to its brightness; the part
  // above the fill keeps a faint tint of the colour so the hue still reads.
  // level < 0 means no brightness is known and the well is full.
  component BrightnessWell: Rectangle {
    id: well
    property color tone: "transparent"
    property real level: 100
    radius: Style.cornerRadius
    color: Util.alpha(tone, 0.22)
    Rectangle {
      readonly property real inner: well.height - 2 * well.border.width
      readonly property real innerRadius: Math.max(0, well.radius - well.border.width)
      readonly property bool full: well.level < 0 || well.level >= 99.5
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      anchors.margins: well.border.width
      height: full ? inner : Math.max(0, inner * Math.min(well.level, 100) / 100)
      color: well.tone
      bottomLeftRadius: innerRadius
      bottomRightRadius: innerRadius
      topLeftRadius: full ? innerRadius : 0
      topRightRadius: full ? innerRadius : 0
      Behavior on height { NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }
    }
  }

  // ---- First run: pairing with the bridge ----
  // The daemon pairs (huelight's pair command): it finds the bridge or
  // takes an address, waits for the link button and writes the key it then
  // opens the bridge with. This view shows the phase it reports and takes
  // an address when none is found.
  property bool configured: true
  property bool setupForced: false     // the setup was asked for while a key exists (re-pairing)
  property string setupPhase: "idle"   // idle | discovering | button | failed, as the daemon reports
  property string setupNote: ""        // why it failed, when setupPhase is "failed"
  property string setupFound: ""       // the bridge being paired, or found
  property int setupWait: 0            // seconds left for the link button
  property bool pairSeen: false        // the daemon has reported pairing under way since setup was asked for
  readonly property bool pairingBusy: setupPhase === "discovering" || setupPhase === "button"

  function startSetup(address) {
    if (pairingBusy) return
    var ip = String(address || "").trim().slice(0, 64)
    send(ip ? { cmd: "pair", bridge: ip } : { cmd: "pair" })
  }

  function cancelSetup() { send({ cmd: "pair", cancel: true }) }

  // ---- Commands ----
  // Every change is a command to the daemon; the state it publishes comes
  // back through applyState. A drag is bracketed by begin and end so it is
  // one undo step however long it pauses; edits outside a bracket close
  // their step once they stop for a moment.
  property bool held: false

  function setHsl(h, s, l) { send({ cmd: "hsl", h: ((h % 360) + 360) % 360, s: Model.clamp(s, 0, 1), l: Model.clamp(l, 0, 1) }) }
  function setBrightness(v) { send({ cmd: "brightness", brightness: Math.round(Model.clamp(v, 1, 100)) }) }
  function setPower(on) { send({ cmd: "power", on: !!on }) }
  // The daemon toggles against its state, not this panel's copy, which is
  // stale while the panel is closed and lags between two quick toggles.
  function togglePower() { send({ cmd: "power", toggle: true }) }

  // A key or wheel step on the slider under the cursor: the panel maps it
  // to a value from the one it shows and sets that.
  function nudge(dx, big) {
    var step = dx * (big ? 10 : 1)
    switch (Model.clamp(cursorIndex, 0, 3)) {
    case 0: setHsl(hue + step, sat, light); break
    case 1: setHsl(hue, sat + step / 100, light); break
    case 2: setHsl(hue, sat, light + step / 100); break
    default: setBrightness(brightnessLevel + step)
    }
  }

  function beginEdit() { if (held) return; held = true; send({ cmd: "begin" }) }
  function endEdit() { if (!held) return; held = false; send({ cmd: "end" }) }
  function edit(change) { change() }   // the daemon closes each command's step itself

  // The daemon knows whether there is anything to undo; this panel's copy
  // of that is stale while it is closed. An undo with nothing to undo is
  // a no-op there.
  function undo() { send({ cmd: "undo" }) }
  function redo() { send({ cmd: "redo" }) }

  function setRoom(name) {
    name = String(name || "")
    if (!name) return
    send({ cmd: "room", room: name }) // the daemon drops a choice of the room already shown
  }

  // ---- Presets ----
  // Slot 0 is Hue's default warm white and is neither saved nor clearable.
  function presetAt(i) { return i === 0 ? defaultPreset : (presets[i] || null) }
  function presetColor(p) { return Qt.hsla(p.h / 360, p.s, p.l, 1) }
  function keyFor(i) { return i === 0 ? defaultKey : ((presets[i] && presets[i].key) || "") }

  // The daemon checks slots and keys against its presets; this panel's copy
  // is stale while it is closed, so nothing is refused here.
  function applyPreset(i) { send({ cmd: "preset", slot: i }) }
  function storePreset(i) { send({ cmd: "store", slot: i }) }
  function clearPreset(i) { send({ cmd: "clear", slot: i }) }

  // Drag a slot onto another: the two swap, so a drop on a filled slot never
  // loses a colour. The default slot can be copied from but not written to.
  // With id, the command carries it and its answer brings it back as reply.
  // Returns the preset this panel expects at `to`, for the cursor to
  // follow; null when, by its copy of the presets, nothing will move.
  function movePreset(from, to, id) {
    var cmd = { cmd: "move", slot: from, to: to }
    if (id) cmd.id = id
    send(cmd)
    if (to <= 0 || to >= presets.length || from === to || from < 0 || from >= presets.length) return null
    return from === 0 ? { h: defaultPreset.h, s: defaultPreset.s, l: defaultPreset.l, b: defaultPreset.b } : (presets[from] || null)
  }

  // A preset just moved by keyboard: when the state answering the move
  // arrives the cursor goes to where it landed, which a collapsed row may
  // have shifted. Until then another move would be computed from the old
  // grid, so it waits.
  property var follow: null
  property int followAt: -1
  property int followId: 0

  // Where a preset put at slot `at` landed: commits drop empty rows, so it
  // is at `at` or above it. -1 if gone. The key travels with a moved
  // preset, so it tells it from another of the same colour.
  function indexOfPreset(p, at) {
    for (var i = Math.min(at, presets.length - 1); i >= 1; i--) {
      var q = presets[i]
      if (q && q.h === p.h && q.s === p.s && q.l === p.l && q.b === p.b && (q.key || "") === (p.key || "")) return i
    }
    return -1
  }

  function allowedKey(t) {
    if (typeof t !== "string" || t.length !== 1) return false
    return !/\s/.test(t) && t !== "."
  }

  function slotForKey(key) {
    if (!key) return -1
    for (var i = 0; i < presets.length; i++) if (keyFor(i) === key) return i
    return -1
  }

  // The preset a dot-command acts on: the one under the cursor, else the selected one.
  function keyTarget() {
    if (cursorActive && cursorSection === "preset" && presetAt(cursorIndex)) return cursorIndex
    return selectedPreset >= 0 && presetAt(selectedPreset) ? selectedPreset : -1
  }

  // Assign `key` to slot i (an empty key clears it). A key lives on one slot
  // only; the daemon moves it.
  function assignKey(i, key) { send({ cmd: "key", slot: i, key: key }) }

  // Waiting for the character after a dot, and which slot it will go to.
  property bool awaitingKey: false
  property int awaitingSlot: -1

  function beginKeyAssign() {
    var target = keyTarget()
    if (target < 0) return
    awaitingSlot = target
    awaitingKey = true
  }

  function finishKeyAssign(t) {
    awaitingKey = false
    var target = awaitingSlot
    awaitingSlot = -1
    if (t === ".") assignKey(target, "")
    else if (allowedKey(t)) assignKey(target, t)
  }

  // A preset key applies its preset: the daemon looks the key up (and
  // ignores the preset already showing unless the lights are off). The
  // cursor points at the slot this panel knows for it.
  function pressKey(key) {
    var i = slotForKey(key)
    if (i >= 0) pointAt("preset", i)
    send({ cmd: "press", key: key })
  }
  // Whether a key on the keyboard is a preset's, by what this panel shows;
  // while it is open its copy is live. Other letters go on to navigation.
  function isPresetKey(key) { return allowedKey(key) && slotForKey(key) >= 0 }

  // ---- Keyboard cursor: sliders, then the power buttons, then the slots ----
  property string cursorSection: "slider"   // room | slider | power | preset
  property int cursorIndex: 0
  property bool cursorActive: false

  function pointAt(section, index) {
    cursorSection = section
    cursorIndex = index
    cursorActive = true
  }

  // big: Shift was held, for a coarser nudge on a slider.
  function moveCursor(dx, dy, big) {
    if (!cursorActive) { cursorActive = true; return }
    var cols = presetColumns
    if (cursorSection === "room") {
      if (dy > 0) pointAt("slider", 0)
    } else if (cursorSection === "slider") {
      if (dx !== 0) { nudge(dx, !!big); return }
      if (dy < 0) { if (cursorIndex > 0) cursorIndex -= 1; else pointAt("room", 0) }
      else if (cursorIndex < 3) cursorIndex += 1
      else pointAt("power", lightsOn ? 0 : 1)
    } else if (cursorSection === "power") {
      if (dx !== 0) cursorIndex = dx > 0 ? 1 : 0
      else if (dy < 0) pointAt("slider", 3)
      else pointAt("preset", 0)
    } else {
      if (dx !== 0) cursorIndex = Model.clamp(cursorIndex + dx, 0, presets.length - 1)
      else if (dy < 0) {
        if (cursorIndex < cols) pointAt("power", lightsOn ? 0 : 1)
        else cursorIndex -= cols
      } else if (cursorIndex + cols < presets.length) cursorIndex += cols
    }
  }

  // Shift+arrow (or Shift+h/j/k/l) on a filled slot swaps it with the
  // neighbour in that direction; the cursor rides along with it.
  function shiftPreset(dx, dy) {
    if (!cursorActive || cursorSection !== "preset" || follow) return
    var from = cursorIndex
    if (from <= 0 || !presets[from]) return
    var to = dx !== 0 ? from + dx : from + dy * presetColumns
    if (to <= 0 || to >= presets.length) return
    var id = ++nextId
    var moved = movePreset(from, to, id)
    if (moved) { follow = moved; followAt = to; followId = id }
  }

  function activateCursor() {
    if (!cursorActive) return
    // roomPicker lives inside the panel's loaded content, out of this scope.
    if (cursorSection === "room") { if (panel.loadedContent && panel.loadedContent.toggleRoom) panel.loadedContent.toggleRoom() }
    else if (cursorSection === "power") setPower(cursorIndex === 0)
    else if (cursorSection === "preset") {
      if (presetAt(cursorIndex)) applyPreset(cursorIndex)
      else storePreset(cursorIndex)
    }
  }

  function deleteAtCursor() {
    if (cursorActive && cursorSection === "preset") clearPreset(cursorIndex)
  }

  onOpenedChanged: {
    cursorActive = false
    cursorSection = "slider"
    cursorIndex = 0
    awaitingKey = false
    awaitingSlot = -1
    endEdit()   // a drag cut short by closing still ends its step
    follow = null
    if (opened) {
      if (!configured) {
        // A failure from last time is not news; start the view clean.
        if (setupPhase === "failed") cancelSetup()
        // The content is built lazily on the first open; focus after it exists.
        Qt.callLater(function() { if (root.opened && !root.configured && panel.loadedContent && panel.loadedContent.focusAddress) panel.loadedContent.focusAddress() })
      }
    } else if (setupForced && !pairingBusy) {
      // Closing abandons a re-pair that was asked for; the key still works.
      setupForced = false
      configured = true
    }
  }

  ShellIpc {
    target: "scott.huelight"
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function state(): string {
      return JSON.stringify({ open: root.opened, room: root.room, on: root.lightsOn, hex: root.hex,
        hue: Math.round(root.hue), saturation: Math.round(root.sat * 100), lightness: Math.round(root.light * 100),
        brightness: root.brightnessLevel, selectedPreset: root.selectedPreset, presetSlots: root.presets.length,
        cursor: root.cursorActive ? root.cursorSection + ":" + root.cursorIndex : "off",
        keys: root.presets.map(function(p, i) { return root.keyFor(i) }),
        undo: root.canUndo, redo: root.canRedo, linked: root.linked, status: root.status,
        configured: root.configured, setup: root.setupPhase, lastSend: root.lastCmd, white: root.white, rev: 9,
        roomList: !!(panel.loadedContent && panel.loadedContent.roomListOpen && panel.loadedContent.roomListOpen()) })
    }
    // Keyboard navigation, for scripted tests: `cursor 0 -1` is Up, `activate` is Enter.
    function cursor(dx: string, dy: string): string { root.moveCursor(parseInt(dx, 10) || 0, parseInt(dy, 10) || 0, false); return root.cursorActive ? root.cursorSection + ":" + root.cursorIndex : "off" }
    function activate(): string { root.activateCursor(); return root.cursorSection + ":" + root.cursorIndex }
    // `setup` shows the bridge setup (for a re-pair or a look at it); `pair`
    // starts pairing, with an address or by discovery.
    function setup(): string { root.setupForced = true; root.pairSeen = false; root.configured = false; return "setup" }
    function pair(address: string): string { root.setupForced = true; root.pairSeen = false; root.configured = false; root.startSetup(address); return root.sent() }
    function cancelPair(): string { root.cancelSetup(); return root.sent() }
    function setRoom(name: string): string { root.setRoom(name); return root.sent() }
    function rooms(): string { return JSON.stringify(root.rooms) }
    function setHsl(h: string, s: string, l: string): string {
      var hv = Number(h), sv = Number(s), lv = Number(l)
      if (isNaN(hv) || isNaN(sv) || isNaN(lv)) return "error: setHsl <0-360> <0-100> <0-100>"
      root.setHsl(hv, sv / 100, lv / 100)
      return root.sent()
    }
    function setHex(hex: string): string {
      var m = /^#?([0-9a-fA-F]{6})$/.exec(String(hex || "").trim())
      if (!m) return "error: setHex #rrggbb"
      var n = parseInt(m[1], 16)
      var c = Model.rgbToHsl(((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255)
      root.setHsl(c.h, c.s, c.l)
      return root.sent()
    }
    function brightness(level: string): string {
      var v = Number(level)
      if (isNaN(v)) return "error: brightness <1-100>"
      root.setBrightness(v)
      return root.sent()
    }
    function power(onOff: string): string {
      var s = String(onOff || "").toLowerCase()
      if (s !== "on" && s !== "off" && s !== "toggle") return "error: power on|off|toggle"
      if (s === "toggle") root.togglePower(); else root.setPower(s === "on")
      return root.sent()
    }
    // Presets, by slot index (0 is the fixed default).
    function savePreset(slot: string): string { root.storePreset(parseInt(slot, 10)); return root.sent() }
    function clearPreset(slot: string): string { root.clearPreset(parseInt(slot, 10)); return root.sent() }
    function movePreset(from: string, to: string): string { root.movePreset(parseInt(from, 10), parseInt(to, 10)); return root.sent() }
    function applyPreset(slot: string): string { root.applyPreset(parseInt(slot, 10)); return root.sent() }
    function presets(): string { return JSON.stringify(root.presets) }
    // Presses a preset key as the keyboard would.
    function pressKey(k: string): string { root.pressKey(String(k || "")); return root.sent() }
    function setKey(slot: string, key: string): string { root.assignKey(parseInt(slot, 10), String(key || "")); return root.sent() }
    function undo(): string { root.undo(); return root.sent() }
    function redo(): string { root.redo(); return root.sent() }
  }

  // ---- Bar icon: click opens the picker, wheel steps brightness. ----
  property real wheelAccumulator: 0

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.lightsOn ? "\u{F06E8}" : "\u{F0E4F}"
    tooltipText: strings.t("tooltip")
    onPressed: function(b) { root.toggle() }
    onWheelMoved: function(delta) {
      var wheel = Util.wheelSteps(root.wheelAccumulator, delta)
      root.wheelAccumulator = wheel.remainder
      if (wheel.steps === 0 || !root.bar) return
      for (var i = 0; i < Math.abs(wheel.steps); i++) root.bar.run(wheel.steps > 0 ? "hue-knob up" : "hue-knob down")
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(300))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(900))

    content: PanelKeyCatcher {
      id: catcher
      anchors.fill: parent
      implicitHeight: root.configured ? column.implicitHeight : setupColumn.implicitHeight
      blocked: roomPicker.popupOpen
      function focusAddress() { addressField.forceActiveFocus() }
      function toggleRoom() { roomPicker.toggle() }
      function roomListOpen() { return roomPicker.popupOpen }
      // Preset keys, the dot command and undo/redo are read here first, from
      // the raw key event, before the catcher turns letters into navigation.
      Keys.forwardTo: [keyHook]

      Item {
        id: keyHook
        function isModifier(key) {
          return key === Qt.Key_Shift || key === Qt.Key_Control || key === Qt.Key_Meta || key === Qt.Key_Alt
            || key === Qt.Key_AltGr || key === Qt.Key_Super_L || key === Qt.Key_Super_R || key === Qt.Key_CapsLock
        }
        Keys.onPressed: function(event) {
          event.accepted = false
          if (roomPicker.popupOpen || isModifier(event.key)) return
          var chord = !!(event.modifiers & (Qt.MetaModifier | Qt.ControlModifier))
          if (chord && event.key === Qt.Key_Z) {
            if (event.modifiers & Qt.ShiftModifier) root.redo(); else root.undo()
            event.accepted = true; return
          }
          if (chord && event.key === Qt.Key_Y) { root.redo(); event.accepted = true; return }
          if (root.awaitingKey) {
            // Whatever follows the dot ends the wait; only a plain printable
            // character becomes the key, anything else is a no-op.
            root.finishKeyAssign(chord ? "" : String(event.text || ""))
            event.accepted = true; return
          }
          if (chord) return
          if (event.text === ".") { root.beginKeyAssign(); event.accepted = true; return }
          if (root.isPresetKey(event.text)) { root.pressKey(event.text); event.accepted = true; return }
        }
      }
      // After a dot, the next key is a key name or nothing: it never navigates.
      function cancelKeyAssign() {
        if (!root.awaitingKey) return false
        root.awaitingKey = false
        root.awaitingSlot = -1
        return true
      }
      onMoveRequested: function(dx, dy) {
        if (cancelKeyAssign()) return
        if (catcher.shiftHeld && root.cursorActive && root.cursorSection === "preset") root.shiftPreset(dx, dy)
        else root.moveCursor(dx, dy, catcher.shiftHeld)
      }
      onActivateRequested: { if (!cancelKeyAssign()) root.activateCursor() }
      onDeleteRequested: { if (!cancelKeyAssign()) root.deleteAtCursor() }
      onCloseRequested: { if (!cancelKeyAssign()) root.close() }
      onTabRequested: function(direction) { if (!cancelKeyAssign()) root.switchPanel(direction) }
      onTextKey: function(t, modifiers) {
        var chord = !!(modifiers & (Qt.MetaModifier | Qt.ControlModifier))
        if (!chord) {
          // Shift+h/j/k/l arrive as capitals, so they never reach moveRequested.
          if (t === "H") root.shiftPreset(-1, 0)
          else if (t === "L") root.shiftPreset(1, 0)
          else if (t === "K") root.shiftPreset(0, -1)
          else if (t === "J") root.shiftPreset(0, 1)
          return
        }
        var key = String(t).toLowerCase()
        if (key === "z") { if (modifiers & Qt.ShiftModifier) root.redo(); else root.undo() }
        else if (key === "y") root.redo()
      }

      // The drag proxy: a copy of whatever is being dragged (the swatch or a
      // slot) that follows the pointer while the original stays put.
      // payload is { kind: "swatch" } or { kind: "preset", index: n }.
      BrightnessWell {
        id: dragGhost
        property var payload: ({ kind: "swatch" })
        readonly property var dragged: payload.kind === "preset" ? root.presetAt(payload.index) : null
        width: swatchBox.width
        height: swatchBox.height
        tone: dragged ? root.presetColor(dragged) : root.swatch
        level: dragged ? (dragged.b !== undefined ? dragged.b : -1) : root.brightnessLevel
        border.width: 1
        border.color: Util.alpha(root.fg, 0.5)
        visible: Drag.active
        opacity: 0.9
        z: 100
        Drag.hotSpot.x: width / 2
        Drag.hotSpot.y: height / 2
        Drag.keys: ["scott.huelight/colour"]
      }

      // Starts a drag of `payload` from `source` through `area`.
      function beginDrag(area, source, payload) {
        var origin = source.mapToItem(catcher, 0, 0)
        dragGhost.payload = payload
        dragGhost.x = origin.x + (source.width - dragGhost.width) / 2
        dragGhost.y = origin.y + (source.height - dragGhost.height) / 2
        dragGhost.Drag.active = Qt.binding(function() { return area.drag.active })
      }

      // ---- Bridge setup, shown until the CLI has a key ----
      Column {
        id: setupColumn
        visible: !root.configured
        width: parent.width
        spacing: Style.spacing.md

        Text {
          textFormat: Text.PlainText
          text: strings.t("setup.title")
          color: root.fg
          font.family: root.fontFamily
          font.pixelSize: Style.font.subtitle
          font.bold: true
        }
        Text {
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.Wrap
          text: strings.t("setup.intro")
          color: Qt.darker(root.fg, 1.2)
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
        }
        Item {
          width: parent.width
          height: Math.max(addressField.height, pairButton.height)

          TextField {
            id: addressField
            anchors.left: parent.left
            anchors.right: pairButton.left
            anchors.rightMargin: Style.spacing.md
            anchors.verticalCenter: parent.verticalCenter
            placeholderText: strings.t("setup.address")
            foreground: root.fg
            font.family: root.fontFamily
            enabled: !root.pairingBusy
            Keys.onReturnPressed: root.startSetup(addressField.text)
            Keys.onEnterPressed: root.startSetup(addressField.text)
          }
          Button {
            id: pairButton
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: root.pairingBusy ? strings.t("setup.cancel") : strings.t("setup.pair")
            bordered: true
            foreground: root.fg
            background: root.bg
            fontFamily: root.fontFamily
            onClicked: root.pairingBusy ? root.cancelSetup() : root.startSetup(addressField.text)
          }
        }
        Text {
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.Wrap
          visible: text !== ""
          text: {
            switch (root.setupPhase) {
            case "discovering": return strings.t("setup.discovering")
            case "button": return strings.t("setup.button").arg(root.setupFound).arg(Commons.I18n.formatNumber(root.setupWait))
            case "failed": return root.setupNote
            }
            return ""
          }
          color: root.setupPhase === "failed" ? Commons.Color.urgent : root.fg
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: root.setupPhase === "button"
        }
        Text {
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.Wrap
          text: strings.t("setup.hint")
          color: Qt.darker(root.fg, 1.4)
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        id: column
        visible: root.configured
        width: parent.width
        spacing: Style.spacing.md

        // ---- Title, hex readout, swatch ----
        Item {
          width: parent.width
          height: Math.max(roomPicker.height, swatchBox.height)

          // Which room the picker drives; the list comes from the bridge.
          Dropdown {
            id: roomPicker
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            width: Style.space(150)
            showLabel: false
            rowHeight: Style.space(26)
            popupRowHeight: Style.space(26)
            foreground: root.fg
            fontFamily: root.fontFamily
            options: root.rooms.length ? root.rooms : [root.room]
            hasCursor: root.cursorActive && root.cursorSection === "room"
            onHovered: function(h) { if (h) root.pointAt("room", 0) }
            onChanged: function(v) { root.setRoom(v) }
            onPopupOpenChanged: {
              // A list that never arrived (the CLI was down) is fetched again on opening it.
              if (!popupOpen && root.opened) catcher.forceActiveFocus()
            }
            // selectCurrent() assigns value directly, which would break a plain binding.
            Binding { target: roomPicker; property: "value"; value: root.room }
          }

          Text {
            textFormat: Text.PlainText
            text: !root.linked ? strings.t(root.linkDown ? "daemon.down" : "connecting")
                  : root.unreachable ? strings.t("unreachable") : (root.reading ? strings.t("reading") : root.hex.toUpperCase())
            color: root.unreachable || (!root.linked && root.linkDown) ? Commons.Color.urgent : Qt.darker(root.fg, 1.4)
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
            // Bounded by the room picker and the swatch so a long status
            // never runs under the picker; the readout keeps hugging the swatch.
            anchors.left: roomPicker.right
            anchors.leftMargin: Style.spacing.md
            anchors.right: swatchBox.left
            anchors.rightMargin: Style.spacing.md
            anchors.verticalCenter: parent.verticalCenter
            horizontalAlignment: Text.AlignRight
            elide: Text.ElideRight
          }

          BrightnessWell {
            id: swatchBox
            width: Style.space(34)
            height: Style.space(20)
            tone: root.swatch
            level: root.brightnessLevel
            border.width: 1
            border.color: Util.alpha(root.fg, 0.35)
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter

            MouseArea {
              id: swatchDrag
              anchors.fill: parent
              cursorShape: drag.active ? Qt.ClosedHandCursor : Qt.OpenHandCursor
              drag.target: dragGhost
              drag.threshold: 4
              onPressed: catcher.beginDrag(swatchDrag, swatchBox, { kind: "swatch" })
              onReleased: dragGhost.Drag.drop()
            }
          }
        }

        // ---- Colour field (x = saturation, y = lightness) and hue strip ----
        Item {
          width: parent.width
          height: Style.space(150)

          Item {
            id: field
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.right: hueStrip.left
            anchors.rightMargin: Style.spacing.lg

            // HSL at l = 0.5 runs from mid grey to the pure hue left to right...
            Rectangle {
              anchors.fill: parent
              radius: Style.cornerRadius
              gradient: Gradient {
                orientation: Gradient.Horizontal
                GradientStop { position: 0; color: "#808080" }
                GradientStop { position: 1; color: root.pureHue }
              }
            }
            // ...and lightness fades the top half to white, the bottom to black.
            Rectangle {
              anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
              height: parent.height / 2
              radius: Style.cornerRadius
              gradient: Gradient {
                GradientStop { position: 0; color: "#ffffffff" }
                GradientStop { position: 1; color: "#00ffffff" }
              }
            }
            Rectangle {
              anchors.left: parent.left; anchors.right: parent.right; anchors.bottom: parent.bottom
              height: parent.height / 2
              radius: Style.cornerRadius
              gradient: Gradient {
                GradientStop { position: 0; color: "#00000000" }
                GradientStop { position: 1; color: "#ff000000" }
              }
            }
            Rectangle {
              anchors.fill: parent
              radius: Style.cornerRadius
              color: "transparent"
              border.width: 1
              border.color: Util.alpha(root.fg, 0.25)
            }

            Rectangle {
              x: root.sat * field.width - width / 2
              y: (1 - root.light) * field.height - height / 2
              width: Style.space(12); height: width; radius: width / 2
              color: "transparent"
              border.width: 2
              border.color: root.light > 0.55 ? "black" : "white"
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.CrossCursor
              function pick(mouse) {
                root.setHsl(root.hue, mouse.x / field.width, 1 - mouse.y / field.height)
              }
              onPressed: function(mouse) { root.cursorActive = false; root.beginEdit(); pick(mouse) }
              onPositionChanged: function(mouse) { if (pressed) pick(mouse) }
              onReleased: root.endEdit()
            }
          }

          Item {
            id: hueStrip
            width: Style.space(18)
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom

            Rectangle {
              anchors.fill: parent
              radius: Style.cornerRadius
              border.width: 1
              border.color: Util.alpha(root.fg, 0.25)
              gradient: Gradient {
                GradientStop { position: 0.000; color: "#ff0000" }
                GradientStop { position: 0.167; color: "#ffff00" }
                GradientStop { position: 0.333; color: "#00ff00" }
                GradientStop { position: 0.500; color: "#00ffff" }
                GradientStop { position: 0.667; color: "#0000ff" }
                GradientStop { position: 0.833; color: "#ff00ff" }
                GradientStop { position: 1.000; color: "#ff0000" }
              }
            }

            Rectangle {
              x: -2
              width: parent.width + 4
              height: Style.space(4)
              y: (root.hue / 360) * hueStrip.height - height / 2
              radius: 1
              color: "transparent"
              border.width: 2
              border.color: "white"
              Rectangle { anchors.fill: parent; anchors.margins: -1; radius: 2; color: "transparent"; border.width: 1; border.color: "black"; z: -1 }
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.CrossCursor
              function pick(mouse) { root.setHsl(Model.clamp(mouse.y / hueStrip.height, 0, 0.9999) * 360, root.sat, root.light) }
              onPressed: function(mouse) { root.cursorActive = false; root.beginEdit(); pick(mouse) }
              onPositionChanged: function(mouse) { if (pressed) pick(mouse) }
              onReleased: root.endEdit()
            }
          }
        }

        // ---- H / S / L and brightness sliders ----
        Repeater {
          model: [
            { key: "hue", max: 360, unit: "°", separator: false },
            { key: "saturation", max: 100, unit: "%", separator: false },
            { key: "lightness", max: 100, unit: "%", separator: false },
            { key: "brightness", max: 100, unit: "%", separator: true }
          ]

          delegate: Column {
            id: sliderRow
            required property var modelData
            required property int index
            width: column.width
            spacing: Style.spacing.xs

            readonly property real current: index === 0 ? root.hue
              : index === 1 ? root.sat * 100
              : index === 2 ? root.light * 100
              : root.brightnessLevel

            function apply(v) {
              if (index === 0) root.setHsl(v, root.sat, root.light)
              else if (index === 1) root.setHsl(root.hue, v / 100, root.light)
              else if (index === 2) root.setHsl(root.hue, root.sat, v / 100)
              else root.setBrightness(v)
            }

            PanelSeparator {
              visible: sliderRow.modelData.separator
              width: parent.width
              foreground: root.fg
            }

            Item {
              width: parent.width
              implicitHeight: Math.max(label.implicitHeight, readout.implicitHeight)

              PanelSectionHeader {
                id: label
                text: strings.t(sliderRow.modelData.key)
                foreground: root.fg
                fontFamily: root.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                id: readout
                textFormat: Text.PlainText
                text: Commons.I18n.formatNumber(Math.round(slider.dragging ? slider.liveValue : sliderRow.current)) + sliderRow.modelData.unit
                color: Qt.darker(root.fg, 1.4)
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                anchors.right: parent.right
                anchors.rightMargin: Style.space(6)
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            CursorSurface {
              width: parent.width
              height: slider.implicitHeight + Style.spacing.controlGap
              hasCursor: root.cursorActive && root.cursorSection === "slider" && root.cursorIndex === sliderRow.index
              foreground: root.fg
              outline: true

              PanelSlider {
                id: slider
                bar: root.bar
                anchors.fill: parent
                anchors.leftMargin: Style.space(6)
                anchors.rightMargin: Style.space(6)
                minimum: sliderRow.index === 3 ? 1 : 0
                maximum: sliderRow.modelData.max
                step: 1
                integer: true
                value: sliderRow.current
                fillColor: sliderRow.index === 0 ? root.pureHue : root.fg
                onMoved: function(v) { root.beginEdit(); sliderRow.apply(v) }
                onReleased: function(v) { root.beginEdit(); sliderRow.apply(v); root.endEdit() }
              }

              HoverHandler {
                onHoveredChanged: if (hovered) root.pointAt("slider", sliderRow.index)
              }
            }
          }
        }

        // ---- Power ----
        Item {
          width: parent.width
          implicitHeight: Math.max(powerHeader.implicitHeight, powerGroup.implicitHeight)

          PanelSectionHeader {
            id: powerHeader
            text: strings.t("power")
            foreground: root.fg
            fontFamily: root.fontFamily
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
          }

          // Two plain buttons rather than a ButtonGroup: the group paints
          // "this is the value" and "the cursor is here" alike, so stepping
          // between On and Off looked like flicker. Here the current state
          // is the filled chip and the cursor is a ring around a chip.
          Row {
            id: powerGroup
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.spacing.md

            Repeater {
              model: [
                { value: "on", label: strings.t("on"), icon: "\u{F06E8}" },
                { value: "off", label: strings.t("off"), icon: "\u{F0E4F}" }
              ]
              delegate: Item {
                id: powerChip
                required property var modelData
                required property int index
                readonly property bool isOn: modelData.value === "on"
                readonly property bool hasCursor: root.cursorActive && root.cursorSection === "power" && root.cursorIndex === index
                width: chip.implicitWidth
                height: chip.implicitHeight

                Rectangle {
                  anchors.fill: parent
                  anchors.margins: -3
                  radius: Style.cornerRadius + 3
                  color: "transparent"
                  border.width: 2
                  border.color: Commons.Color.accent
                  visible: powerChip.hasCursor
                }

                Button {
                  id: chip
                  text: powerChip.modelData.label
                  iconText: powerChip.modelData.icon
                  selected: root.lightsOn === powerChip.isOn
                  bordered: true
                  foreground: root.fg
                  background: root.bg
                  fontFamily: root.fontFamily
                  onClicked: root.setPower(powerChip.isOn)
                  onHovered: function(h) { if (h) root.pointAt("power", powerChip.index) }
                }
              }
            }
          }
        }

        // ---- Presets ----
        PanelSeparator { foreground: root.fg }

        Item {
          width: parent.width
          implicitHeight: Math.max(presetsHeader.implicitHeight, presetsHint.implicitHeight)

          PanelSectionHeader {
            id: presetsHeader
            text: strings.t("presets")
            foreground: root.fg
            fontFamily: root.fontFamily
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
          }

          Text {
            id: presetsHint
            textFormat: Text.PlainText
            text: strings.t("presets.hint")
            color: Qt.darker(root.fg, 1.6)
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            horizontalAlignment: Text.AlignRight
            anchors.left: presetsHeader.right
            anchors.leftMargin: Style.spacing.lg
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
          }
        }

        Grid {
          id: presetGrid
          columns: root.presetColumns
          spacing: Style.spacing.md
          width: parent.width
          readonly property int slotWidth: Math.floor((width - spacing * (columns - 1)) / columns)

          Repeater {
            model: root.presets.length

            delegate: Item {
              id: slot
              required property int index
              width: presetGrid.slotWidth
              height: Style.space(26)

              readonly property var preset: root.presetAt(index)
              readonly property bool filled: !!preset
              readonly property bool isDefault: index === 0
              readonly property bool selected: root.selectedPreset === index
              readonly property bool hasCursor: root.cursorActive && root.cursorSection === "preset" && root.cursorIndex === index
              // Only a drop that would do something lights the slot up.
              readonly property bool hot: drop.containsDrag && !isDefault
                && !(dragGhost.payload.kind === "preset" && dragGhost.payload.index === index)

              HoverHandler {
                id: slotHover
                onHoveredChanged: if (hovered) root.pointAt("preset", slot.index)
              }

              // Keyboard cursor ring, outside the swatch so the colour stays legible.
              Rectangle {
                anchors.fill: parent
                anchors.margins: -3
                radius: Style.cornerRadius + 3
                color: "transparent"
                border.width: 2
                border.color: Commons.Color.accent
                visible: slot.hasCursor
              }

              BrightnessWell {
                id: face
                anchors.fill: parent
                tone: slot.filled ? root.presetColor(slot.preset) : "transparent"
                level: slot.filled ? (slot.preset.b !== undefined ? slot.preset.b : -1) : 0
                color: slot.filled ? Util.alpha(tone, 0.22) : (slot.hot ? Util.alpha(root.fg, 0.12) : "transparent")
                border.width: slot.selected || slot.hot ? 2 : 1
                border.color: slot.hot ? Commons.Color.accent
                  : slot.selected ? root.fg
                  : Util.alpha(root.fg, slot.filled ? 0.35 : 0.3)
                scale: slot.hot ? 1.06 : 1
                // The slot being dragged fades so it reads as lifted.
                opacity: dragGhost.Drag.active && dragGhost.payload.kind === "preset" && dragGhost.payload.index === slot.index ? 0.35 : 1
                Behavior on scale { NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }

                // The preset's key, in the colour's inverse so it shows on any swatch;
                // a question mark while a dot waits for the key.
                Text {
                  readonly property string key: root.keyFor(slot.index)
                  readonly property bool awaiting: root.awaitingKey && root.awaitingSlot === slot.index
                  visible: slot.filled && (key !== "" || awaiting)
                  anchors.centerIn: parent
                  textFormat: Text.PlainText
                  text: awaiting ? "?" : key
                  color: slot.filled ? Qt.rgba(1 - face.tone.r, 1 - face.tone.g, 1 - face.tone.b, 1) : "transparent"
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.subtitle
                  font.bold: true
                }

                // An empty slot is an outline with a faint plus so it reads as a target.
                Text {
                  visible: !slot.filled
                  anchors.centerIn: parent
                  textFormat: Text.PlainText
                  text: "+"
                  color: Util.alpha(root.fg, 0.3)
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }
              }

              // Drop: the swatch saves here, another slot moves here.
              DropArea {
                id: drop
                anchors.fill: parent
                enabled: !slot.isDefault
                keys: ["scott.huelight/colour"]
                onDropped: function(event) {
                  var p = dragGhost.payload
                  event.accept()
                  if (p.kind === "swatch") root.storePreset(slot.index)
                  else if (p.kind === "preset") root.movePreset(p.index, slot.index)
                }
              }

              // Click picks a filled slot; a press that travels drags it.
              MouseArea {
                id: slotMouse
                anchors.fill: parent
                enabled: slot.filled
                cursorShape: drag.active ? Qt.ClosedHandCursor : Qt.PointingHandCursor
                drag.target: dragGhost
                drag.threshold: 4
                onPressed: catcher.beginDrag(slotMouse, slot, { kind: "preset", index: slot.index })
                onReleased: dragGhost.Drag.drop()
                onClicked: {
                  root.pointAt("preset", slot.index)
                  // The preset already showing is a no-op, unless the lights are off.
                  root.applyPreset(slot.index)
                }
              }

              PanelToolTip {
                visible: slot.isDefault && slotHover.hovered
                text: strings.t("preset.default")
                fontFamily: root.fontFamily
              }
            }
          }
        }

        // ---- Trash: drop a slot here to clear it ----
        Item {
          width: parent.width
          implicitHeight: trash.height

          // A bare trash can, no box: it tints when a slot is held over it.
          Item {
            id: trash
            readonly property bool armed: trashDrop.containsDrag && dragGhost.payload.kind === "preset" && dragGhost.payload.index > 0
            width: Style.space(36)
            height: Style.space(32)
            anchors.right: parent.right
            scale: armed ? 1.15 : 1
            Behavior on scale { NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }

            Text {
              anchors.centerIn: parent
              textFormat: Text.PlainText
              text: "\u{F01B4}"
              color: trash.armed ? Commons.Color.urgent : Util.alpha(root.fg, trashHover.hovered ? 0.9 : 0.6)
              font.family: root.fontFamily
              font.pixelSize: Style.font.display
            }

            HoverHandler { id: trashHover }

            DropArea {
              id: trashDrop
              anchors.fill: parent
              keys: ["scott.huelight/colour"]
              onDropped: function(event) {
                var p = dragGhost.payload
                if (p.kind !== "preset" || p.index <= 0) return
                event.accept()
                root.clearPreset(p.index)
              }
            }

            PanelToolTip {
              visible: trashHover.hovered
              text: strings.t("trash")
              fontFamily: root.fontFamily
            }
          }
        }
      }
    }
  }
}
