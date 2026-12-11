import 'package:dream_cast/app/bootstrap/dream_cast_app.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final appUiPreferencesProvider =
    NotifierProvider<AppUiPreferencesController, AppUiPreferences>(
      AppUiPreferencesController.new,
    );

final class AppUiPreferences {
  const AppUiPreferences({
    required this.isSupportBannerHidden,
    required this.homeGridColumns,
  });

  final bool isSupportBannerHidden;

  /// Columns picked in the home grid settings sheet, or `null` to let the
  /// screen size decide (three cards on a phone, the TV keeps its wider grid).
  final int? homeGridColumns;

  AppUiPreferences copyWith({
    bool? isSupportBannerHidden,
    int? homeGridColumns,
  }) {
    return AppUiPreferences(
      isSupportBannerHidden:
          isSupportBannerHidden ?? this.isSupportBannerHidden,
      homeGridColumns: homeGridColumns ?? this.homeGridColumns,
    );
  }
}

final class AppUiPreferencesController extends Notifier<AppUiPreferences> {
  /// How many cards one home row may hold. Phone and TV share the range so a
  /// choice made on one form factor stays meaningful on the other.
  static const homeGridColumnsRange = (min: 3, max: 6);

  static const _supportBannerHiddenKey = 'ui.support_banner_hidden';
  static const _homeGridColumnsKey = 'ui.home_grid_columns';

  @override
  AppUiPreferences build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    final columns = prefs.getInt(_homeGridColumnsKey);

    return AppUiPreferences(
      isSupportBannerHidden: prefs.getBool(_supportBannerHiddenKey) ?? false,
      homeGridColumns: columns == null ? null : _normalize(columns),
    );
  }

  Future<void> hideSupportBanner() async {
    await ref
        .read(sharedPreferencesProvider)
        .setBool(_supportBannerHiddenKey, true);
    state = state.copyWith(isSupportBannerHidden: true);
  }

  Future<void> setHomeGridColumns(int columns) async {
    final normalized = _normalize(columns);
    await ref
        .read(sharedPreferencesProvider)
        .setInt(_homeGridColumnsKey, normalized);
    state = state.copyWith(homeGridColumns: normalized);
  }

  static int _normalize(int columns) =>
      columns.clamp(homeGridColumnsRange.min, homeGridColumnsRange.max);
}
