// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// This library builds on Flutter's experimental windowing APIs. Those APIs
// are private and Flutter will make breaking changes to them, even in patch
// versions. As a result this package cannot be published to pub.dev and must
// be consumed as a path or git dependency on the Flutter `master` channel with
// `flutter config --enable-windowing`.
//
// See: https://github.com/flutter/flutter/issues/30701.

// ignore_for_file: implementation_imports
// ignore_for_file: invalid_use_of_internal_member
// ignore_for_file: invalid_export_of_internal_element

import 'dart:async' show Timer, scheduleMicrotask;
import 'dart:ffi' as ffi;
import 'dart:ui' show Display, FlutterView;
import 'package:flutter/widgets.dart';
import 'package:flutter/src/foundation/_features.dart';
import 'package:flutter/src/widgets/_window.dart';
import 'package:flutter/src/widgets/_window_linux.dart';
import 'src/gtk.dart';

// Re-export the SDK windowing pieces used to open windows dynamically. These are
// `@internal` in Flutter and therefore not reachable through the public
// `package:flutter/widgets.dart`, so consumers (e.g. the example app) get them
// from here instead.
//
// `Window` is the one widget for every kind of window: it takes any
// `BaseWindowController`, a `LayershellWindowController` included, so this
// package has no widget of its own.
export 'package:flutter/src/widgets/_window.dart'
    show
        WindowManager,
        WindowRegistry,
        WindowEntry,
        WindowScope,
        Window,
        PopupWindowController,
        PopupWindowControllerDelegate;
export 'package:flutter/src/widgets/_window_positioner.dart'
    show
        WindowPositioner,
        WindowPositionerAnchor,
        WindowPositionerConstraintAdjustment;

/// The layer a shell surface is stacked on, from bottom to top.
typedef LayerShellLayer = GtkLayerShellLayer;

/// A screen edge a shell surface can be anchored to.
typedef LayerShellEdge = GtkLayerShellEdge;

/// How a shell surface interacts with keyboard input.
typedef LayerShellKeyboardMode = GtkLayerShellKeyboardMode;

const String _kWindowingDisabledErrorMessage = '''
Windowing APIs are not enabled.

Windowing APIs are currently experimental. Do not use windowing APIs in
production applications or plugins published to pub.dev.

To try experimental windowing APIs:
1. Switch to Flutter's main release channel.
2. Turn on the windowing feature flag.

See: https://github.com/flutter/flutter/issues/30701.
''';

bool _initialized = false;

/// Initializes layer-shell support and installs the windowing owner globally.
///
/// Call this once after `WidgetsFlutterBinding.ensureInitialized()` and before
/// creating any [LayershellWindowController].
void initLayerShell() {
  if (!isWindowingEnabled) {
    throw UnsupportedError(_kWindowingDisabledErrorMessage);
  }
  WidgetsBinding.instance.windowingOwner = ExtendedWindowingOwnerLinux();
  _initialized = true;
}

/// Returns the primary monitor's size in logical pixels.
Size getScreenSize() => GdkDisplay.getDefault().getMonitor(0).getGeometry();

/// Whether the current compositor advertises `zwlr_layer_shell_v1`.
///
/// Only meaningful once GTK is up and connected to the display, so call it
/// after [initLayerShell] rather than at the top of `main()`. Returns false on
/// X11 and on Wayland compositors without layer-shell support.
bool isLayerShellSupported() => layerShellIsSupported();

/// The version of `zwlr_layer_shell_v1` negotiated with the compositor, or 0
/// when it is unsupported.
///
/// Use this to gate version-dependent behaviour:
/// [LayerShellKeyboardMode.onDemand] needs 4, and `set_exclusive_edge` needs 5
/// (which this package cannot issue — see
/// [LayershellWindowController.zwlrLayerSurfaceHandle]).
int layerShellProtocolVersion() => layerShellGetProtocolVersion();

/// The version of the loaded gtk-layer-shell library, as `"major.minor.micro"`.
///
/// Useful when reporting bugs, and for the members that need a recent
/// gtk-layer-shell: [LayershellWindowController.tryForceCommit] needs 0.9 and
/// [LayershellWindowController.setRespectClose] needs 0.10.
String layerShellLibraryVersion() => '${layerShellGetMajorVersion()}'
    '.${layerShellGetMinorVersion()}'
    '.${layerShellGetMicroVersion()}';

