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
// rows of preset swatches with a trash can. Every change goes to the room
// through the OpenHue CLI, debounced so a drag sends a few requests, not
// hundreds.
//
// Keyboard: j/k (or arrows) walk the sliders, the power buttons and the
// preset slots; h/l nudge a slider, move between On and Off, or step along
// the slots. Space or Enter picks a filled slot, saves the swatch into an
// empty one, or presses a power button. Delete clears a slot. Shift with an
// arrow swaps the slot under the cursor with its neighbour. Super+Z and
// Super+Y undo and redo: every gesture (a slider drag, a picked preset, a
// power press, a slot edit) is one step, recording colour, brightness, power
// and the presets together, and both stacks are kept on disk. Dot then a
// character gives the preset under the cursor (or the selected one) that
// character as its key, shown inside the slot; dot dot clears it; pressing
// the key toggles the preset on and back to the colour it replaced.
Panel {
  id: root
  moduleName: "scott.huelight"
  ipcTarget: "scott.huelight"
  // The panel answers its own IPC so it can add methods to open/close:
  //   omarchy-shell scott.huelight setHsl 275 100 25
  //   omarchy-shell scott.huelight setHex "#4b0082"
  //   omarchy-shell scott.huelight brightness 40
  //   omarchy-shell scott.huelight power off
  //   omarchy-shell scott.huelight state
  manageIpc: false

  // The room being controlled: the last one picked (kept in the state file
  // with the presets), else the plugin's "room" setting.
  property string room: String(setting("room", "Basement"))
  property var rooms: []

  // Each room has its own presets and keys; the ones for rooms not shown
  // wait in presetsByRoom (name -> { presets, defaultKey }).
  property var presetsByRoom: ({})

  // Changing rooms is one undo step.
  function setRoom(name) {
    name = String(name || "")
    if (!name || name === room) return
    edit(function() { switchRoom(name) })
    reading = true
    refresh(true)
  }

  // Shows another room's presets without saving or recording anything.
  function switchRoom(name) {
    var kept = presetsByRoom
    kept[room] = { presets: presets, defaultKey: defaultKey }
    presetsByRoom = kept
    enterRoom()   // sends the old room's pending edits first
    room = name
    var d = presetsByRoom[name] || {}
    presets = normalizePresets(Array.isArray(d.presets) ? d.presets : [])
    defaultKey = allowedKey(d.defaultKey) ? d.defaultKey : ""
    if (cursorSection === "preset") cursorIndex = Model.clamp(cursorIndex, 0, presets.length - 1)
  }

  // Edits of rooms left while a send was in flight, as {room, want}, sent
  // in order as sends end.
  property var parting: []

  // Leaving a room: its unsent edits go to it, now or after the send in
  // flight; what is shown stays until the new room is read, which the
  // caller asks for. Called while `room` is still the room being left.
  function enterRoom() {
    if (unsent()) {
      if (setProc.running) parting = parting.concat([{ room: room, want: want }])
      else send()
    }
    observed = lay(want, observed)
    want = {}
    editGen++
    // confirmedAt is kept: it guards the bridge's lag after the last send,
    // which a bounce back into that room must still respect.
    sendQueued = false
    sendRetries = 0
    selectedPreset = -1
    fullRead = true
    show()
  }

  function cleanRoomPresets(d) {
    if (!d || typeof d !== "object") d = {}
    return { presets: normalizePresets(Array.isArray(d.presets) ? d.presets.slice(0, 600) : []),
             defaultKey: allowedKey(d.defaultKey) ? d.defaultKey : "" }
  }

  // The bridge's room names, read once each time the panel opens.
  Process {
    id: roomsProc
    command: [root.openhue, "get", "room", "--json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "")
        // With no key the CLI prints "not configured yet" and exits 0: the
        // panel then shows the bridge setup instead of the picker.
        if (raw.indexOf("not configured") >= 0) { root.configured = false; return }
        var list
        try { list = JSON.parse(raw || "[]") } catch (e) { list = [] }
        if (!Array.isArray(list)) list = [list]
        if (list.length && !root.setupForced) root.configured = true
        var names = []
        for (var i = 0; i < list.length; i++) {
          var n = list[i] && typeof list[i].Name === "string" ? list[i].Name.slice(0, 64) : ""
          if (n && names.indexOf(n) < 0) names.push(n)
        }
        if (names.length) root.rooms = names
      }
    }
  }
  readonly property string home: Quickshell.env("HOME")
  readonly property string openhue: home + "/.local/bin/openhue"
  readonly property string stateDir: home + "/.local/state/scott.huelight"

  // ---- First run: pairing with the bridge ----
  // `openhue setup` finds the bridge (or takes --bridge), waits for the link
  // button and writes the key to the CLI's configuration, which is what this
  // panel, the knob scripts and the terminal picker all read.
  property bool configured: true
  property bool setupForced: false     // the setup was asked for while a key exists (re-pairing)
  property string setupPhase: "idle"   // idle | discovering | connecting | button | paired | failed
  property string setupNote: ""        // the failure, when setupPhase is "failed"
  property string setupFound: ""       // the address discovery reported

  function startSetup(address) {
    if (setupProc.running) return
    setupProc.ip = String(address || "").trim().slice(0, 64)
    setupNote = ""
    setupFound = ""
    setupPhase = setupProc.ip ? "connecting" : "discovering"
    setupProc.running = true
  }

  function cancelSetup() {
    if (!setupProc.running) return
    setupPhase = "idle"
    setupProc.running = false
  }

  function setupLine(line, fromStderr) {
    line = String(line || "").trim().slice(0, 200)
    if (!line) return
    var found = line.match(/Found Hue Bridge with IP '([^']{1,64})'/)
    if (found) { setupFound = found[1]; return }
    if (line.indexOf("Please push the button") >= 0) { setupPhase = "button"; return }
    if (line.indexOf("Successfully paired") >= 0) { setupPhase = "paired"; return }
    if (fromStderr || line.indexOf("[KO]") === 0) setupNote = line.replace(/^\[KO\]\s*/, "")
  }

  function setupExited(code) {
    setupTimeout.stop()
    if (setupPhase === "paired") {
      configured = true
      setupForced = false
      setupPhase = "idle"
      reading = true
      refresh(true)
      if (!roomsProc.running) roomsProc.running = true
      return
    }
    if (setupPhase === "idle") return   // cancelled
    setupPhase = "failed"
    if (!setupNote) setupNote = code === 0 ? strings.t("setup.noPair") : strings.t("setup.failed")
  }

  Process {
    id: setupProc
    property string ip: ""
    command: ip ? [root.openhue, "setup", "--bridge", ip] : [root.openhue, "setup"]
    stdout: SplitParser { onRead: function(line) { root.setupLine(line, false) } }
    stderr: SplitParser { onRead: function(line) { root.setupLine(line, true) } }
    property bool exited: false
    onRunningChanged: {
      if (running) { exited = false; setupTimeout.restart() }
      else if (!exited) { exited = true; root.setupExited(-1) }   // could not start openhue
    }
    onExited: function(code) { exited = true; root.setupExited(code) }
  }

  // The CLI waits for the button for ever; give up after the bridge's own
  // window has long passed.
  Timer {
    id: setupTimeout
    interval: 90000
    onTriggered: {
      if (!setupProc.running) return
      root.setupNote = strings.t("setup.timeout")
      root.setupPhase = "failed"
      setupProc.running = false
    }
  }

  property real hue: 30        // 0..360
  property real sat: 0.2       // 0..1
  property real light: 0.9     // 0..1
  property int brightnessLevel: 100
  property bool lightsOn: true
  property bool white: false   // the shown colour is the default preset's temperature, not an xy colour
  property bool reading: false
  property bool unreachable: false

  // The five above are what the panel shows: observed, the room as the
  // bridge last reported it, with want, the edits the bridge has not
  // confirmed, laid over it. Reads write observed, edits write want, and
  // only show() writes the shown values, so a read can never take an edit
  // away and an edit never has to guard against a read.
  property var observed: ({ hue: 30, sat: 0.2, light: 0.9, brightness: 100, on: true })
  property var want: ({})   // colour: {h, s, l}, brightness, on; whichever are set
  property int editGen: 0   // bumped by every edit

  function show() {
    // Colour and brightness waiting for the next On are moot once the lights
    // are on without them: an Off that failed, or something else turning them on.
    if (observed.on && want.on === undefined && (want.colour || want.brightness !== undefined)) want = {}
    var w = want, o = observed
    hue = w.colour ? w.colour.h : o.hue
    sat = w.colour ? w.colour.s : o.sat
    light = w.colour ? w.colour.l : o.light
    white = w.colour ? !!w.colour.white : !!o.white
    brightnessLevel = w.brightness !== undefined ? w.brightness : o.brightness
    lightsOn = w.on !== undefined ? w.on : o.on
  }
  function edited() { editGen++; show(); scheduleSendAfter(120) }
  function scheduleSendAfter(ms) { sendDebounce.interval = ms; sendDebounce.restart() }
  function wantEmpty() { return !want.colour && want.brightness === undefined && want.on === undefined }
  // Whether an edit has not been carried by a send yet; want alone does not
  // say, since it stays until the bridge confirms.
  function unsent() { return !wantEmpty() && editGen !== sentGen }
  // w without the fields q has set.
  function without(w, q) {
    var out = Object.assign({}, w)
    if (q.colour) delete out.colour
    if (q.brightness !== undefined) delete out.brightness
    if (q.on !== undefined) delete out.on
    return out
  }
  // The set fields of w over l.
  function lay(w, l) {
    var out = { hue: l.hue, sat: l.sat, light: l.light, white: !!l.white, brightness: l.brightness, on: l.on }
    if (w.colour) { out.hue = w.colour.h; out.sat = w.colour.s; out.light = w.colour.l; out.white = !!w.colour.white }
    if (w.brightness !== undefined) out.brightness = w.brightness
    if (w.on !== undefined) out.on = w.on
    return out
  }

  readonly property var rgb: Model.hslToRgb(hue, sat, light)
  readonly property color swatch: Qt.rgba(rgb.r, rgb.g, rgb.b, 1)
  readonly property string hex: Model.toHex(rgb)
  readonly property color pureHue: Qt.hsla(hue / 360, 1, 0.5, 1)
  readonly property color fg: bar ? bar.foreground : Commons.Color.popups.text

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
  readonly property color bg: bar ? bar.background : Commons.Color.popups.background
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ---- Colour, brightness and power ----
  // fromPreset: true keeps the preset selection the caller just made; any
  // other change re-derives it from the colour.
  // An edit turns the lights on, and supersedes a queued Off.
  function setHsl(h, s, l, fromPreset) {
    want = Object.assign({}, want, { colour: { h: ((h % 360) + 360) % 360, s: Model.clamp(s, 0, 1), l: Model.clamp(l, 0, 1) }, on: true })
    edited()
    if (fromPreset !== true) selectedPreset = findPreset(hue, sat, light)
  }

  function setBrightness(v, fromPreset) {
    want = Object.assign({}, want, { brightness: Math.round(Model.clamp(v, 1, 100)), on: true })
    edited()
    if (fromPreset !== true) selectedPreset = findPreset(hue, sat, light)
  }

  // Colour and brightness edits stay in want while off: shown, and sent with the next On.
  function setPower(on) {
    want = Object.assign({}, want, { on: on })
    edited()
  }

  function nudge(dx, big) {
    beginEdit()
    nudgeSettle.restart()
    if (cursorIndex === 0) setHsl(hue + dx * (big ? 10 : 1), sat, light)
    else if (cursorIndex === 1) setHsl(hue, sat + dx * (big ? 0.1 : 0.01), light)
    else if (cursorIndex === 2) setHsl(hue, sat, light + dx * (big ? 0.1 : 0.01))
    else setBrightness(brightnessLevel + dx * (big ? 10 : 1))
  }

  // ---- Presets ----
  // Slot 0 of the first row is Hue's default warm white and is neither saved
  // nor clearable; the rest live in presets.json with the undo and redo
  // stacks. There is always a free slot: a full grid grows a row, and an
  // empty row after the first goes away.
  readonly property int presetColumns: 6
  // A preset is a colour plus a brightness (b, 1-100). Presets saved before
  // brightness was part of them have no b and leave the brightness alone.
  readonly property var defaultPreset: ({ h: 39, s: 1, l: 0.74, b: 100, ct: 366 })
  property var presets: [null, null, null, null, null, null]
  property string defaultKey: ""
  property var undoStack: []
  property var redoStack: []
  readonly property int historyLimit: 50
  property int selectedPreset: -1

  FileView {
    id: presetsFile
    path: root.stateDir + "/presets.json"
    blockLoading: true
    atomicWrites: true
    printErrors: false
    // The terminal picker (huelight) shares this file; pick up what it writes.
    // Our own writes also trip the watcher, sometimes late and with the text
    // of the write before: those are skipped by time, and the rest are read
    // after a short pause so the file is settled.
    watchChanges: true
    onFileChanged: externalReload.restart()
  }

  property double lastSavedAt: 0

  Timer {
    id: externalReload
    interval: 300
    repeat: false
    onTriggered: {
      // Too soon after our own save to tell whose write this is, or a read
      // is under way: look again rather than drop a change the twin made.
      if (Date.now() - root.lastSavedAt < 1500 || rereadProc.running) { externalReload.restart(); return }
      rereadProc.running = true
    }
  }

  // FileView's reload can hand back the text from before the change, so an
  // outside edit is read fresh through cat.
  Process {
    id: rereadProc
    command: ["cat", root.stateDir + "/presets.json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.loadState(String(text || ""))
    }
  }

  function presetAt(i) { return i === 0 ? defaultPreset : (presets[i] || null) }

  function presetColor(p) { return Qt.hsla(p.h / 360, p.s, p.l, 1) }

  // Matches against the current brightness too, when the preset has one.
  function samePreset(p, h, s, l) {
    if (!p) return false
    if (p.b !== undefined && Math.abs(p.b - brightnessLevel) > 1) return false
    var dh = Math.abs(p.h - h); dh = Math.min(dh, 360 - dh)
    return (dh <= 1.5 || p.s < 0.02) && Math.abs(p.s - s) <= 0.015 && Math.abs(p.l - l) <= 0.015
  }

  function findPreset(h, s, l) {
    for (var i = 0; i < presets.length; i++) if (samePreset(presetAt(i), h, s, l)) return i
    return -1
  }

  function cleanPreset(p) {
    if (!(p && isFinite(p.h) && isFinite(p.s) && isFinite(p.l))) return null
    var out = { h: Model.clamp(Number(p.h), 0, 360), s: Model.clamp(Number(p.s), 0, 1), l: Model.clamp(Number(p.l), 0, 1) }
    if (allowedKey(p.key)) out.key = String(p.key)
    if (isFinite(p.b)) out.b = Math.round(Model.clamp(Number(p.b), 1, 100))
    return out
  }

  // ---- Preset keys ----
  // One printable character; space and the dot itself are the only exceptions.
  // The key hook below sees keys before the panel's catcher, so letters the
  // catcher would otherwise read as vim arrows (h j k l x) work as keys too.
  function allowedKey(t) {
    if (typeof t !== "string" || t.length !== 1) return false
    return !/\s/.test(t) && t !== "."
  }

  function keyFor(i) { return i === 0 ? defaultKey : ((presets[i] && presets[i].key) || "") }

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
  // only, so it leaves wherever it was before.
  function assignKey(i, key) {
    if (i < 0 || i >= presets.length || !presetAt(i)) return
    if (key !== "" && !allowedKey(key)) return
    var next = presets.slice()
    var nextDefault = defaultKey
    for (var j = 1; j < next.length; j++) {
      if (!next[j]) continue
      var p = { h: next[j].h, s: next[j].s, l: next[j].l }
      if (next[j].b !== undefined) p.b = next[j].b
      var k = next[j].key || ""
      if (k === key) k = ""
      if (j === i) k = key
      if (k) p.key = k
      next[j] = p
    }
    if (nextDefault === key) nextDefault = ""
    if (i === 0) nextDefault = key
    commitPresets(next, nextDefault)
  }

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

  // A preset key applies its preset; pressing it again changes nothing.
  function toggleByKey(key) {
    var i = slotForKey(key)
    if (i < 0) return false
    pointAt("preset", i)
    // The key of the preset already showing is a no-op, unless the lights
    // are off: then it turns them on with that preset, as a click would.
    if (selectedPreset !== i || !lightsOn) edit(function() { applyPreset(i) })
    return true
  }

  function normalizePresets(list) {
    var cols = presetColumns
    var out = []
    // Keep the first row and every later row that still holds something.
    for (var start = 0; start < Math.max(list.length, cols); start += cols) {
      var row = []
      var used = false
      for (var i = start; i < start + cols; i++) {
        var p = i === 0 ? null : cleanPreset(list[i])
        row.push(p)
        if (p) used = true
      }
      if (start === 0 || used) out = out.concat(row)
    }
    // Always leave somewhere to drop the next colour.
    var free = false
    for (var j = 1; j < out.length; j++) if (!out[j]) { free = true; break }
    if (!free) for (var k = 0; k < cols; k++) out.push(null)
    return out
  }

  // ---- History: snapshots of room, colour, brightness, power and presets ----
  function snapshot() {
    var snap = { room: room, presets: presets, defaultKey: defaultKey, h: hue, s: sat, l: light, brightness: brightnessLevel, on: lightsOn }
    if (white) snap.white = true
    return snap
  }

  function cleanSnapshot(entry) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) return null
    var snap = { presets: normalizePresets(Array.isArray(entry.presets) ? entry.presets : []) }
    if (isFinite(entry.h) && isFinite(entry.s) && isFinite(entry.l)) {
      snap.h = Model.clamp(Number(entry.h), 0, 360); snap.s = Model.clamp(Number(entry.s), 0, 1); snap.l = Model.clamp(Number(entry.l), 0, 1)
      if (entry.white) snap.white = true
    }
    if (isFinite(entry.brightness)) snap.brightness = Math.round(Model.clamp(Number(entry.brightness), 1, 100))
    if (entry.on !== undefined) snap.on = !!entry.on
    if (entry.defaultKey !== undefined) snap.defaultKey = allowedKey(entry.defaultKey) ? entry.defaultKey : ""
    if (typeof entry.room === "string" && entry.room) snap.room = entry.room.slice(0, 64)
    return snap
  }

  function cleanStack(stack) {
    if (!Array.isArray(stack)) return []
    return stack.slice(-historyLimit).map(cleanSnapshot).filter(function(e) { return !!e })
  }

  function loadState(text) {
    if (text === undefined) text = String(presetsFile.text() || "")
    var data = {}
    try { data = JSON.parse(text || "{}") } catch (e) { data = {} }
    if (!data || typeof data !== "object" || Array.isArray(data)) data = {}
    var nextRoom = (typeof data.room === "string" && data.room) ? data.room.slice(0, 64) : room
    var byRoom = (data.rooms && typeof data.rooms === "object" && !Array.isArray(data.rooms)) ? data.rooms : null
    var kept = {}
    var count = 0
    if (byRoom) for (var k in byRoom) {
      if (k === nextRoom || count++ >= 64) continue
      kept[String(k).slice(0, 64)] = cleanRoomPresets(byRoom[k])
    }
    presetsByRoom = kept
    var cur = cleanRoomPresets(byRoom && byRoom[nextRoom] ? byRoom[nextRoom] : {})
    presets = cur.presets
    defaultKey = cur.defaultKey
    undoStack = cleanStack(data.undo)
    redoStack = cleanStack(data.redo)
    if (nextRoom !== room) {
      enterRoom()   // sends the old room's pending edits first
      room = nextRoom
      if (opened) { reading = true; refresh(true) }
    }
    selectedPreset = findPreset(hue, sat, light)
    if (cursorSection === "preset") cursorIndex = Model.clamp(cursorIndex, 0, presets.length - 1)
  }

  function saveState() {
    lastSavedAt = Date.now()
    var byRoom = {}
    for (var k in presetsByRoom) byRoom[k] = presetsByRoom[k]
    byRoom[room] = { presets: presets, defaultKey: defaultKey }
    presetsFile.setText(JSON.stringify({ room: room, rooms: byRoom, undo: undoStack, redo: redoStack }) + "\n")
  }

  // A gesture brackets its changes with beginEdit/endEdit: the state from
  // before it becomes one undo step, however many values it touched.
  property var editBase: null

  function beginEdit() { if (!editBase) editBase = snapshot() }

  function endEdit() {
    if (!editBase) return
    var before = editBase
    editBase = null
    if (JSON.stringify(before) === JSON.stringify(snapshot())) return
    undoStack = undoStack.concat([before]).slice(-historyLimit)
    redoStack = []
    saveState()
  }

  function edit(change) { endEdit(); beginEdit(); change(); endEdit() }   // a settling nudge is its own step

  // Keyboard nudges arrive one keypress at a time; a pause closes the step.
  Timer {
    id: nudgeSettle
    interval: 700
    repeat: false
    onTriggered: root.endEdit()
  }

  function applySnapshot(snap) {
    if (typeof snap.room === "string" && snap.room && snap.room !== room) {
      switchRoom(snap.room)
      presets = normalizePresets(snap.presets || presets)
      if (snap.defaultKey !== undefined) defaultKey = snap.defaultKey
      reading = true
      refresh(true)
      return
    }
    presets = normalizePresets(snap.presets || presets)
    if (snap.defaultKey !== undefined) defaultKey = snap.defaultKey
    // An off step keeps its colour and brightness too: shown now, and sent
    // when the lights next go on.
    var on = snap.on === undefined ? lightsOn : snap.on
    var w = { on: on }
    if (snap.h !== undefined) w.colour = { h: snap.h, s: snap.s, l: snap.l, white: !!snap.white }
    if (snap.brightness !== undefined) w.brightness = snap.brightness
    want = w
    edited()
    selectedPreset = findPreset(hue, sat, light)
    if (cursorSection === "preset") cursorIndex = Model.clamp(cursorIndex, 0, presets.length - 1)
  }

  function undo() {
    if (undoStack.length === 0) return false
    nudgeSettle.stop(); endEdit()
    var snap = undoStack[undoStack.length - 1]
    redoStack = redoStack.concat([snapshot()]).slice(-historyLimit)
    undoStack = undoStack.slice(0, -1)
    applySnapshot(snap)
    saveState()
    return true
  }

  function redo() {
    if (redoStack.length === 0) return false
    nudgeSettle.stop(); endEdit()
    var snap = redoStack[redoStack.length - 1]
    undoStack = undoStack.concat([snapshot()]).slice(-historyLimit)
    redoStack = redoStack.slice(0, -1)
    applySnapshot(snap)
    saveState()
    return true
  }

  // Every slot edit goes through here, so each one is a step on the stack.
  function commitPresets(next, nextDefaultKey) {
    edit(function() {
      if (nextDefaultKey !== undefined) defaultKey = nextDefaultKey
      presets = normalizePresets(next)
      selectedPreset = findPreset(hue, sat, light)
      if (cursorSection === "preset") cursorIndex = Model.clamp(cursorIndex, 0, presets.length - 1)
    })
    saveState()
  }

  function storePreset(i) {
    if (i <= 0 || i >= presets.length) return
    var next = presets.slice()
    next[i] = { h: Math.round(hue * 10) / 10, s: Math.round(sat * 1000) / 1000, l: Math.round(light * 1000) / 1000,
                b: brightnessLevel, key: (presets[i] && presets[i].key) || undefined }
    commitPresets(next)
    var at = indexOfPreset(next[i], i)
    if (at >= 0) selectedPreset = at   // the slot just stored, not the first with this colour
  }

  function clearPreset(i) {
    if (i <= 0 || i >= presets.length || !presets[i]) return
    var next = presets.slice()
    next[i] = null
    commitPresets(next)
  }

  // Drag a slot onto another: the two swap, so a drop on a filled slot never
  // loses a colour. The default slot can be copied from but not written to.
  function movePreset(from, to) {
    if (to <= 0 || to >= presets.length || from === to || from < 0 || from >= presets.length) return
    var next = presets.slice()
    if (from === 0) {
      next[to] = { h: defaultPreset.h, s: defaultPreset.s, l: defaultPreset.l, b: defaultPreset.b }
    } else {
      if (!next[from]) return null
      var moved = next[from]
      next[from] = next[to]
      next[to] = moved
    }
    var put = next[to]
    commitPresets(next)
    return put
  }

  function applyPreset(i) {
    var p = presetAt(i)
    if (!p) return
    setHsl(p.h, p.s, p.l, true)
    // The default preset is a colour temperature, whatever is selected by
    // send time; the mode travels with the colour edit itself.
    if (i === 0) want = Object.assign({}, want, { colour: Object.assign({}, want.colour, { white: true }) })
    if (p.b !== undefined) setBrightness(p.b, true)
    selectedPreset = i
  }

  Component.onCompleted: loadState()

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
    if (!cursorActive || cursorSection !== "preset") return
    var from = cursorIndex
    if (from <= 0 || !presets[from]) return
    var to = dx !== 0 ? from + dx : from + dy * presetColumns
    if (to <= 0 || to >= presets.length) return
    var moved = movePreset(from, to)
    var at = moved ? indexOfPreset(moved, to) : -1   // rows left empty are dropped
    cursorIndex = at >= 0 ? at : Model.clamp(to, 0, presets.length - 1)
  }

  // Where a preset put at slot `at` landed: commits drop empty rows, so it
  // is at `at` or above it. -1 if gone.
  function indexOfPreset(p, at) {
    for (var i = Math.min(at, presets.length - 1); i >= 1; i--) {
      var q = presets[i]
      if (q && q.h === p.h && q.s === p.s && q.l === p.l && q.b === p.b && (q.key || "") === (p.key || "")) return i
    }
    return -1
  }

  function activateCursor() {
    if (!cursorActive) return
    // roomPicker lives inside the panel's loaded content, out of this scope.
    if (cursorSection === "room") { if (panel.loadedContent && panel.loadedContent.toggleRoom) panel.loadedContent.toggleRoom() }
    else if (cursorSection === "power") edit(function() { setPower(cursorIndex === 0) })
    else if (cursorSection === "preset") {
      if (presetAt(cursorIndex)) { if (selectedPreset !== cursorIndex || !lightsOn) edit(function() { applyPreset(cursorIndex) }) }
      else storePreset(cursorIndex)
    }
  }

  function deleteAtCursor() {
    if (cursorActive && cursorSection === "preset") clearPreset(cursorIndex)
  }

  // ---- Sending to the bridge: one request in flight, the latest wins. ----
  property bool sendQueued: false
  property var sent: ({})           // what the in-flight send carries
  property int sentGen: 0           // editGen when it was sent
  property string sentRoom: ""
  property var lastArgs: []         // the last command sent, for the state() IPC
  property int writeGen: 0          // bumped when a send completes; a read begun before that is stale
  property double confirmedAt: 0    // when the bridge last confirmed a send
  property int sendRetries: 0       // failed attempts at the current want
  property string sendErr: ""       // what openhue wrote to stderr during the send
  readonly property int sendSpacing: 250     // ms between consecutive sends: the bridge rate-limits writes
  readonly property int sendRetryDelay: 500  // ms before the one retry of a failed send
  // How long after a confirmed send a read may still report the state from
  // before it; such reads are discarded.
  readonly property int settleAfterSend: 1500

  Timer {
    id: sendDebounce
    interval: 120
    repeat: false
    onTriggered: root.send()
  }

  // send carries want to the bridge. want stays until the bridge confirms
  // it, so what is shown never falls back to the old state in between.
  // Off goes alone: colour and brightness with it would turn the lights
  // back on, so they stay in want for the next On.
  function send() {
    if (!unsent()) return
    if (setProc.running) { sendQueued = true; return }
    sentGen = editGen
    sendTo(room, want)
  }

  // Starts a send of w to a room. The caller records what it means for
  // want: for the room shown that is sentGen, for a room left nothing.
  function sendTo(toRoom, w) {
    var carried = w
    var args = [openhue, "set", "room", toRoom]
    if (w.on === false) {
      args.push("--off")
      carried = { on: false }
    } else {
      args.push("--on")
      if (w.colour) {
        // The default preset is a real colour temperature, not an RGB guess at one.
        if (w.colour.white) args.push("--temperature", String(defaultPreset.ct))
        else args.push("--rgb", Model.toHex(Model.hslToRgb(w.colour.h, w.colour.s, w.colour.l)))
      }
      if (w.brightness !== undefined) args.push("--brightness", String(w.brightness))
    }
    sent = carried; sentRoom = toRoom
    lastArgs = args.slice(1)
    sendErr = ""
    setProc.exited = false
    setProc.command = args
    setProc.running = true
  }

  // The bridge's answer to a send. On success it now has what was sent, so
  // observed takes it, and want is clear unless an edit came in meanwhile,
  // in which case the queued send carries it all.
  // openhue reports a rejected write on stderr with exit 0, so stderr counts.
  function confirmSend(code) {
    var ok = code === 0 && sendErr === ""
    unreachable = !ok
    if (!ok) {
      // The bridge did not take it; nothing on it changed. With nothing
      // edited since, try once more after a pause, then drop what was sent
      // so the display shows what the bridge has. An edit made since is
      // carried by the queued send; another room's edits are not touched.
      if (sentRoom === room && editGen === sentGen) {
        if (sendRetries < 1) { sendRetries++; editGen++; scheduleSendAfter(sendRetryDelay); return }
        sendRetries = 0
        want = without(want, sent)
        show()
        selectedPreset = findPreset(hue, sat, light)   // the preset it tried is not on
      }
      return
    }
    writeGen++
    confirmedAt = Date.now()
    sendRetries = 0
    if (sentRoom !== room) return
    observed = lay(sent, observed)
    if (editGen === sentGen) want = without(want, sent)
    show()
  }

  Process {
    id: setProc
    property bool exited: false   // a start that fails changes running without exiting
    stdout: StdioCollector { waitForEnd: true }
    stderr: SplitParser { onRead: function(line) { if (String(line).trim()) root.sendErr = String(line).trim() } }
    function finished(code) {
      exited = true
      root.confirmSend(code)
      if (root.parting.length) {
        // A room left while a send was out still has edits to send.
        var e = root.parting[0]
        root.parting = root.parting.slice(1)
        Qt.callLater(function() { root.sendTo(e.room, e.want) })
        return
      }
      // Paced, and deferred so it runs after both exit signals.
      if (root.sendQueued) { root.sendQueued = false; root.scheduleSendAfter(root.sendSpacing) }
    }
    onExited: function(code) { finished(code) }
    onRunningChanged: if (!running && !exited) finished(-1)
  }

  // ---- Reading the room: fully when the panel opens, lightly while it stays open ----
  property bool fullRead: true

  Process {
    id: stateProc
    property string readRoom: ""   // the room this read was started for
    property bool full: false      // whether its colour is wanted
    property int gen: 0            // root.writeGen when it began
    property double startedAt: 0
    property bool ok: false        // this run produced a reading
    command: [root.home + "/.local/bin/hue-room-state", readRoom]
    // A full read asked for while this one was out, or a reply for a room
    // the picker has since left, is followed by a read of the current room;
    // after a failure (or a start that failed) only after the settle time,
    // so a bridge that is down is not hammered.
    onRunningChanged: if (!running && root.fullRead && root.opened && !rereadTimer.running) {
      if (ok) root.refresh(true); else rereadTimer.restart()
    }
    stdout: StdioCollector {
      waitForEnd: true
      // A reading writes only observed, so it can never take an edit away,
      // and only when it describes the room as it is now: no send confirmed
      // since it began, and begun after the bridge had time to reflect the
      // last one. What is shown follows through show().
      onStreamFinished: {
        if (stateProc.readRoom !== root.room) { root.fullRead = true; stateProc.ok = true; return }
        root.reading = false
        var state = null
        try { state = JSON.parse(String(text || "null")) } catch (e) { state = null }
        // Empty or malformed output (openhue unconfigured, jq missing) is
        // not a reading that says the lights are off.
        if (!state || state.error || typeof state.on !== "boolean") { root.unreachable = true; return }
        stateProc.ok = true
        root.unreachable = false
        var current = stateProc.gen === root.writeGen
          && (root.confirmedAt === 0 || stateProc.startedAt > root.confirmedAt + root.settleAfterSend)
        if (!current) { if (root.fullRead) rereadTimer.restart(); return }
        var o = root.observed
        o = { hue: o.hue, sat: o.sat, light: o.light, white: !!o.white, brightness: o.brightness, on: !!state.on }
        var level = Math.round(Number(state.brightness) || 0)
        if (level > 0) o.brightness = Model.clamp(level, 1, 100)
        if (stateProc.full) {
          var mirek = Number(state.mirek)
          if (mirek > 0 && Math.abs(mirek - root.defaultPreset.ct) <= 5) {
            // The lights are at the default preset's temperature: show its
            // colour exactly, whatever xy the bridge renders it as.
            o.hue = root.defaultPreset.h; o.sat = root.defaultPreset.s; o.light = root.defaultPreset.l; o.white = true
          } else if (state.x !== null && state.x !== undefined && state.y) {
            var c = Model.xyBriToRgb(Number(state.x), Number(state.y), 1)
            var hsl = Model.rgbToHsl(c.r, c.g, c.b)
            // The bridge's gamut moves a colour a little on the way back; a
            // reading that is just observed's own round trip is not a change,
            // and keeping observed exact stops the sliders drifting.
            if (o.white || !Model.sameColour(hsl.h, hsl.s, hsl.l, Model.roundTrip(o.hue, o.sat, o.light))) {
              o.hue = hsl.h; o.sat = hsl.s; o.light = hsl.l; o.white = false
            }
          }
          root.fullRead = false   // the colour is current, or the room has none
        }
        root.observed = o
        var before = [root.hue, root.sat, root.light, root.brightnessLevel, root.lightsOn].join()
        root.show()
        // Presets match on brightness too, so a change made elsewhere can
        // select or deselect one.
        if ([root.hue, root.sat, root.light, root.brightnessLevel, root.lightsOn].join() !== before || (stateProc.full && root.selectedPreset < 0))
          root.selectedPreset = root.findPreset(root.hue, root.sat, root.light)
      }
    }
  }

  // A dropped full read is tried again once sends have settled.
  Timer {
    id: rereadTimer
    interval: root.settleAfterSend
    repeat: false
    onTriggered: if (root.fullRead && root.opened) root.refresh(true)
  }

  function refresh(full) {
    fullRead = fullRead || !!full
    if (stateProc.running) return   // the next read, below, picks fullRead up
    stateProc.readRoom = room
    stateProc.full = fullRead
    stateProc.gen = writeGen
    stateProc.startedAt = Date.now()
    stateProc.ok = false
    stateProc.running = true
  }

  onOpenedChanged: {
    cursorActive = false
    cursorSection = "slider"
    cursorIndex = 0
    awaitingKey = false
    awaitingSlot = -1
    if (opened) {
      reading = true
      refresh(true)
      if (!roomsProc.running) roomsProc.running = true
      if (!configured) {
        // A failure from last time is not news; start the view clean.
        if (!setupProc.running && setupPhase === "failed") { setupPhase = "idle"; setupNote = "" }
        // The content is built lazily on the first open; focus after it exists.
        Qt.callLater(function() { if (root.opened && !root.configured && panel.loadedContent && panel.loadedContent.focusAddress) panel.loadedContent.focusAddress() })
      }
    } else if (setupForced && !setupProc.running) {
      // Closing abandons a re-pair that was asked for; the key still works.
      setupForced = false
      configured = true
    }
  }

  Timer {
    interval: 5000
    running: root.opened
    repeat: true
    property int polls: 0
    onTriggered: { polls++; root.refresh(polls % 6 === 0) }   // colour too every half minute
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
        undo: root.undoStack.length, redo: root.redoStack.length,
        configured: root.configured, setup: root.setupPhase, lastSend: root.lastArgs, want: root.want, white: root.white, rev: 7,
        roomList: !!(panel.loadedContent && panel.loadedContent.roomListOpen && panel.loadedContent.roomListOpen()) })
    }
    // Keyboard navigation, for scripted tests: `cursor 0 -1` is Up, `activate` is Enter.
    function cursor(dx: string, dy: string): string { root.moveCursor(parseInt(dx, 10) || 0, parseInt(dy, 10) || 0, false); return root.cursorActive ? root.cursorSection + ":" + root.cursorIndex : "off" }
    function activate(): string { root.activateCursor(); return root.cursorSection + ":" + root.cursorIndex }
    // `setup` shows the bridge setup (for a re-pair or a look at it); `pair`
    // starts pairing, with an address or by discovery.
    function setup(): string { root.setupForced = true; root.configured = false; return "setup" }
    function pair(address: string): string { root.setupForced = true; root.configured = false; root.startSetup(address); return root.setupPhase }
    function cancelPair(): string { root.cancelSetup(); return root.setupPhase }
    function setRoom(name: string): string { root.setRoom(name); return root.room }
    function rooms(): string { return JSON.stringify(root.rooms) }
    function setHsl(h: string, s: string, l: string): string {
      var hv = Number(h), sv = Number(s), lv = Number(l)
      if (isNaN(hv) || isNaN(sv) || isNaN(lv)) return "error: setHsl <0-360> <0-100> <0-100>"
      root.edit(function() { root.setHsl(hv, sv / 100, lv / 100) })
      return root.hex
    }
    function setHex(hex: string): string {
      var m = /^#?([0-9a-fA-F]{6})$/.exec(String(hex || "").trim())
      if (!m) return "error: setHex #rrggbb"
      var n = parseInt(m[1], 16)
      var c = Model.rgbToHsl(((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255)
      root.edit(function() { root.setHsl(c.h, c.s, c.l) })
      return root.hex
    }
    function brightness(level: string): string {
      var v = Number(level)
      if (isNaN(v)) return "error: brightness <1-100>"
      root.edit(function() { root.setBrightness(v) })
      return String(root.brightnessLevel)
    }
    function power(onOff: string): string {
      var s = String(onOff || "").toLowerCase()
      if (s !== "on" && s !== "off" && s !== "toggle") return "error: power on|off|toggle"
      root.edit(function() { root.setPower(s === "toggle" ? !root.lightsOn : s === "on") })
      return root.lightsOn ? "on" : "off"
    }
    // Presets, by slot index (0 is the fixed default).
    function savePreset(slot: string): string { root.storePreset(parseInt(slot, 10)); return JSON.stringify(root.presets) }
    function clearPreset(slot: string): string { root.clearPreset(parseInt(slot, 10)); return JSON.stringify(root.presets) }
    function movePreset(from: string, to: string): string { root.movePreset(parseInt(from, 10), parseInt(to, 10)); return JSON.stringify(root.presets) }
    function applyPreset(slot: string): string { root.edit(function() { root.applyPreset(parseInt(slot, 10)) }); return root.hex }
    function presets(): string { return JSON.stringify(root.presets) }
    // Presses a preset key as the keyboard would.
    function pressKey(k: string): string { return root.toggleByKey(String(k || "")) ? String(root.selectedPreset) : "no preset for that key" }
    function setKey(slot: string, key: string): string { root.assignKey(parseInt(slot, 10), String(key || "")); return JSON.stringify(root.presets.map(function(p, i) { return root.keyFor(i) })) }
    function undo(): string { return root.undo() ? JSON.stringify(root.presets) : "nothing to undo" }
    function redo(): string { return root.redo() ? JSON.stringify(root.presets) : "nothing to redo" }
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
          if (root.allowedKey(event.text) && root.toggleByKey(event.text)) { event.accepted = true; return }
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
            enabled: !setupProc.running
            Keys.onReturnPressed: root.startSetup(addressField.text)
            Keys.onEnterPressed: root.startSetup(addressField.text)
          }
          Button {
            id: pairButton
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: setupProc.running ? strings.t("setup.cancel") : strings.t("setup.pair")
            bordered: true
            foreground: root.fg
            background: root.bg
            fontFamily: root.fontFamily
            onClicked: setupProc.running ? root.cancelSetup() : root.startSetup(addressField.text)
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
            case "connecting": return strings.t("setup.connecting").arg(setupProc.ip)
            case "button": return strings.t("setup.button").arg(root.setupFound || setupProc.ip)
            case "paired": return strings.t("setup.paired")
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
              if (popupOpen && root.rooms.length === 0 && !roomsProc.running) roomsProc.running = true
              if (!popupOpen && root.opened) catcher.forceActiveFocus()
            }
            // selectCurrent() assigns value directly, which would break a plain binding.
            Binding { target: roomPicker; property: "value"; value: root.room }
          }

          Text {
            textFormat: Text.PlainText
            text: root.unreachable ? strings.t("unreachable") : (root.reading ? strings.t("reading") : root.hex.toUpperCase())
            color: root.unreachable ? Commons.Color.urgent : Qt.darker(root.fg, 1.4)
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
                  onClicked: root.edit(function() { root.setPower(powerChip.isOn) })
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
                  if (root.selectedPreset !== slot.index || !root.lightsOn) root.edit(function() { root.applyPreset(slot.index) })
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
