import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webview_windows/webview_windows.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const plugin = MethodChannel('io.jns.webview.win');
  const webview = MethodChannel('io.jns.webview.win/1');
  const events = MethodChannel('io.jns.webview.win/1/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late WebviewController controller;
  late List<Object?> sizes;

  setUp(() async {
    sizes = [];
    messenger.setMockMethodCallHandler(
        plugin,
        (call) async => call.method == 'initialize'
            ? {'textureId': 1, 'isHttpAuthSupported': true}
            : null);
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(webview, (call) async {
      if (call.method == 'setSize') sizes.add(call.arguments);
      return null;
    });
    controller = WebviewController();
    await controller.initialize();
  });

  tearDown(() async {
    await controller.dispose();
    for (final channel in [plugin, webview, events]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  testWidgets('reports the size again when only the display scaling changes',
      (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 600);
    await tester.pumpWidget(Webview(controller));
    await tester.runAsync(pumpEventQueue);

    tester.view.devicePixelRatio = 1.5;
    tester.view.physicalSize = const Size(1200, 900);
    await tester.pump();
    await tester.runAsync(pumpEventQueue);

    expect(sizes, [
      [800, 600, 1],
      [800, 600, 1.5],
    ]);
  });
}
