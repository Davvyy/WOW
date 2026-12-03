// 공통 입력 위젯의 누르는 영역은 48dp 이상(06 §5) · 스위치 켜짐 손잡이는 brand 위 대비가 되는 onBrand(다크 모드)
import 'package:challory/ui/widgets/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _pump(WidgetTester tester, Widget w, {Brightness b = Brightness.light}) =>
    tester.pumpWidget(MaterialApp(theme: buildTheme(b), home: Scaffold(body: Center(child: w))));

void main() {
  testWidgets('ChCheck · ChSwitch · ChLink · 작은 ChButton 은 높이 48 이상', (tester) async {
    for (final w in <Widget>[
      ChCheck(value: false, onChanged: (_) {}, label: '체크'),
      ChSwitch(value: false, onChanged: (_) {}, label: '스위치'),
      ChLink('링크', onTap: () {}),
      ChButton('작게', small: true, onPressed: () {}),
    ]) {
      await _pump(tester, w);
      final size = tester.getSize(find.byType(w.runtimeType));
      expect(size.height, greaterThanOrEqualTo(48), reason: '${w.runtimeType}');
      expect(size.width, greaterThanOrEqualTo(48), reason: '${w.runtimeType}');
    }
  });

  testWidgets('다크 모드 ChSwitch 켜짐: 손잡이는 onBrand', (tester) async {
    await _pump(tester, ChSwitch(value: true, onChanged: (_) {}, label: '스위치'), b: Brightness.dark);
    final knobs = tester.widgetList<Container>(find.descendant(of: find.byType(ChSwitch), matching: find.byType(Container)));
    final colors = [for (final k in knobs) (k.decoration as BoxDecoration?)?.color];
    expect(colors, contains(ChalloryColors.dark.onBrand));
    expect(colors, isNot(contains(Colors.white)));
  });
}
