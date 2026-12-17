import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'cursor.dart';
import 'enums.dart';
import 'http_auth.dart';

class HistoryChanged {
  final bool canGoBack;
  final bool canGoForward;
  const HistoryChanged(this.canGoBack, this.canGoForward);
}

class WebviewProcessFailure {
  final WebviewProcessFailedKind kind;
  final WebviewProcessFailedReason? reason;
  final int? exitCode;
  final String processDescription;

  const WebviewProcessFailure(
      {required this.kind,
      this.reason,
      this.exitCode,
      this.processDescription = ''});

  // The runtime updates separately from the SDK and can report newer values.
  factory WebviewProcessFailure._fromMap(Map<dynamic, dynamic> map) {
    const kinds = WebviewProcessFailedKind.values;
    const reasons = WebviewProcessFailedReason.values;
    final kind = map['kind'] as int;
    final reason = map['reason'] as int?;
    return WebviewProcessFailure(
      kind: kind < kinds.length
          ? kinds[kind]
          : WebviewProcessFailedKind.unknownProcessExited,
      reason:
          reason != null && reason < reasons.length ? reasons[reason] : null,
      exitCode: map['exitCode'] as int?,
      processDescription: map['processDescription'] as String,
    );
  }
}

typedef PermissionRequestedDelegate
    = FutureOr<WebviewPermissionDecision> Function(
        String url, WebviewPermissionKind permissionKind, bool isUserInitiated);

typedef ScriptID = String;

/// Attempts to translate a button constant such as [kPrimaryMouseButton]
/// to a [PointerButton]
PointerButton getButton(int value) {
  switch (value) {
    case kPrimaryMouseButton:
      return PointerButton.primary;
    case kSecondaryMouseButton:
      return PointerButton.secondary;
    case kTertiaryButton:
      return PointerButton.tertiary;
    default:
      return PointerButton.none;
  }
}

const String _pluginChannelPrefix = 'io.jns.webview.win';
const MethodChannel _pluginChannel = MethodChannel(_pluginChannelPrefix);

class WebviewValue {
  const WebviewValue({
    required this.isInitialized,
  });

  final bool isInitialized;

  WebviewValue copyWith({
    bool? isInitialized,
  }) {
    return WebviewValue(
      isInitialized: isInitialized ?? this.isInitialized,
    );
  }

  WebviewValue.uninitialized()
      : this(
          isInitialized: false,
        );
}

/// Controls a WebView and provides streams for various change events.
class WebviewController extends ValueNotifier<WebviewValue> {
  /// Explicitly initializes the underlying WebView environment
  /// using  an optional [browserExePath], an optional [userDataPath]
  /// and optional Chromium command line arguments [additionalArguments].
  ///
  /// The environment is shared between all WebviewController instances and
  /// can be initialized only once. Initialization must take place before any
  /// WebviewController is created/initialized.
  ///
  /// Throws [PlatformException] if the environment was initialized before.
  static Future<void> initializeEnvironment(
      {String? userDataPath,
      String? browserExePath,
      String? additionalArguments}) async {
    return _pluginChannel
        .invokeMethod('initializeEnvironment', <String, dynamic>{
      'userDataPath': userDataPath,
      'browserExePath': browserExePath,
      'additionalArguments': additionalArguments
    });
  }

  /// Get the browser version info including channel name if it is not the
  /// WebView2 Runtime.
  /// Returns [null] if the webview2 runtime is not installed.
  static Future<String?> getWebViewVersion() async {
    return _pluginChannel.invokeMethod<String>('getWebViewVersion');
  }

  late Completer<void> _creatingCompleter;
  int _textureId = 0;
  bool _isDisposed = false;
  bool _canGoBack = false;
  bool _canGoForward = false;
  String? _currentUrl;

  String? get currentUrl => _currentUrl;

  Future<void> get ready => _creatingCompleter.future;

  PermissionRequestedDelegate? _permissionRequested;

