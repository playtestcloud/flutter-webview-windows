import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webview_windows/webview_windows.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const plugin = MethodChannel('io.jns.webview.win');
  const webview = MethodChannel('io.jns.webview.win/1');
  const events = MethodChannel('io.jns.webview.win/1/events');
  const position = Offset(100, 100);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late WebviewController controller;
  late List<(PointerButton, bool)> buttonStates;
  late TestPointer mouse;

  setUp(() async {
    buttonStates = [];
    mouse = TestPointer(1, PointerDeviceKind.mouse);
    messenger.setMockMethodCallHandler(
        plugin,
        (call) async => call.method == 'initialize'
            ? {'textureId': 1, 'isHttpAuthSupported': true}
            : null);
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(webview, (call) async {
      if (call.method == 'setPointerButton') {
        final arguments = call.arguments as Map;
        buttonStates.add((
          PointerButton.values[arguments['button'] as int],
          arguments['isDown'] as bool
        ));
      }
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

  testWidgets('reports a button pressed while another one is held',
      (tester) async {
    await tester.pumpWidget(Webview(controller));

    await tester.sendEventToBinding(
        mouse.down(position, buttons: kSecondaryMouseButton));
    await tester.sendEventToBinding(mouse.move(position,
        buttons: kSecondaryMouseButton | kPrimaryMouseButton));
    await tester.sendEventToBinding(
        mouse.move(position, buttons: kSecondaryMouseButton));
    await tester.sendEventToBinding(mouse.up());

    expect(buttonStates, [
      (PointerButton.secondary, true),
      (PointerButton.primary, true),
      (PointerButton.primary, false),
      (PointerButton.secondary, false),
    ]);
  });

  testWidgets('reports the release of the button that was pressed first',
      (tester) async {
    await tester.pumpWidget(Webview(controller));

    await tester.sendEventToBinding(
        mouse.down(position, buttons: kSecondaryMouseButton));
    await tester.sendEventToBinding(mouse.move(position,
        buttons: kSecondaryMouseButton | kPrimaryMouseButton));
    await tester
        .sendEventToBinding(mouse.move(position, buttons: kPrimaryMouseButton));
    await tester.sendEventToBinding(mouse.up());

    expect(buttonStates, [
      (PointerButton.secondary, true),
      (PointerButton.primary, true),
      (PointerButton.secondary, false),
      (PointerButton.primary, false),
    ]);
  });

  testWidgets('releases every held button when the pointer is cancelled',
      (tester) async {
    await tester.pumpWidget(Webview(controller));

    await tester.sendEventToBinding(
        mouse.down(position, buttons: kSecondaryMouseButton));
    await tester.sendEventToBinding(mouse.move(position,
        buttons: kSecondaryMouseButton | kPrimaryMouseButton));
    await tester.sendEventToBinding(mouse.cancel());

    expect(buttonStates.skip(2), [
      (PointerButton.primary, false),
      (PointerButton.secondary, false),
    ]);
  });

  testWidgets('keeps held buttons when a touch is cancelled', (tester) async {
    final touch = TestPointer(2);
    await tester.pumpWidget(Webview(controller));

    await tester.sendEventToBinding(
        mouse.down(position, buttons: kSecondaryMouseButton));
    await tester.sendEventToBinding(touch.down(position));
    await tester.sendEventToBinding(touch.cancel());

    expect(buttonStates, [(PointerButton.secondary, true)]);
  });
}