/// Monitor information returned by [listMonitors].
class MonitorInfo {
  const MonitorInfo({
    required this.connector,
    required this.model,
    required this.manufacturer,
    required this.gdkMonitor,
    required this.position,
  });

  final String connector;
  final String model;
  final String manufacturer;
  final ffi.Pointer<ffi.NativeType> gdkMonitor;

  /// Top-left position of this monitor in logical pixels.
  final Offset position;

  @override
  String toString() =>
      'MonitorInfo(connector: $connector, model: $model, manufacturer: $manufacturer, position: $position)';
}

/// List all available monitors using GDK.
List<MonitorInfo> listMonitors() {
  final display = GdkDisplay.getDefault();
  final nMonitors = display.getNMonitors();
  final monitors = <MonitorInfo>[];

  for (var i = 0; i < nMonitors; i++) {
    final monitor = display.getMonitor(i);
    monitors.add(MonitorInfo(
      connector: monitor.getConnector(),
      model: monitor.getModel(),
      manufacturer: monitor.getManufacturer(),
      gdkMonitor: monitor.instance,
      position: monitor.getPosition(),
    ));
  }

  return monitors;
}

List<LayerShellEdge> anchorEdgesForPosition(String anchor) {
  switch (anchor) {
    case 'bottom':
      return [LayerShellEdge.bottom, LayerShellEdge.left, LayerShellEdge.right];
    case 'left':
      return [LayerShellEdge.left, LayerShellEdge.top, LayerShellEdge.bottom];
    case 'right':
      return [LayerShellEdge.right, LayerShellEdge.top, LayerShellEdge.bottom];
    default: // 'top'
      return [LayerShellEdge.top, LayerShellEdge.left, LayerShellEdge.right];
  }
}

LayerShellLayer layerFromString(String s) {
  switch (s) {
    case 'background':
      return LayerShellLayer.background;
    case 'bottom':
      return LayerShellLayer.bottom;
    case 'overlay':
      return LayerShellLayer.overlay;
    default: // 'top'
      return LayerShellLayer.top;
  }
}

/// A [WindowingOwnerLinux] that can also create gtk-layer-shell windows.
///
/// [initLayerShell] installs one of these as the global windowing owner. It
/// reuses the base owner's [LinuxWindowRegistrar] so that layer-shell windows are
/// registered alongside regular/dialog/popup windows and can be located by view
/// ID (for example when parenting a dialog or popup to a panel).
class ExtendedWindowingOwnerLinux extends WindowingOwnerLinux {
  /// Creates a layer-shell window controller and registers its native window
  /// and view with the owner's registrar.
  ///
  /// Mirrors how the base owner implements [WindowingOwner.createWindowController].
  ///
  /// [keyboardMode] defaults to [LayerShellKeyboardMode.none].
  LayershellWindowController createLayerShellWindowController({
    LayerShellLayer layer = LayerShellLayer.top,
    List<LayerShellEdge> anchorEdges = const [
      LayerShellEdge.top,
      LayerShellEdge.left,
      LayerShellEdge.right,
    ],
    LayerShellKeyboardMode keyboardMode = LayerShellKeyboardMode.none,
    int? width,
    int? height,
    int? exclusiveZone,
    bool autoExclusiveZone = false,
    ffi.Pointer<ffi.NativeType>? monitor,
    String? namespace,
  }) {
    final controller = LayershellWindowController._internal(
      owner: this,
      layer: layer,
      anchorEdges: anchorEdges,
      keyboardMode: keyboardMode,
      width: width,
      height: height,
      exclusiveZone: exclusiveZone,
      autoExclusiveZone: autoExclusiveZone,
      monitor: monitor,
      namespace: namespace,
    );
    registrar.register(
      viewId: controller.rootView.viewId,
      windowHandle: controller._window.instance.cast(),
      viewHandle: controller._view.instance.cast(),
    );
    return controller;
  }

  /// Removes a layer-shell window from the registrar. Called by
  /// [LayershellWindowController.destroy]; routed through the owner because the
  /// [registrar] is only accessible from within a [WindowingOwnerLinux] subclass.
  void _unregisterLayerShellWindow(int viewId) => registrar.unregister(viewId);
}

