import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

/// Controlled test double representing RTCVideoRenderer's `renderVideo` and
/// `textureId` lifecycle without requiring platform channel native textures.
class _FakeLocalRenderer {
  int? textureId;
  bool hasSrcObject = false;
  bool disposed = false;

  bool get renderVideo => !disposed && textureId != null && hasSrcObject;

  void initialize(int id) {
    textureId = id;
  }

  void setSrcObject(bool attached) {
    if (disposed) return;
    hasSrcObject = attached;
  }

  void dispose() {
    disposed = true;
    hasSrcObject = false;
    textureId = null;
  }
}

/// Mirrors the J-B-R33 guarded `_LocalPreview` contract in
/// `lib/core/communication/communication_live_screen.dart`.
class _GuardedLocalPreviewHarness extends StatelessWidget {
  const _GuardedLocalPreviewHarness({
    required this.isCameraOn,
    required this.isEnding,
    required this.localPreviewRevision,
    required this.renderer,
  });

  final RxBool isCameraOn;
  final RxBool isEnding;
  final RxInt localPreviewRevision;
  final _FakeLocalRenderer renderer;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final rev = localPreviewRevision.value;
      if (!isCameraOn.value || isEnding.value || !renderer.renderVideo) {
        return const SizedBox.shrink(key: ValueKey('preview_hidden'));
      }
      final texId = renderer.textureId!;
      return Texture(
        key: ValueKey('local_preview_${texId}_$rev'),
        textureId: texId,
      );
    });
  }
}

void main() {
  testWidgets(
      'does not mount Texture before srcObject is attached; mounts Texture once renderVideo becomes true and revision bumps',
      (tester) async {
    final isCameraOn = false.obs;
    final isEnding = false.obs;
    final rev = 0.obs;
    final renderer = _FakeLocalRenderer()..initialize(2646790703872);

    await tester.pumpWidget(
      MaterialApp(
        home: _GuardedLocalPreviewHarness(
          isCameraOn: isCameraOn,
          isEnding: isEnding,
          localPreviewRevision: rev,
          renderer: renderer,
        ),
      ),
    );

    // 1. Camera toggled ON before srcObject is ready (reproduces J-B-R28 310ms race).
    isCameraOn.value = true;
    await tester.pump();
    expect(find.byType(Texture), findsNothing);
    expect(find.byKey(const ValueKey('preview_hidden')), findsOneWidget);

    // 2. srcObject assigned and localPreviewRevision incremented -> Texture mounts with exact textureId.
    renderer.setSrcObject(true);
    rev.value++;
    await tester.pump();
    final texFinder = find.byType(Texture);
    expect(texFinder, findsOneWidget);
    final texWidget = tester.widget<Texture>(texFinder);
    expect(texWidget.textureId, 2646790703872);

    // 3. Repeated camera disable / re-enable preserves valid Texture mount.
    isCameraOn.value = false;
    await tester.pump();
    expect(find.byType(Texture), findsNothing);

    isCameraOn.value = true;
    rev.value++;
    await tester.pump();
    expect(find.byType(Texture), findsOneWidget);

    // 4. Disposal / call ending unmounts Texture cleanly.
    renderer.dispose();
    isEnding.value = true;
    rev.value++;
    await tester.pump();
    expect(find.byType(Texture), findsNothing);
  });
}