  /// Receives Basic and Digest challenges before the native prompt is shown.
  /// Complete each request with onProceed or onCancel; no handler cancels it.
  FutureOr<void> Function(WebviewHttpAuthRequest)? onHttpAuthRequest;

  /// Whether the initialized WebView2 instance supports authentication callbacks.
  bool get isHttpAuthSupported => _isHttpAuthSupported;
  bool _isHttpAuthSupported = false;

  Future<void> _onHttpAuthRequested(Map<dynamic, dynamic> args) async {
    final id = args['id'] as int;
    var completed = false;
    Future<void> complete([WebviewHttpAuthCredential? credential]) async {
      if (completed) return;
      completed = true;
      if (_isDisposed) return;
      await _methodChannel.invokeMethod('completeHttpAuth', {
        'id': id,
        if (credential != null) 'user': credential.user,
        if (credential != null) 'password': credential.password,
      });
    }

    final handler = onHttpAuthRequest;
    if (_isDisposed || handler == null) {
      await complete();
      return;
    }
    try {
      await handler(WebviewHttpAuthRequest(
        uri: Uri.parse(args['uri'] as String),
        challenge: args['challenge'] as String,
        onProceed: complete,
        onCancel: complete,
      ));
    } catch (_) {
      await complete();
    }
  }

  late MethodChannel _methodChannel;
  late EventChannel _eventChannel;
  StreamSubscription? _eventStreamSubscription;

  final StreamController<String> _urlStreamController =
      StreamController<String>();

  /// A stream reflecting the current URL.
  Stream<String> get url => _urlStreamController.stream;

  final StreamController<LoadingState> _loadingStateStreamController =
      StreamController<LoadingState>.broadcast();
  final StreamController<WebErrorStatus> _onLoadErrorStreamController =
      StreamController<WebErrorStatus>();

  /// A stream reflecting the current loading state.
  Stream<LoadingState> get loadingState => _loadingStateStreamController.stream;

  /// A stream reflecting the navigation error when navigation completed with an error.
  Stream<WebErrorStatus> get onLoadError => _onLoadErrorStreamController.stream;

  final StreamController<WebviewProcessFailure>
      _onProcessFailedStreamController =
      StreamController<WebviewProcessFailure>.broadcast();

  /// A stream reflecting failures of the WebView2 processes.
  ///
  /// After [WebviewProcessFailedKind.browserProcessExited] this controller is
  /// unusable. Dispose it and initialize a new one.
  Stream<WebviewProcessFailure> get onProcessFailed =>
      _onProcessFailedStreamController.stream;

  final StreamController<HistoryChanged> _historyChangedStreamController =
      StreamController<HistoryChanged>();

  /// A stream reflecting the current history state.
  Stream<HistoryChanged> get historyChanged =>
      _historyChangedStreamController.stream;

  final StreamController<String> _securityStateChangedStreamController =
      StreamController<String>();

  /// A stream reflecting the current security state.
  Stream<String> get securityStateChanged =>
      _securityStateChangedStreamController.stream;

  final StreamController<String> _titleStreamController =
      StreamController<String>();

  /// A stream reflecting the current document title.
  Stream<String> get title => _titleStreamController.stream;

  final StreamController<SystemMouseCursor> _cursorStreamController =
      StreamController<SystemMouseCursor>.broadcast();

  /// A stream reflecting the current cursor style.
  Stream<SystemMouseCursor> get _cursor => _cursorStreamController.stream;

  final StreamController<bool> _pointerLockedStreamController =
      StreamController<bool>.broadcast();

  Stream<bool> get _pointerLocked => _pointerLockedStreamController.stream;

  final StreamController<dynamic> _webMessageStreamController =
      StreamController<dynamic>();

  Stream<dynamic> get webMessage => _webMessageStreamController.stream;

  final StreamController<bool>
      _containsFullScreenElementChangedStreamController =
      StreamController<bool>.broadcast();