/// A Flutter window backed by a `zwlr_layer_surface_v1`.
///
/// **The surface is shown once it is sized and drawn, and not before.** Two
/// things have to happen first, in this order:
///
///  1. *The compositor gives it a size.* A layer surface's size comes from the
///     compositor's first `configure`, which answers the surface's first
///     commit — so that commit has to carry everything the client wants. The
///     constructor therefore does not map the window: it maps it in a
///     microtask, so whatever the caller sets in the same synchronous stretch
///     (an exclusive zone, margins, anchors) is part of the first commit, and
///     the first size the compositor sends is the final one.
///  2. *Flutter draws a frame at that size.* The view is attached only once
///     the size has arrived, so the engine's first frame is already the right
///     size; and until that frame has been presented, the window's own paints
///     are held back, so no buffer is attached and the compositor shows
///     nothing — no empty surface, and no exclusive zone moving other windows
///     aside for a panel that is not drawn yet. The window's first buffer and
///     Flutter's first frame then reach the screen in one commit. If no frame
///     comes within [firstFrameTimeout] the window is shown regardless, so a
///     view that never draws still appears.
///
/// Every layer-shell property except the namespace can also be changed later.
/// gtk-layer-shell only *queues* a change made after the surface is mapped,
/// until the window's own surface is next committed — which happens only when
/// GTK paints it, and Flutter draws into a subsurface of its own, so that can
/// be never. So once the surface is mapped every setter schedules a commit
/// itself: one, in a microtask, for all the changes made in the same
/// synchronous stretch, so a sequence of them reaches the compositor together
/// and none of the states in between is ever shown. Call [tryForceCommit] to
/// send what is queued at once instead.
///
/// The getters here read gtk-layer-shell's client-side record of what was
/// requested, not what the compositor has acknowledged. A compositor is free to
/// ignore a request — for instance to clamp an exclusive zone — and that will
/// not be visible through them. [contentSize] is the exception: it reports the
/// size the window actually has.
class LayershellWindowController extends WindowController
    implements BaseWindowControllerLinux {
  /// Create a new LayershellWindowController.
  ///
  /// [initLayerShell] must have been called first. This delegates to
  /// [ExtendedWindowingOwnerLinux.createLayerShellWindowController] so the
  /// window is always registered with the system.
  ///
  /// [namespace] is the `get_layer_surface` namespace argument, which
  /// compositors use to identify the surface's purpose (`"panel"`, `"notify"`,
  /// …) in rules and debug output. It is an argument to the request that
  /// creates the surface, so unlike the other properties here it cannot be
  /// changed afterwards.
  ///
  /// [exclusiveZone] and [autoExclusiveZone] are mutually exclusive: pass a
  /// zone to reserve exactly that many pixels, or set [autoExclusiveZone] to
  /// let gtk-layer-shell derive the zone from the window's own size along the
  /// anchored edge. An explicit [exclusiveZone] wins.
  ///
  /// [keyboardMode] defaults to [LayerShellKeyboardMode.none], so the surface
  /// takes no keyboard focus and does not steal it from the windows below it.
  /// Pass another mode, or call [setKeyboardMode], for a surface that needs
  /// keyboard input.
  factory LayershellWindowController({
    LayerShellLayer layer = LayerShellLayer.top,
    List<LayerShellEdge> anchorEdges = const [
      LayerShellEdge.top,
      LayerShellEdge.left,
      LayerShellEdge.right,
    ],
    LayerShellKeyboardMode keyboardMode = LayerShellKeyboardMode.none,
    int? width,
    int? height,
    int? exclusiveZone,
    bool autoExclusiveZone = false,
    ffi.Pointer<ffi.NativeType>? monitor,
    String? namespace,
  }) {
    if (!isWindowingEnabled) {
      throw UnsupportedError(_kWindowingDisabledErrorMessage);
    }
    final owner = WidgetsBinding.instance.windowingOwner;
    if (!_initialized || owner is! ExtendedWindowingOwnerLinux) {
      throw StateError(
          'initLayerShell() must be called before creating a LayershellWindowController.');
    }
    return owner.createLayerShellWindowController(
      layer: layer,
      anchorEdges: anchorEdges,
      keyboardMode: keyboardMode,
      width: width,
      height: height,
      exclusiveZone: exclusiveZone,
      autoExclusiveZone: autoExclusiveZone,
      monitor: monitor,
      namespace: namespace,
    );
  }

  // Modelled on Flutter's WindowControllerLinux, with the gtk-layer-shell
  // setup inserted *before* the window is realized. gtk_layer_init_for_window()
  // and every layer-shell property must be applied before realize()/present(),
  // which is why we drive window creation here rather than reusing the SDK's
  // regular controller (which realizes inside its own constructor).
  LayershellWindowController._internal({
    required ExtendedWindowingOwnerLinux owner,
    required LayerShellLayer layer,
    required List<LayerShellEdge> anchorEdges,
    required LayerShellKeyboardMode keyboardMode,
    int? width,
    int? height,
    int? exclusiveZone,
    bool autoExclusiveZone = false,
    ffi.Pointer<ffi.NativeType>? monitor,
    String? namespace,
  })  : _owner = owner,
        _window = GtkWindow(GtkWindowType.toplevel),
        super.empty() {
    _windowMonitor = FlWindowMonitor(
      _window,
      onConfigure: notifyListeners,
      onStateChanged: notifyListeners,
      onIsActiveNotify: notifyListeners,
      onTitleNotify: notifyListeners,
      onClose: () {},
      onDestroy: () {
        _destroyed = true;
        notifyListeners();
      },
    );

    // gtk-layer-shell requires init *before* the window is realized/mapped, so
    // apply every layer-shell setting before realize().
    _window.layerInitForWindow();
    if (namespace != null) {
      _window.layerSetNamespace(namespace);
    }
    if (monitor != null && monitor.address != 0) {
      _window.layerSetMonitor(monitor);
    }
    // Order matters: gtk_layer_set_exclusive_zone() turns auto mode back off,
    // so these two are alternatives rather than a sequence.
    if (exclusiveZone != null) {
      _window.layerSetExclusiveZone(exclusiveZone);
    } else if (autoExclusiveZone) {
      _window.layerAutoExclusiveZoneEnable();
    }
    for (final edge in anchorEdges) {
      _window.layerSetAnchor(edge, true);
    }
    _window.layerSetLayer(layer);
    _window.layerSetKeyboardMode(keyboardMode);
    _window.setSizeRequest(width ?? -1, height ?? -1);
    _window.setDefaultSize(width ?? -1, height ?? -1);
    _window.setAppPaintable(true);
    _window.realize();

    final engine = FlEngine.current();
    _view = FlView(engine);
    _view.setBackgroundColor('#00000000');
    final int viewId = _view.getId();
    rootView = WidgetsBinding.instance.platformDispatcher.views.firstWhere(
      (FlutterView view) => view.viewId == viewId,
    );

    _viewMonitor = FlViewMonitor(_view, onFirstFrame: _onFirstFrame);

    // Mapped once the caller has finished setting the surface up, so its first
    // commit carries all of it — see the class documentation.
    scheduleMicrotask(_map);
  }

  /// How long a new surface waits for its view's first frame before it is
  /// shown anyway.
  static const Duration firstFrameTimeout = Duration(seconds: 1);

  /// Maps the window and attaches the view, holding the window's paints back
  /// until the view has drawn.
  void _map() {
    if (_destroyed) return;

    // Frozen before the map, so nothing GTK paints — an empty, transparent
    // window — is attached or committed until Flutter's first frame is there
    // to go with it. The map itself is not a paint: gtk-layer-shell's initial
    // commit carries no buffer, and only asks the compositor for a size.
    if (!_firstFrameSeen) {
      _window.freezeUpdates();
      _frozen = true;
    }

    // gtk-layer-shell blocks in its map handler until the compositor's first
    // `configure` arrives, so the window has its final size when this returns.
    _window.present();
    _mapped = true;

    // Attached now, the view is allocated at that size, and the engine's first
    // frame is rendered at it.
    _view.show();
    _window.add(_view);
    // GTK picks a window's initial focus widget only while showing it, and
    // the window was shown empty, so the view has to take the focus itself —
    // or every key event goes to the window and none reaches Flutter.
    _view.grabFocus();

    if (_frozen) {
      _revealTimer = Timer(firstFrameTimeout, _reveal);
    }
  }

  void _onFirstFrame() {
    _firstFrameSeen = true;
    _reveal();
  }

  /// Lets the window paint and commit again: its first buffer goes out with
  /// the frame the view has presented.
  void _reveal() {
    _revealTimer?.cancel();
    _revealTimer = null;
    if (!_frozen || _destroyed) return;
    _frozen = false;
    _window.thawUpdates();
    _window.queueDraw();
  }

  final ExtendedWindowingOwnerLinux _owner;
  final GtkWindow _window;
  late final FlView _view;
  late final FlViewMonitor _viewMonitor;
  late final FlWindowMonitor _windowMonitor;
  bool _destroyed = false;

  /// Whether [_map] has run: the compositor knows about the surface, so a
  /// change to it has to be committed to reach it.
  bool _mapped = false;

  /// Whether the window's paints are being held back for the first frame.
  bool _frozen = false;

  /// Whether the view has presented a frame.
  bool _firstFrameSeen = false;

  /// Shows the window if the first frame is too long coming.
  Timer? _revealTimer;

  /// Whether a commit is already scheduled for the changes made so far.
  bool _commitScheduled = false;

  /// Sends the layer-shell state the setters have queued, once the code that
  /// set it has finished — see the class documentation.
  ///
  /// A microtask rather than a commit per call, because a compositor acts on
  /// each commit: releasing an anchor and taking it back (to make it drop a
  /// size it remembers) must arrive as one, or the surface is shown
  /// unanchored for a frame.
  void _scheduleCommit() {
    // Before the map every setting is part of the first commit anyway.
    if (!_mapped || _commitScheduled) return;
    _commitScheduled = true;
    scheduleMicrotask(() {
      _commitScheduled = false;
      if (_destroyed) return;
      tryForceCommit();
    });
  }

  @override
  Size get contentSize => _window.getSize();

  @override
  void destroy() {
    if (_destroyed) return;
    _revealTimer?.cancel();
    _revealTimer = null;
    _viewMonitor.close();
    _viewMonitor.unref();
    _window.destroy();
    _windowMonitor.close();
    _windowMonitor.unref();
    _destroyed = true;
    _owner._unregisterLayerShellWindow(rootView.viewId);
  }

  @override
  bool get isActivated => _window.isActive();

  @override
  void setSize(Size size) =>
      _window.resize(size.width.toInt(), size.height.toInt());

  /// Sets the distance between this surface and [edge], in surface-local
  /// coordinates. Has no effect on an edge the surface is not anchored to.
  ///
  /// Unlike `gtk_layer_init_for_window()`, this is legal at any point in the
  /// window's life, so a client can move a surface after it is mapped.
  ///
  /// The compositor folds the anchored edge's margin into the exclusive zone —
  /// per wlr-layer-shell's `set_margin`, "the exclusive zone includes the
  /// margin" — so a panel that floats itself off an edge does *not* also need
  /// to grow its own zone to keep other windows out of the gap.
  void setMargin(LayerShellEdge edge, int margin) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _window.layerSetMargin(edge, margin);
    _scheduleCommit();
  }

  /// Returns the margin currently set for [edge].
  int getMargin(LayerShellEdge edge) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetMargin(edge);
  }

  /// Reserves [zone] px measured from the anchored edge.
  ///
  /// A positive value asks the compositor to keep other windows out of that
  /// strip. Zero asks to be moved clear of other surfaces' exclusive zones,
  /// and -1 asks to be left where it is and stretched to the edges it is
  /// anchored to. Also turns off automatic exclusive zone calculation.
  void setExclusiveZone(int zone) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _window.layerSetExclusiveZone(zone);
    _scheduleCommit();
  }

  /// Returns the exclusive zone currently set, whether manually or
  /// automatically.
  int get exclusiveZone {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetExclusiveZone();
  }

  /// Pushes queued layer-shell state to the compositor now.
  ///
  /// The setters already schedule a commit for the end of the code that calls
  /// them, so this is only needed where the change has to reach the compositor
  /// before that — ahead of something else sent in the same stretch. Before
  /// the surface is mapped it does nothing: everything set by then is part of
  /// the first commit.
  ///
  /// Returns false when the loaded gtk-layer-shell predates 0.9 and has no
  /// `gtk_layer_try_force_commit`; the change then rides the next frame.
  bool tryForceCommit() {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    if (!_mapped) return true;
    try {
      _window.layerTryForceCommit();
      return true;
    } on ArgumentError {
      // Symbol lookups in this package are lazily-resolved top-level finals, so
      // a symbol missing from the loaded library throws on first use here
      // rather than at load time.
      return false;
    }
  }

  /// Moves this surface to [layer].
  ///
  /// Per wlr-layer-shell's `set_layer`, the change takes effect on the next
  /// commit; whether the surface keeps keyboard focus across the move is up to
  /// the compositor, and an `exclusive` keyboard mode only applies on the top
  /// and overlay layers.
  ///
  /// Requires protocol version 2; see [layerShellProtocolVersion].
  void setLayer(LayerShellLayer newLayer) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _window.layerSetLayer(newLayer);
    _scheduleCommit();
  }

  /// The layer this surface is currently on.
  LayerShellLayer get layer {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetLayer();
  }

  /// Anchors this surface to [edge], or releases it when [anchorToEdge] is
  /// false.
  ///
  /// Anchoring to two opposite edges stretches the surface between them and
  /// makes its size along that axis compositor-controlled; anchoring to none
  /// centers it. Changing anchors at runtime therefore usually produces a
  /// `configure` with a new size.
  void setAnchor(LayerShellEdge edge, bool anchorToEdge) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _window.layerSetAnchor(edge, anchorToEdge);
    _scheduleCommit();
  }

  /// Whether this surface is anchored to [edge].
  bool getAnchor(LayerShellEdge edge) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetAnchor(edge);
  }

  /// Replaces the whole anchor set: every edge in [edges] is anchored and every
  /// other edge is released.
  ///
  /// The runtime equivalent of the constructor's `anchorEdges` argument.
  void setAnchorEdges(List<LayerShellEdge> edges) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    for (final edge in LayerShellEdge.values) {
      _window.layerSetAnchor(edge, edges.contains(edge));
    }
    _scheduleCommit();
  }

  /// Sets how this surface takes keyboard focus.
  ///
  /// [LayerShellKeyboardMode.onDemand] needs protocol version 4; older
  /// compositors fall back to the legacy on/off interactivity, so check
  /// [layerShellProtocolVersion] if the distinction matters.
  void setKeyboardMode(LayerShellKeyboardMode mode) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _window.layerSetKeyboardMode(mode);
    _scheduleCommit();
  }

  /// The keyboard mode currently set.
  LayerShellKeyboardMode get keyboardMode {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetKeyboardMode();
  }

  /// Moves this surface to [monitor], a `GdkMonitor*` such as
  /// [MonitorInfo.gdkMonitor].
  ///
  /// The output is an argument to `get_layer_surface`, so gtk-layer-shell
  /// implements this by tearing the surface down and recreating it on the new
  /// output. Expect the surface to be briefly unmapped.
  void setMonitor(ffi.Pointer<ffi.NativeType> monitor) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _window.layerSetMonitor(monitor);
  }

  /// The `GdkMonitor*` this surface is on, or `nullptr` when the compositor was
  /// left to choose.
  ffi.Pointer<ffi.NativeType> get monitor {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetMonitor();
  }

  /// The namespace this surface was created with.
  ///
  /// Fixed at construction — see the `namespace` argument of
  /// [LayershellWindowController.new].
  String get namespace {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetNamespace();
  }

  /// Lets gtk-layer-shell derive the exclusive zone from this window's own size
  /// along the edge it is anchored to, updating it as the window resizes.
  ///
  /// Mutually exclusive with [setExclusiveZone], which turns this back off.
  void enableAutoExclusiveZone() {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _window.layerAutoExclusiveZoneEnable();
    _scheduleCommit();
  }

  /// Whether the exclusive zone is being derived automatically.
  bool get autoExclusiveZoneEnabled {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerAutoExclusiveZoneIsEnabled();
  }

  /// Sets whether a compositor `closed` event is forwarded to GTK.
  ///
  /// wlr-layer-shell sends `closed` when the surface can no longer be shown —
  /// its output was unplugged, or the compositor is dismissing it. Since
  /// gtk-layer-shell 0.10 this is ignored by default; turning it on raises a
  /// GTK `delete-event`, which destroys the window unless something handles it,
  /// and that surfaces here as [isDestroyed].
  ///
  /// Requires gtk-layer-shell 0.10 or newer; throws [UnsupportedError]
  /// otherwise. See [layerShellLibraryVersion].
  void setRespectClose(bool respectClose) {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    _requireSymbol(
        'gtk_layer_set_respect_close', () => _window.layerSetRespectClose(respectClose));
  }

  /// Whether a compositor `closed` event is forwarded to GTK.
  ///
  /// Requires gtk-layer-shell 0.10 or newer; throws [UnsupportedError]
  /// otherwise.
  bool get respectClose {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _requireSymbol(
        'gtk_layer_get_respect_close', () => _window.layerGetRespectClose());
  }

  /// Runs [body], turning the [ArgumentError] a missing [symbol] raises into an
  /// [UnsupportedError] naming the loaded library version.
  ///
  /// Symbol lookups in this package are lazily-resolved top-level finals, so a
  /// symbol absent from the loaded gtk-layer-shell throws on first use rather
  /// than at load time.
  static T _requireSymbol<T>(String symbol, T Function() body) {
    try {
      return body();
    } on ArgumentError {
      throw UnsupportedError(
          'gtk-layer-shell ${layerShellLibraryVersion()} has no $symbol().');
    }
  }

  /// The raw `zwlr_layer_surface_v1` proxy backing this window.
  ///
  /// An escape hatch for requests gtk-layer-shell does not wrap — currently
  /// `set_exclusive_edge` (protocol version 5). Marshalling on this proxy
  /// bypasses gtk-layer-shell's cached state, so the getters on this class will
  /// not reflect anything sent that way.
  ///
  /// The proxy exists only once the surface is mapped, which is in a microtask
  /// after the constructor; before that this is `nullptr`.
  ffi.Pointer<ffi.NativeType> get zwlrLayerSurfaceHandle {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.layerGetZwlrLayerSurfaceV1();
  }

  /// Presents the window. Before the surface is mapped this does nothing: the
  /// map presents it, once the caller's setup is part of the first commit.
  @override
  void activate() {
    if (!_mapped || _destroyed) return;
    _window.present();
  }

  @override
  bool get isDestroyed => _destroyed;

  @override
  ffi.Pointer<ffi.Void> get windowHandle {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _window.instance.cast();
  }

  @override
  ffi.Pointer<ffi.Void> get flutterViewHandle {
    if (_destroyed) {
      throw StateError('Window has been destroyed.');
    }
    return _view.instance.cast();
  }

  // Layer-shell windows are compositor-managed — no-op these operations.

  @override
  bool get isFullscreen => false;

  @override
  bool get isMaximized => false;

  @override
  bool get isMinimized => false;

  @override
  void setConstraints(BoxConstraints constraints) {}

  @override
  void setFullscreen(bool fullscreen, {Display? display}) {}

  @override
  void setMaximized(bool maximized) {}

  @override
  void setMinimized(bool minimized) {}

  @override
  void setTitle(String title) {}

  @override
  String get title => '';

  /// Ignored: gtk-layer-shell calls `gtk_window_set_decorated(FALSE)` on its
  /// own windows, and a layer-shell surface has no titlebar to draw.
  // ignore: annotate_overrides
  void setDecorated(bool decorated) {}

  /// Ignored: the surface's background is whatever Flutter paints into it.
  // ignore: annotate_overrides
  void setAppPaintable(bool appPaintable) {}

  /// Ignored: the surface's background is whatever Flutter paints into it.
  // ignore: annotate_overrides
  void setBackgroundColor(Color color) {}

  /// Ignored: a layer-shell surface is placed by its anchors and margins, never
  /// by dragging it.
  // ignore: annotate_overrides
  void beginMoveDrag({
    required int button,
    int rootX = 0,
    int rootY = 0,
    int timestamp = 0,
  }) {}

  /// Ignored: a layer-shell surface is sized by its anchors and the
  /// compositor's configure, never by dragging its border.
  // ignore: annotate_overrides
  void beginResizeDrag({
    required Object edge,
    required int button,
    int rootX = 0,
    int rootY = 0,
    int timestamp = 0,
  }) {}
}
