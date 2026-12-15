import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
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
  late List<Offset> cursorPositions;
  late TestPointer mouse;

  setUp(() async {
    buttonStates = [];
    cursorPositions = [];
    mouse = TestPointer(1, PointerDeviceKind.mouse);
    messenger.setMockMethodCallHandler(
        plugin,
        (call) async => call.method == 'initialize'
            ? {'textureId': 1, 'isHttpAuthSupported': true}
            : null);
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(webview, (call) async {
      final arguments = call.arguments;
      if (call.method == 'setPointerButton') {
        arguments as Map;
        buttonStates.add((
          PointerButton.values[arguments['button'] as int],
          arguments['isDown'] as bool
        ));
      } else if (call.method == 'setCursorPos') {
        arguments as List;
        cursorPositions.add(Offset(arguments[0], arguments[1]));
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

  group('mouse buttons', () {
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
      await tester.sendEventToBinding(
          mouse.move(position, buttons: kPrimaryMouseButton));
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
  });

  group('pointer lock', () {
    late int taps;
    late bool showWebview;
    late OverlayEntry page;

    Future<void> pumpWebviewUnderButton(WidgetTester tester) {
      taps = 0;
      showWebview = true;
      page = OverlayEntry(
        builder: (_) => Stack(children: [
          if (showWebview)
            Positioned(
                left: 100,
                top: 0,
                width: 400,
                height: 300,
                child: Webview(controller)),
          Positioned(
            left: 100,
            top: 0,
            width: 50,
            height: 50,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => taps++,
            ),
          ),
        ]),
      );
      return tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: Overlay(initialEntries: [page]),
      ));
    }

    Future<void> clickButton(WidgetTester tester) async {
      await tester.sendEventToBinding(mouse.down(const Offset(110, 20)));
      await tester.sendEventToBinding(mouse.up());
      await tester.pump();
    }

    // The controller was created outside the fake async zone of the test.
    Future<void> setPointerLocked(WidgetTester tester, bool locked) async {
      await tester.runAsync(() async {
        await messenger.handlePlatformMessage(
            events.name,
            const StandardMethodCodec().encodeSuccessEnvelope(
                {'type': 'pointerLockChanged', 'value': locked}),
            (_) {});
        await pumpEventQueue();
      });
      await tester.pumpAndSettle();
    }

    testWidgets('sends input over widgets on top of the webview to the page',
        (tester) async {
      await pumpWebviewUnderButton(tester);
      await setPointerLocked(tester, true);

      await tester.sendEventToBinding(mouse.down(const Offset(110, 20)));
      await tester.sendEventToBinding(mouse.move(const Offset(130, 40)));
      await tester.sendEventToBinding(mouse.up());
      await tester.pump();

      expect(taps, 0);
      expect(buttonStates, [
        (PointerButton.primary, true),
        (PointerButton.primary, false),
      ]);
      expect(cursorPositions, [const Offset(30, 40)]);
    });

    testWidgets('gives the input back to those widgets when the lock ends',
        (tester) async {
      await pumpWebviewUnderButton(tester);
      await setPointerLocked(tester, true);
      await setPointerLocked(tester, false);

      await clickButton(tester);

      expect(taps, 1);
      expect(buttonStates, isEmpty);
    });

    testWidgets('gives the input back when the webview is removed',
        (tester) async {
      await pumpWebviewUnderButton(tester);
      await setPointerLocked(tester, true);
      showWebview = false;
      page.markNeedsBuild();
      await tester.pumpAndSettle();

      await clickButton(tester);

      expect(taps, 1);
    });

    testWidgets('gives the input back when the controller is disposed',
        (tester) async {
      await pumpWebviewUnderButton(tester);
      await setPointerLocked(tester, true);
      await tester.runAsync(controller.dispose);
      await tester.pumpAndSettle();

      await clickButton(tester);

      expect(taps, 1);
      controller = WebviewController();
      await tester.runAsync(controller.initialize);
    });
  });
}