  /// A stream reflecting whether the document currently contains full-screen elements.
  Stream<bool> get containsFullScreenElementChanged =>
      _containsFullScreenElementChangedStreamController.stream;

  WebviewController() : super(WebviewValue.uninitialized());

  /// Initializes the underlying platform view.
  Future<void> initialize() async {
    if (_isDisposed) {
      return Future<void>.value();
    }
    _creatingCompleter = Completer<void>();
    try {
      final reply =
          await _pluginChannel.invokeMapMethod<String, dynamic>('initialize');

      _textureId = reply!['textureId'];
      _isHttpAuthSupported = reply['isHttpAuthSupported'] == true;
      _methodChannel = MethodChannel('$_pluginChannelPrefix/$_textureId');
      _eventChannel = EventChannel('$_pluginChannelPrefix/$_textureId/events');
      _eventStreamSubscription =
          _eventChannel.receiveBroadcastStream().listen((event) {
        final map = event as Map<dynamic, dynamic>;
        switch (map['type']) {
          case 'httpAuthRequested':
            unawaited(_onHttpAuthRequested(map['value'] as Map));
            break;
          case 'urlChanged':
            _currentUrl = map['value'];
            _urlStreamController.add(map['value']);
            break;
          case 'onLoadError':
            final value = WebErrorStatus.values[map['value']];
            _onLoadErrorStreamController.add(value);
            break;
          case 'loadingStateChanged':
            final value = LoadingState.values[map['value']];
            _loadingStateStreamController.add(value);
            break;
          case 'historyChanged':
            _canGoBack = map['value']['canGoBack'];
            _canGoForward = map['value']['canGoForward'];
            final value = HistoryChanged(
                map['value']['canGoBack'], map['value']['canGoForward']);
            _historyChangedStreamController.add(value);
            break;
          case 'securityStateChanged':
            _securityStateChangedStreamController.add(map['value']);
            break;
          case 'titleChanged':
            _titleStreamController.add(map['value']);
            break;
          case 'cursorChanged':
            _cursorStreamController.add(getCursorByName(map['value']));
            break;
          case 'webMessageReceived':
            try {
              final message = json.decode(map['value']);
              _webMessageStreamController.add(message);
            } catch (ex) {
              _webMessageStreamController.addError(ex);
            }
            break;
          case 'containsFullScreenElementChanged':
            _containsFullScreenElementChangedStreamController.add(map['value']);
            break;
          case 'processFailed':
            _onProcessFailedStreamController
                .add(WebviewProcessFailure._fromMap(map['value'] as Map));
            break;
          case 'pointerLockChanged':
            _pointerLockedStreamController.add(map['value'] as bool);
            break;
        }
      });

      _methodChannel.setMethodCallHandler((call) {
        if (call.method == 'permissionRequested') {
          return _onPermissionRequested(
              call.arguments as Map<dynamic, dynamic>);
        }

        throw MissingPluginException('Unknown method ${call.method}');
      });

      value = value.copyWith(isInitialized: true);
      _creatingCompleter.complete();
    } on PlatformException catch (e) {
      _creatingCompleter.completeError(e);
    }

    return _creatingCompleter.future;
  }

  Future<bool?> _onPermissionRequested(Map<dynamic, dynamic> args) async {
    if (_permissionRequested == null) {
      return null;
    }

    final url = args['url'] as String?;
    final permissionKindIndex = args['permissionKind'] as int?;
    final isUserInitiated = args['isUserInitiated'] as bool?;

    if (url != null && permissionKindIndex != null && isUserInitiated != null) {
      final permissionKind = WebviewPermissionKind.values[permissionKindIndex];
      final decision =
          await _permissionRequested!(url, permissionKind, isUserInitiated);

      switch (decision) {
        case WebviewPermissionDecision.allow:
          return true;
        case WebviewPermissionDecision.deny:
          return false;
        default:
          return null;
      }
    }

    return null;
  }

