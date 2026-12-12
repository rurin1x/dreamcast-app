import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('TvModeScope marks descendants as ten-foot UI', (tester) async {
    late bool tenFoot;

    await tester.pumpWidget(
      TvModeScope(
        isTelevision: true,
        child: Builder(
          builder: (context) {
            tenFoot = isTenFootUi(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(tenFoot, isTrue);
  });

  testWidgets('phone with traditional navigation is not ten-foot UI', (
    tester,
  ) async {
    late bool tenFoot;

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(navigationMode: NavigationMode.traditional),
        child: TvModeScope(
          isTelevision: false,
          child: Builder(
            builder: (context) {
              tenFoot = isTenFootUi(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    expect(tenFoot, isFalse);
  });

  testWidgets('directional navigation mode is treated as ten-foot UI', (
    tester,
  ) async {
    late bool tenFoot;

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(navigationMode: NavigationMode.directional),
        child: TvModeScope(
          isTelevision: false,
          child: Builder(
            builder: (context) {
              tenFoot = isTenFootUi(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    expect(tenFoot, isTrue);
  });

  testWidgets('grid keeps the phone column count off-TV and widens it on TV', (
    tester,
  ) async {
    late int phoneColumns;
    late int tvColumns;
    late double phoneAspect;
    late double tvAspect;

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(960, 540),
          navigationMode: NavigationMode.traditional,
        ),
        child: TvModeScope(
          isTelevision: false,
          child: Builder(
            builder: (context) {
              phoneColumns = releaseColumnsFor(context, fallback: 4);
              phoneAspect = releaseCardAspectFor(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(960, 540),
          navigationMode: NavigationMode.directional,
        ),
        child: TvModeScope(
          isTelevision: false,
          child: Builder(
            builder: (context) {
              tvColumns = releaseColumnsFor(context, fallback: 4);
              tvAspect = releaseCardAspectFor(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    expect(phoneColumns, 4);
    expect(phoneAspect, 0.49);
    expect(tvColumns, greaterThan(phoneColumns));
    expect(tvColumns, inInclusiveRange(4, 9));
    expect(tvAspect, closeTo(0.56, 0.001));
  });
}
