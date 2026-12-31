# huelight-panel

An Omarchy shell plugin: a Photoshop-style HSL colour picker for a Philips
Hue room, opened from the bar. It is a view of the huelight daemon
(github.com/scottwis/huelight, `huelight serve`), which owns the lights,
presets, keys, undo history and state file; the terminal picker `huelight`
is another view of the same daemon. The panel sends commands over the
daemon's socket (`$XDG_RUNTIME_DIR/huelight.sock`, newline-delimited JSON)
and draws the state the daemon publishes. It is connected while open, and
for a moment after an IPC command arrives while closed.

Files:

- `Panel.qml` — bar icon, the panel, the socket client, cursor and drag
  handling, IPC.
- `Model.js` — colour maths for the view (HSL/RGB/hex).
- `i18n/en.json` — strings.
- `manifest.json` — plugin id `scott.huelight`, bar widget entry point.

The package installs the plugin into Omarchy's own plugin directory,
`/usr/share/omarchy/shell/plugins/scott.huelight`, which the shell loads at
start; it depends on the `huelight` package for the daemon. For development,
link the checkout into the user plugin directory instead and reload the
shell:

    ln -s "$PWD" ~/.config/omarchy/plugins/scott.huelight
    omarchy-shell shell reloadPlugins

## First run

While the daemon has no bridge key, the panel shows a setup view in place of
the picker: Pair finds the bridge on the network (or takes an address typed
into the field) and runs `openhue setup`, which waits for the link button
and writes the key to the OpenHue CLI's configuration, which the daemon
reads; the panel then tells the daemon to reconnect. `omarchy-shell
scott.huelight setup` shows the view again to re-pair; `pair <address>` (or
`pair ""` for discovery) and `cancelPair` drive it.

## Versions

`MAJOR` and `MINOR` are set at the top of the Makefile. The Release workflow,
which runs on every push to `main`, packages and publishes a GitHub release
tagged `vMAJOR.MINOR.<run number>-<attempt>` with the Arch package attached,
then asks scottwis/packages to republish its repository. The PR workflow
validates the plugin and builds the package.