  @override
  Future<void> dispose() async {
    await _creatingCompleter.future;
    if (!_isDisposed) {
      _isDisposed = true;
      onHttpAuthRequest = null;
      await _eventStreamSubscription?.cancel();
      unawaited(_onProcessFailedStreamController.close());
      unawaited(_pointerLockedStreamController.close());
      await _pluginChannel.invokeMethod('dispose', _textureId);
    }
    super.dispose();
  }

  /// Loads the given [url].
  Future<void> loadUrl(String url) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('loadUrl', url);
  }

  /// Loads a document from the given string.
  Future<void> loadStringContent(String content) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('loadStringContent', content);
  }

  /// Reloads the current document.
  Future<void> reload() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('reload');
  }

  /// Stops all navigations and pending resource fetches.
  Future<void> stop() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('stop');
  }

  /// Navigates the WebView to the previous page in the navigation history.
  Future<void> goBack() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('goBack');
  }

  /// Navigates the WebView to the next page in the navigation history.
  Future<void> goForward() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('goForward');
  }

  /// Adds the provided JavaScript [script] to a list of scripts that should be run after the global
  /// object has been created, but before the HTML document has been parsed and before any
  /// other script included by the HTML document is run.
  ///
  /// Returns a [ScriptID] on success which can be used for [removeScriptToExecuteOnDocumentCreated].
  ///
  /// see https://docs.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2?view=webview2-1.0.1264.42#addscripttoexecuteondocumentcreated
  Future<ScriptID?> addScriptToExecuteOnDocumentCreated(String script) async {
    if (_isDisposed) {
      return null;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod<String?>(
        'addScriptToExecuteOnDocumentCreated', script);
  }

  /// Removes the script identified by [scriptId] from the list of registered scripts.
  ///
  /// see https://docs.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2?view=webview2-1.0.1264.42#removescripttoexecuteondocumentcreated
  Future<void> removeScriptToExecuteOnDocumentCreated(ScriptID scriptId) async {
    if (_isDisposed) {
      return null;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod(
        'removeScriptToExecuteOnDocumentCreated', scriptId);
  }

  /// Runs the JavaScript [script] in the current top-level document rendered in
  /// the WebView and returns its result.
  ///
  /// see https://docs.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2?view=webview2-1.0.1264.42#executescript
  Future<dynamic> executeScript(String script) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);

    final data = await _methodChannel.invokeMethod('executeScript', script);
    if (data == null) return null;
    return jsonDecode(data as String);
  }

  /// Posts the given JSON-formatted message to the current document.
  Future<void> postWebMessage(String message) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('postWebMessage', message);
  }

  /// Sets the user agent value.
  Future<void> setUserAgent(String userAgent) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('setUserAgent', userAgent);
  }

  /// Clears browser cookies.
  Future<void> clearCookies() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('clearCookies');
  }

  /// Clears browser cache.
  Future<void> clearCache() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('clearCache');
  }

  /// Toggles ignoring cache for each request. If true, cache will not be used.
  Future<void> setCacheDisabled(bool disabled) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('setCacheDisabled', disabled);
  }

  /// Opens the Browser DevTools in a separate window
  Future<void> openDevTools() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('openDevTools');
  }

  /// Sets the background color to the provided [color].
  ///
  /// Due to a limitation of the underlying WebView implementation,
  /// semi-transparent values are not supported.
  /// Any non-zero alpha value will be considered as opaque (0xff).
  Future<void> setBackgroundColor(Color color) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod(
        'setBackgroundColor', color.value.toSigned(32));
  }

  /// Sets the zoom factor.
  Future<void> setZoomFactor(double zoomFactor) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('setZoomFactor', zoomFactor);
  }

  /// Sets the [WebviewPopupWindowPolicy].
  Future<void> setPopupWindowPolicy(
      WebviewPopupWindowPolicy popupPolicy) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod(
        'setPopupWindowPolicy', popupPolicy.index);
  }

  /// Suspends the web view.
  Future<void> suspend() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('suspend');
  }

  /// Resumes the web view.
  Future<void> resume() async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('resume');
  }

  /// Adds a Virtual Host Name Mapping.
  ///
  /// Please refer to
  /// [Microsofts](https://docs.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2_3#setvirtualhostnametofoldermapping)
  /// documentation for more details.
  Future<void> addVirtualHostNameMapping(String hostName, String folderPath,
      WebviewHostResourceAccessKind accessKind) async {
    if (_isDisposed) {
      return;
    }

    return _methodChannel.invokeMethod(
        'setVirtualHostNameMapping', [hostName, folderPath, accessKind.index]);
  }

  /// Removes a Virtual Host Name Mapping.
  ///
  /// Please refer to
  /// [Microsofts](https://docs.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2_3#clearvirtualhostnametofoldermapping)
  /// documentation for more details.
  Future<void> removeVirtualHostNameMapping(String hostName) async {
    if (_isDisposed) {
      return;
    }
    return _methodChannel.invokeMethod('clearVirtualHostNameMapping', hostName);
  }

  /// Limits the number of frames per second to the given value.
  Future<void> setFpsLimit([int? maxFps = 0]) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('setFpsLimit', maxFps);
  }

  /// Sends a Pointer (Touch) update
  Future<void> _setPointerUpdate(WebviewPointerEventKind kind, int pointer,
      Offset position, double size, double pressure) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('setPointerUpdate',
        [pointer, kind.index, position.dx, position.dy, size, pressure]);
  }

  /// Moves the virtual cursor to [position].
  Future<void> _setCursorPos(Offset position) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel
        .invokeMethod('setCursorPos', [position.dx, position.dy]);
  }

  /// Indicates whether the specified [button] is currently down.
  Future<void> _setPointerButtonState(PointerButton button, bool isDown) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('setPointerButton',
        <String, dynamic>{'button': button.index, 'isDown': isDown});
  }

  /// Sets the horizontal and vertical scroll delta.
  Future<void> _setScrollDelta(double dx, double dy) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel.invokeMethod('setScrollDelta', [dx, dy]);
  }

  /// Sets the surface size to the provided [size].
  Future<void> _setSize(Size size, double scaleFactor) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel
        .invokeMethod('setSize', [size.width, size.height, scaleFactor]);
  }

  /// Moves the host window to the provided [position] in physical pixels,
  /// relative to the Flutter view.
  Future<void> _setPosition(Offset position) async {
    if (_isDisposed) {
      return;
    }
    assert(value.isInitialized);
    return _methodChannel
        .invokeMethod('setPosition', [position.dx, position.dy]);
  }

  bool canGoBack(){
    return _canGoBack;
  }

  bool canGoForward(){
    return _canGoForward;
  }
}

