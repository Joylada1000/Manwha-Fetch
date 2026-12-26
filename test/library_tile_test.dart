import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/ui/widgets.dart';

void main() {
  testWidgets('series tile fits a two-line title and subtitle in a narrow grid cell', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GridView(
            padding: const EdgeInsets.all(16),
            gridDelegate: SeriesTile.grid,
            children: [
              SeriesTile(
                title: 'A very long series name that wraps onto two lines',
                coverUrl: null,
                subtitle: '12 downloaded',
                onTap: () {},
              ),
            ],
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
  });
}
