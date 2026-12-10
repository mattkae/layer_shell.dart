## 0.4.2

- **Fixed:** a layer-shell property set after the constructor — an exclusive
  zone, a margin, an anchor, the layer, the keyboard mode — could stay unsent
  for good. 0.4.1 maps the surface inside the constructor, so every such
  setting lands on a mapped surface, where gtk-layer-shell only queues it until
  the window's own surface is next committed; Flutter draws into a subsurface,
  so that commit may never come. A full-screen surface given an exclusive zone
  of -1 was left in the gap between the panels. Each setter now schedules a
  commit: one, in a microtask, for every change made in the same synchronous
  stretch, so a sequence of changes still reaches the compositor together.
  `tryForceCommit()` is only needed to send them sooner.

## 0.4.1

- **Fixed:** a `LayershellWindowController` was shown before the compositor
  had sized it, so its first frame briefly appeared at the wrong size.

## 0.4.0

- **Breaking:** `LayerShellWindow` is removed. Flutter `master` replaced its
  per-type window widgets (`DialogWindow`, `PopupWindow`, `TooltipWindow`,
  `SatelliteWindow`) with one `Window` widget that takes any
  `BaseWindowController` (flutter/flutter#196002), so a
  `LayershellWindowController` is mounted with `Window` like every other
  controller. `Window` is re-exported from this package; replace
  `LayerShellWindow(controller: c, child: w)` with
  `Window(controller: c, child: w)`.
- **Breaking:** the `PopupWindow` re-export is gone with the SDK widget; use
  `Window` for popups too.

## 0.3.0

Completes coverage of the layer-shell requests that `gtk-layer-shell` exposes.
Everything except the namespace can now be changed after the surface is mapped,
not just at construction.

- `LayershellWindowController` gains runtime `setLayer` / `layer`,
  `setAnchor` / `getAnchor` / `setAnchorEdges`,
  `setKeyboardMode` / `keyboardMode`, `setMonitor` / `monitor`, `namespace`,
  `enableAutoExclusiveZone` / `autoExclusiveZoneEnabled`,
  `setRespectClose` / `respectClose` (needs gtk-layer-shell 0.10), and the
  `zwlrLayerSurfaceHandle` escape hatch.
- New constructor arguments `namespace` (the `get_layer_surface` namespace, which
  compositors use in window rules) and `autoExclusiveZone`.
- **Fixed:** `LayershellWindowController` defaulted `keyboardMode` to
  `LayerShellKeyboardMode.onDemand`, so a surface took keyboard focus unless
  one was passed explicitly. The default is now
  `LayerShellKeyboardMode.none`.
- **Fixed:** passing `exclusiveZone` also called
  `gtk_layer_auto_exclusive_zone_enable()`, which the following
  `gtk_layer_set_exclusive_zone()` immediately undid. Automatic zones are now
  reachable through `autoExclusiveZone:` / `enableAutoExclusiveZone()` instead.
- New top-level `isLayerShellSupported()`, `layerShellProtocolVersion()` and
  `layerShellLibraryVersion()`.
- **Fixed:** Flutter `master` turned `BaseWindowControllerLinux` into an
  `abstract mixin class` carrying `setDecorated`, `setAppPaintable`,
  `setBackgroundColor`, `beginMoveDrag` and `beginResizeDrag`, which
  `LayershellWindowController` did not implement. It now no-ops all five — a
  layer-shell surface is placed and sized by its anchors, margins and the
  compositor's configure, and gtk-layer-shell already undecorates the windows
  it owns. They are spelled to compile against revisions predating the change
  as well.
- `set_exclusive_edge` (protocol version 5) remains unavailable: gtk-layer-shell
  0.10.0 has no wrapper for it. See the protocol coverage note in the README.

## 0.2.0

- `LayershellWindowController.isDestroyed`.
- Runtime `setMargin` / `getMargin` and `setExclusiveZone` / `exclusiveZone`.
- `tryForceCommit()`, which pushes queued layer-shell state to the compositor
  without waiting for the next GTK frame. Returns false on gtk-layer-shell
  older than 0.9.

## 0.1.0

- Initial extraction of layer-shell support from graceful-shell.
- Provides `LayershellWindowController`, `LayerShellWindow`, `listMonitors`,
  and the `GtkLayerShellLayer` / `GtkLayerShellEdge` /
  `GtkLayerShellKeyboardMode` enums.