class Webview extends StatefulWidget {
  final WebviewController controller;
  final PermissionRequestedDelegate? permissionRequested;
  final double? width;
  final double? height;

  /// An optional scale factor. Defaults to [FlutterView.devicePixelRatio] for
  /// rendering in native resolution.
  /// Setting this to 1.0 will disable high-DPI support.
  /// This should only be needed to mimic old behavior before high-DPI support
  /// was available.
  final double? scaleFactor;

  /// The [FilterQuality] used for scaling the texture's contents.
  /// Defaults to [FilterQuality.none] as this renders in native resolution
  /// unless specifying a [scaleFactor].
  final FilterQuality filterQuality;

  const Webview(this.controller,
      {this.width,
      this.height,
      this.permissionRequested,
      this.scaleFactor,
      this.filterQuality = FilterQuality.none});

  @override
  _WebviewState createState() => _WebviewState();
}

class _WebviewState extends State<Webview> {
  final GlobalKey _key = GlobalKey();
  int _downButtons = 0;

  PointerDeviceKind _pointerKind = PointerDeviceKind.unknown;

  MouseCursor _cursor = SystemMouseCursors.basic;

  WebviewController get _controller => widget.controller;

  StreamSubscription? _cursorSubscription;
  StreamSubscription? _pointerLockSubscription;
  OverlayEntry? _pointerLockOverlay;

  Offset? _reportedPosition;
  double? _reportedPixelRatio;
  PointerEvent? _lastEvent;

  @override
  void initState() {
    super.initState();

    // TODO: Refactor callback and event handling and
    // remove this line
    _controller._permissionRequested = widget.permissionRequested;

    // Report initial surface size
    WidgetsBinding.instance.addPostFrameCallback((_) => _reportSurfaceSize());
    WidgetsBinding.instance.addPostFrameCallback(_reportPosition);

    _cursorSubscription = _controller._cursor.listen((cursor) {
      setState(() {
        _cursor = cursor;
      });
    });
    _pointerLockSubscription = _controller._pointerLocked
        .listen(_onPointerLockChanged, onDone: _removePointerLockOverlay);
  }

  @override
  Widget build(BuildContext context) {
    return (widget.height != null && widget.width != null)
        ? SizedBox(
            key: _key,
            width: widget.width,
            height: widget.height,
            child: _buildInner())
        : SizedBox.expand(key: _key, child: _buildInner());
  }

  Widget _buildInner() {
    return NotificationListener<SizeChangedLayoutNotification>(
        onNotification: (notification) {
          _reportSurfaceSize();
          return true;
        },
        child: SizeChangedLayoutNotifier(
            child: _controller.value.isInitialized
                ? _buildPointerListener(
                    child: MouseRegion(
                        cursor: _cursor,
                        child: Texture(
                          textureId: _controller._textureId,
                          filterQuality: widget.filterQuality,
                        )))
                : const SizedBox()));
  }

  Widget _buildPointerListener(
      {required Widget child,
      HitTestBehavior behavior = HitTestBehavior.deferToChild,
      bool ignoreTouch = false}) {
    // While locked, an event can reach both the lock layer and the webview.
    void Function(T) once<T extends PointerEvent>(void Function(T) handler) =>
        (ev) {
          final original = ev.original ?? ev;
          if (identical(original, _lastEvent)) return;
          if (ignoreTouch && ev.kind == PointerDeviceKind.touch) return;
          _lastEvent = original;
          handler(ev);
        };

    return Listener(
      behavior: behavior,
      onPointerHover: once((ev) {
        // ev.kind is for whatever reason not set to touch
        // even on touch input
        if (_pointerKind == PointerDeviceKind.touch) {
          // Ignoring hover events on touch for now
          return;
        }
        _controller._setCursorPos(_toLocal(ev));
      }),
      onPointerDown: once((ev) {
        _pointerKind = ev.kind;
        if (ev.kind == PointerDeviceKind.touch) {
          _controller._setPointerUpdate(WebviewPointerEventKind.down,
              ev.pointer, _toLocal(ev), ev.size, ev.pressure);
          return;
        }
        _reportButtons(ev.buttons);
      }),
      onPointerUp: once((ev) {
        _pointerKind = ev.kind;
        if (ev.kind == PointerDeviceKind.touch) {
          _controller._setPointerUpdate(WebviewPointerEventKind.up,
              ev.pointer, _toLocal(ev), ev.size, ev.pressure);
          return;
        }
        _reportButtons(0);
      }),
      onPointerCancel: once((ev) {
        _pointerKind = ev.kind;
        if (ev.kind == PointerDeviceKind.touch) return;
        _reportButtons(0);
      }),
      onPointerMove: once((ev) {
        _pointerKind = ev.kind;
        if (ev.kind == PointerDeviceKind.touch) {
          _controller._setPointerUpdate(WebviewPointerEventKind.update,
              ev.pointer, _toLocal(ev), ev.size, ev.pressure);
        } else {
          _controller._setCursorPos(_toLocal(ev));
          _reportButtons(ev.buttons);
        }
      }),
      onPointerSignal: once((signal) {
        if (signal is PointerScrollEvent) {
          if (_pointerLockOverlay != null) {
            GestureBinding.instance.pointerSignalResolver
                .register(signal, (_) {});
          }
          _controller._setScrollDelta(
              -signal.scrollDelta.dx, -signal.scrollDelta.dy);
        }
      }),
      onPointerPanZoomUpdate: once((signal) {
        if (signal.panDelta.dx.abs() > signal.panDelta.dy.abs()) {
          _controller._setScrollDelta(-signal.panDelta.dx, 0);
        } else {
          _controller._setScrollDelta(0, signal.panDelta.dy);
        }
      }),
      child: child,
    );
  }

  // The pointer lock overlay receives events for the whole view.
  Offset _toLocal(PointerEvent ev) {
    final box = _key.currentContext?.findRenderObject() as RenderBox?;
    return box == null ? ev.localPosition : box.globalToLocal(ev.position);
  }

  // As in a browser, the page that holds pointer lock gets all mouse input.
  void _onPointerLockChanged(bool locked) {
    _removePointerLockOverlay();
    if (!locked || !mounted) return;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    _pointerLockOverlay = OverlayEntry(
        builder: (_) => MouseRegion(
            cursor: SystemMouseCursors.none,
            hitTestBehavior: HitTestBehavior.translucent,
            // A hit test cannot let only touches through, so this claims the mouse.
            child: RawGestureDetector(
                behavior: HitTestBehavior.translucent,
                excludeFromSemantics: true,
                gestures: {
                  EagerGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                          EagerGestureRecognizer>(
                      () => EagerGestureRecognizer(
                          supportedDevices: {...PointerDeviceKind.values}
                            ..remove(PointerDeviceKind.touch)),
                      (_) {}),
                },
                child: _buildPointerListener(
                    behavior: HitTestBehavior.translucent,
                    ignoreTouch: true,
                    child: const SizedBox.expand()))));
    overlay.insert(_pointerLockOverlay!);
  }

  void _removePointerLockOverlay() {
    _pointerLockOverlay?.remove();
    _pointerLockOverlay?.dispose();
    _pointerLockOverlay = null;
  }

  // Flutter reports a button pressed while another one is held as a move event.
  void _reportButtons(int buttons) {
    final changed = buttons ^ _downButtons;
    _downButtons = buttons;
    for (final button in const [
      kPrimaryMouseButton,
      kSecondaryMouseButton,
      kTertiaryButton
    ]) {
      if (changed & button != 0) {
        _controller._setPointerButtonState(
            getButton(button), buttons & button != 0);
      }
    }
  }

  void _reportSurfaceSize() async {
    final box = _key.currentContext?.findRenderObject() as RenderBox?;
    if (box != null) {
      final pixelRatio = View.of(context).devicePixelRatio;
      _reportedPixelRatio = pixelRatio;
      await _controller.ready;
      unawaited(
          _controller._setSize(box.size, widget.scaleFactor ?? pixelRatio));
    }
  }

  // Runs after every frame, the widget can move without being resized.
  void _reportPosition(Duration _) {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback(_reportPosition);

    final box = _key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !_controller.value.isInitialized) {
      return;
    }
    final pixelRatio = View.of(context).devicePixelRatio;
    if (pixelRatio != _reportedPixelRatio) _reportSurfaceSize();
    final position = box.localToGlobal(Offset.zero) * pixelRatio;
    if (position == _reportedPosition) return;
    _reportedPosition = position;
    unawaited(_controller._setPosition(position));
  }

  @override
  void dispose() {
    _removePointerLockOverlay();
    super.dispose();
    _cursorSubscription?.cancel();
    _pointerLockSubscription?.cancel();
  }
}
