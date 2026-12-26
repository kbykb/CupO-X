import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupo_x/core/cloud/baidu_drive.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/metadata/media_meta_service.dart';
import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/media_meta.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/player_device_controls.dart';
import 'package:cupo_x/core/sources/cms_source_engine.dart';
import 'package:cupo_x/core/sources/douban_discovery_engine.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/pan_site_engine.dart';
import 'package:cupo_x/core/sources/pinyin_suggest_service.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/update/update_service.dart';
import 'package:cupo_x/core/utils/device_profile.dart';
import 'package:cupo_x/core/utils/http_client.dart';
import 'package:cupo_x/core/utils/title_cleaner.dart';
import 'package:cupo_x/main.dart';
import 'package:cupo_x/ui/pages/browse_page.dart';
import 'package:cupo_x/ui/pages/detail_page.dart';
import 'package:cupo_x/ui/pages/home_page.dart';
import 'package:cupo_x/ui/pages/live_page.dart';
import 'package:cupo_x/ui/pages/search_page.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:cupo_x/ui/shell/cupo_shell.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/episode_picker_widgets.dart';
import 'package:cupo_x/ui/widgets/player_touch_gesture_layer.dart';
import 'package:cupo_x/ui/widgets/poster_card.dart';
import 'package:cupo_x/ui/widgets/tv_focusable.dart';
import 'package:cupo_x/ui/widgets/tv_search_keyboard.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _OfflineDoubanEngine extends DoubanDiscoveryEngine {
  _OfflineDoubanEngine(this.items);

  final List<VodItem> items;

  @override
  Future<List<VodItem>> fetchCategory(
    String collectionId, {
    int page = 1,
    int pageSize = 20,
    BrowseFilterSelection? filters,
  }) async {
    if (page > 1) return const [];
    return items
        .map(
          (e) => VodItem(
            id: '${collectionId}_${e.id}',
            siteKey: e.siteKey,
            siteName: e.siteName,
            title: '$collectionId-${e.title}',
            remarks: e.remarks,
            score: e.score,
            year: e.year,
          ),
        )
        .toList();
  }
}

Future<({Directory tempDir, StorageService storage, SourceManager manager})>
    _createSeededTvEnv(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  final tempDir = Directory.systemTemp.createTempSync('cupox_tv_test_');

  final result = await tester.runAsync(() async {
    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    await storage.setDoubanScrapeEnabled(false);

    // Seed one playable site so tapping a Douban discovery card navigates
    // directly into SearchPage instead of showing the "no sites" prompt dialog.
    await storage.saveSites(const [
      SiteConfig(
        key: 'test_cms',
        name: '测试极速站',
        type: SiteType.cmsJson,
        apiUrl: 'https://example.invalid/api.php/provide/vod/',
      ),
    ]);
    await storage.setActiveSiteKey(DoubanDiscoveryEngine.siteKey);

    final sampleItems = List<VodItem>.generate(
      10,
      (i) => VodItem(
        id: 'db_$i',
        siteKey: DoubanDiscoveryEngine.siteKey,
        siteName: '豆瓣热播',
        title: '豆瓣热片 ${i + 1}',
        remarks: 'HD',
        score: '8.${i % 9}',
        year: '2025',
      ),
    );
    await storage.writeHomeSnapshot(
      DoubanDiscoveryEngine.siteKey,
      HomePageData(
        categories: const [
          VodCategory(typeId: 'movie', typeName: '热播电影'),
          VodCategory(typeId: 'tv', typeName: '热播剧集'),
          VodCategory(typeId: 'anime', typeName: '热门动漫'),
        ],
        items: sampleItems,
      ),
    );

    final manager = SourceManager(
      storage: storage,
      doubanDiscoveryEngine: _OfflineDoubanEngine(sampleItems),
    );
    await manager.init();
    return (tempDir: tempDir, storage: storage, manager: manager);
  });

  return result!;
}

double _railWidth(WidgetTester tester) {
  final railFinder = find.byKey(const ValueKey('cupo_wide_rail'));
  expect(railFinder, findsOneWidget);
  return tester.getSize(railFinder).width;
}

void main() {
  testWidgets('CupoXApp renders adaptive shell, onboarding, and settings tab',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_widget_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    // Wide desktop viewport (1280x800)
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('欢迎来到 CupO-X 私人影院'), findsOneWidget);
    expect(find.text('导入订阅'), findsOneWidget);
    expect(find.text('绑定夸克 4K'), findsOneWidget);

    // Jump directly to Settings via onboarding CTA
    await tester.tap(find.text('导入订阅'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('影院设置'), findsOneWidget);
    expect(find.text('TV / 快捷操作'), findsOneWidget);
    expect(find.text('站源与订阅'), findsOneWidget);
    expect(find.text('网盘绑定 (夸克 / UC / 百度)'), findsOneWidget);
    expect(find.text('CupO-X v1.0.35 · 跨平台原生 4K 影院'), findsOneWidget);
    final diagnostics = find.text('崩溃诊断日志');
    await tester.ensureVisible(diagnostics);
    await tester.tap(diagnostics);
    await tester.pumpAndSettle();
    expect(find.text('复制摘要'), findsOneWidget);
    expect(find.text('清空日志'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('复制摘要'), findsNothing);
  });

  testWidgets('CupoXApp renders mobile bottom bar on narrow screen',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_mobile_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('首页'), findsOneWidget);
    expect(find.text('片库'), findsOneWidget);
    expect(find.text('搜索'), findsOneWidget);
    expect(find.text('片单'), findsOneWidget);
    expect(find.text('直播'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);

    // Populate watch history + favorites and verify LibraryPage & SettingsPage
    // render with zero RenderFlex overflow on 390x844 mobile viewport.
    await storage.upsertWatchHistory(
      WatchHistoryItem(
        vodKey: 's1::101',
        siteKey: 's1',
        siteName: '测试站',
        vodId: '101',
        title: '星际穿越 4K',
        episodeName: '第1集',
        positionMs: 120000,
        durationMs: 3600000,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await storage.addFavorite(
      FavoriteItem(
        vodKey: 's1::102',
        siteKey: 's1',
        siteName: '测试站',
        vodId: '102',
        title: '盗梦空间',
        remarks: '4K HDR',
        addedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );

    await tester.tap(find.text('片单'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('星际穿越'), findsAtLeastNWidgets(1));

    await tester.tap(find.text('我的收藏 (1)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('盗梦空间'), findsAtLeastNWidgets(1));

    await tester.tap(find.text('设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('TV / 快捷操作'), findsOneWidget);
    expect(find.text('默认倍速'), findsOneWidget);
    expect(find.text('默认画面比例'), findsOneWidget);
  });

  testWidgets('CupoShell desktop rail expands smoothly with zero overflow',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_rail_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: manager));
    await tester.pump();

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);

    // Hover into left rail and step through mid-animation frames (72px -> 204px)
    await gesture.moveTo(const Offset(32, 160));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(find.text('首页'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'TV D-Pad Test 1: content navigation never accidentally pops left rail',
      (WidgetTester tester) async {
    final env = await _createSeededTvEnv(tester);
    addTearDown(() => env.tempDir.deleteSync(recursive: true));

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: env.manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Cold start must keep rail collapsed (72px) and focus inside content.
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    // Repeated right/down/up D-Pad movements inside Home content must never
    // accidentally open the left navigation rail.
    for (final key in const [
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowRight,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pump(const Duration(milliseconds: 120));
      expect(_railWidth(tester), closeTo(72.0, 1.0));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'TV D-Pad Test 2: left-edge opens rail, down auto-switches tab in 120ms, right closes rail into content',
      (WidgetTester tester) async {
    final env = await _createSeededTvEnv(tester);
    addTearDown(() => env.tempDir.deleteSync(recursive: true));

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: env.manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Initial focus is on the left-most hero CTA ("立即播放").
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    // Press arrowLeft at left-most content edge -> explicitly reveal rail.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 280));
    expect(_railWidth(tester), closeTo(204.0, 1.0));
    expect(find.text('首页'), findsOneWidget);
    expect(find.text('片库'), findsOneWidget);

    // Press arrowDown to move focus from 首页 -> 片库 WITHOUT pressing Enter/Select.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 150));

    // Tab switches automatically to BrowsePage while rail remains expanded!
    final stack = tester.widget<IndexedStack>(find.byType(IndexedStack));
    expect(stack.index, 1);
    expect(_railWidth(tester), closeTo(204.0, 1.0));

    // Press arrowRight -> collapses rail cleanly and moves focus into BrowsePage.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 280));
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    // Verify BrowsePage category pills auto-switch on D-Pad right after 280ms.
    final moviePill = tester.widget<CupoFocusPill>(
      find.byKey(const ValueKey('browse_cat_movie')),
    );
    expect(moviePill.selected, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 320));
    final tvPill = tester.widget<CupoFocusPill>(
      find.byKey(const ValueKey('browse_cat_tv')),
    );
    expect(tvPill.selected, isTrue);
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    // Focus must stay on the active category pill after async load so pressing
    // arrowLeft returns to 热播电影 WITHOUT accidentally popping the left rail.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 320));
    final moviePillAgain = tester.widget<CupoFocusPill>(
      find.byKey(const ValueKey('browse_cat_movie')),
    );
    expect(moviePillAgain.selected, isTrue);
    expect(_railWidth(tester), closeTo(72.0, 1.0));
  });

  testWidgets(
      'TV D-Pad Test 3: complete 4-layer back stack (rail collapse, Douban return tab, non-home to home, double-back exit prompt)',
      (WidgetTester tester) async {
    final env = await _createSeededTvEnv(tester);
    addTearDown(() => env.tempDir.deleteSync(recursive: true));

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: env.manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Open rail -> auto-switch to Browse (index 1) -> close rail into Browse.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      1,
    );

    // Layer 3 check: open rail on Browse, press Android system Back (PopScope)
    // -> collapses rail & stays on Browse.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(_railWidth(tester), closeTo(204.0, 1.0));

    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(_railWidth(tester), closeTo(72.0, 1.0));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      1,
    );

    // Layer 4a check: on Browse (non-Home) with rail collapsed, press Escape -> Home (0).
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      0,
    );
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    // Layer 2 check: from Browse (1), tap a Douban item to jump to Search (2),
    // then press Back -> returns precisely to Browse (1), NOT Home (0)!
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      1,
    );

    await tester.tap(
      find
          .descendant(
            of: find.byType(BrowsePage),
            matching: find.byType(PosterCard),
          )
          .first,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      2,
    );

    // Press Android system Back (PopScope) on Search -> returns cleanly to Browse (1).
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      1,
    );
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    // Press Back once more on Browse (1) -> returns cleanly to Home (0).
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      0,
    );
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    // Layer 4b check: on Home with rail collapsed, first Back shows double-back exit SnackBar.
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('再按一次返回键退出 CupO-X'), findsOneWidget);
    expect(_railWidth(tester), closeTo(72.0, 1.0));
  });

  testWidgets(
      'TV D-Pad Test 4: Settings top TV Quick Actions receives first focus on right-arrow entry',
      (WidgetTester tester) async {
    final env = await _createSeededTvEnv(tester);
    addTearDown(() => env.tempDir.deleteSync(recursive: true));

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: env.manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    // Open rail and navigate down 5 times: 0(首页) -> 5(设置)
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pump(const Duration(milliseconds: 160));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      5,
    );

    // Press arrowRight to close rail and land directly on Settings first focusable card.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(_railWidth(tester), closeTo(72.0, 1.0));

    final quarkFinder = find.byKey(const ValueKey('settings_quick_quark_qr'));
    final lanFinder = find.byKey(const ValueKey('settings_quick_lan_push'));
    expect(quarkFinder, findsOneWidget);
    expect(lanFinder, findsOneWidget);

    // First focus in Settings must be inside the left quick-action card (夸克扫码登录).
    final primaryCtx = FocusManager.instance.primaryFocus?.context;
    expect(primaryCtx, isNotNull);
    final focusedInsideQuark = find.descendant(
      of: quarkFinder,
      matching: find.byElementPredicate((e) => e == primaryCtx),
    );
    expect(focusedInsideQuark, findsOneWidget);

    // Pressing arrowRight moves focus cleanly to the right quick-action card (手机扫码推送).
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 120));
    final secondCtx = FocusManager.instance.primaryFocus?.context;
    expect(secondCtx, isNotNull);
    final focusedInsideLan = find.descendant(
      of: lanFinder,
      matching: find.byElementPredicate((e) => e == secondCtx),
    );
    expect(focusedInsideLan, findsOneWidget);
    expect(_railWidth(tester), closeTo(72.0, 1.0));
  });

  testWidgets(
      'iPhone Duo / notched iOS widescreen SafeArea preserves rail logo and all 6 nav icons with zero overflow',
      (WidgetTester tester) async {
    final env = await _createSeededTvEnv(tester);
    addTearDown(() => env.tempDir.deleteSync(recursive: true));

    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(1100, 800),
          padding: EdgeInsets.only(left: 59, right: 59, top: 20, bottom: 21),
        ),
        child: MaterialApp(
          theme: CupoTheme.build(),
          home: CupoShell(sourceManager: env.manager),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Rail total width must be 72 (net icon column) + 59 (left SafeArea) = 131.
    expect(_railWidth(tester), closeTo(131.0, 1.0));

    final railFinder = find.byKey(const ValueKey('cupo_wide_rail'));
    final logoFinder = find.descendant(
      of: railFinder,
      matching: find.byType(CupoBrandMark),
    );
    expect(logoFinder, findsOneWidget);
    final logoSize = tester.getSize(logoFinder);
    expect(logoSize.width, greaterThan(0));
    expect(logoSize.height, greaterThan(0));

    // All 6 navigation icons + bottom site switcher icon must be visibly rendered (> 0 size).
    const expectedIcons = [
      Icons.home_rounded,
      Icons.grid_view_outlined,
      Icons.search_rounded,
      Icons.bookmarks_outlined,
      Icons.live_tv_outlined,
      Icons.settings_outlined,
      Icons.swap_horiz_rounded,
    ];
    for (final iconData in expectedIcons) {
      final iconFinder = find.descendant(
        of: railFinder,
        matching: find.byIcon(iconData),
      );
      expect(iconFinder, findsOneWidget);
      final rect = tester.getRect(iconFinder);
      expect(rect.width, greaterThan(0));
      expect(rect.height, greaterThan(0));
      // Must be safely positioned past the 59pt Dynamic Island / notch inset.
      expect(rect.left, greaterThanOrEqualTo(59.0));
    }

    expect(tester.takeException(), isNull);
  });

  test('TitleCleaner.isDuplicateRemarks deduplicates genre-identical remarks',
      () {
    expect(
      TitleCleaner.isDuplicateRemarks('剧情 爱情', const ['剧情', '爱情']),
      isTrue,
    );
    expect(
      TitleCleaner.isDuplicateRemarks('剧情/爱情', const ['剧情', '爱情']),
      isTrue,
    );
    expect(
      TitleCleaner.isDuplicateRemarks('更新至12集', const ['剧情', '爱情']),
      isFalse,
    );
    expect(
      TitleCleaner.isDuplicateRemarks('4K HDR', const ['科幻', '冒险']),
      isFalse,
    );
  });

  testWidgets(
      'SearchPage debounces Pinyin initials, triggers Chinese search on select, and focuses first result',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_search_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    await storage.saveSites(const [
      SiteConfig(
        key: 'mock_cms',
        name: '极速影院',
        type: SiteType.cmsJson,
        apiUrl: 'https://example.invalid/api.php/provide/vod/',
      ),
    ]);

    final manager = SourceManager(
      storage: storage,
      cmsEngine: _MockSuggestSearchCmsEngine(),
      pinyinSuggestService: _MockPinyinSuggestService(),
    );
    await manager.init();

    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: SearchPage(
            sourceManager: manager,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();

    // Activate CupoTvTextField and type pure Pinyin initials `QYN`.
    await tester.tap(find.byType(CupoTvTextField));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'QYN');
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();

    expect(find.byKey(const ValueKey('search_suggest_庆余年')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('search_suggest_庆余年第二季')),
      findsOneWidget,
    );

    // Direct search while keeping initials still retains suggestion strip.
    await tester.tap(find.text('搜索'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const ValueKey('search_suggest_庆余年')), findsOneWidget);

    // Selecting suggestion pill runs Chinese search & focuses first result card.
    await tester.tap(find.byKey(const ValueKey('search_suggest_庆余年')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('庆余年'), findsWidgets);
    final firstPoster = find.byType(PosterCard).first;
    expect(firstPoster, findsOneWidget);
    final firstFocus = Focus.of(tester.element(firstPoster), scopeOk: true);
    expect(firstFocus.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Mobile CupoShell hides top bar on Search tab and SearchPage pins site filter on CustomScrollView scroll',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_mobile_sliver_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    await storage.saveSites(const [
      SiteConfig(
        key: 'wogg_4k',
        name: '玩偶哥哥 4K',
        type: SiteType.panHtml,
        apiUrl: 'https://pan-demo.example.com',
      ),
      SiteConfig(
        key: 'cms_fast',
        name: '极速高清',
        type: SiteType.cmsJson,
        apiUrl: 'https://cms-demo.example.com/api',
      ),
    ]);

    final manager = SourceManager(
      storage: storage,
      cmsEngine: _MockManySearchCmsEngine(),
      panSiteEngine: _MockManySearchPanEngine(),
    );
    await manager.init();

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // On Home tab (index 0), mobile top bar with site switcher is shown.
    expect(find.byIcon(Icons.swap_horiz_rounded), findsOneWidget);

    // Switch to Search tab (index 2): mobile top bar hides to reclaim 56px.
    await tester.tap(find.text('搜索').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byIcon(Icons.swap_horiz_rounded), findsNothing);

    // Trigger search and confirm SliverCustomScrollView + pinned site header + wogg #1.
    await tester.tap(find.byType(CupoTvTextField));
    await tester.pump();
    await tester.enterText(find.byType(TextField), '庆余年');
    await tester.tap(find.widgetWithText(FilledButton, '搜索'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Search history header stays auto-collapsed while showing active results.
    expect(find.text('历史搜索'), findsNothing);
    expect(find.byType(CustomScrollView), findsOneWidget);
    expect(find.byKey(const ValueKey('search_site_wogg_4k')), findsOneWidget);
    expect(find.byKey(const ValueKey('search_site_cms_fast')), findsOneWidget);
    final woggLeft =
        tester.getTopLeft(find.byKey(const ValueKey('search_site_wogg_4k'))).dx;
    final cmsLeft =
        tester.getTopLeft(find.byKey(const ValueKey('search_site_cms_fast'))).dx;
    expect(woggLeft, lessThan(cmsLeft));

    // Scroll results grid down: search input scrolls away while pinned filter stays visible!
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
    await tester.pump();
    expect(find.byKey(const ValueKey('search_site_all')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Desktop background/foreground & mouse exit preserve scroll offset while real arrow keys still trigger ensureVisible & autoSelect',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    CupoFocusNavigationTracker.reset();

    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_scroll_keep_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final setup = await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.saveSites([
        const SiteConfig(
          key: 'browse_demo',
          name: '片库测试站',
          type: SiteType.cmsJson,
          apiUrl: 'https://browse.example.com/api.php/provide/vod/',
        ),
      ]);
      final manager = SourceManager(
        storage: storage,
        cmsEngine: _MockPagedBrowseCmsEngine(),
      );
      await manager.init();
      await manager.setActiveSite('browse_demo', refreshHome: true);
      return manager;
    });
    final manager = setup!;

    final browseCtrl = ScrollController();
    addTearDown(browseCtrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: BrowsePage(
            sourceManager: manager,
            scrollController: browseCtrl,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Verify category 1 is selected and scroll down 160px (enough that
    // ensureVisible on top category pill would pull CustomScrollView back).
    expect(manager.homeData.categories.length, greaterThanOrEqualTo(2));
    browseCtrl.jumpTo(160);
    await tester.pump();
    expect(browseCtrl.offset, closeTo(160, 1.0));
    final offsetBeforeBackground = browseCtrl.offset;

    // 1. Simulate macOS window going background -> foreground + non-keyboard
    // focus landing back onto top category 2 CupoFocusPill (without arrow keys).
    CupoFocusNavigationTracker.reset();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();

    final cat2Pill = find.byKey(const ValueKey('browse_cat_2'));
    expect(cat2Pill, findsOneWidget);
    final cat2Focus = Focus.of(
      tester.element(find.descendant(of: cat2Pill, matching: find.byType(MouseRegion))),
    );
    cat2Focus.requestFocus();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    // Offset must NEVER snap back toward 0, and category must NOT switch to cat 2!
    expect(browseCtrl.offset, closeTo(offsetBeforeBackground, 1.0));
    expect(find.text('cat2-片0'), findsNothing);

    // 2. Also scroll deep past 500px (650px): background -> foreground +
    // SourceManager notifyListeners must keep offset > 500.
    browseCtrl.jumpTo(650);
    await tester.pump();
    expect(browseCtrl.offset, greaterThan(500));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.runAsync(() => manager.loadHome(forceRefresh: false));
    await tester.pump(const Duration(milliseconds: 200));
    expect(browseCtrl.offset, closeTo(650, 1.0));

    // 3. Jump back to 160px and simulate REAL directional arrowRight key onto
    // cat 2: ensureVisible + 120ms autoSelectOnFocus MUST engage & switch!
    browseCtrl.jumpTo(160);
    await tester.pump();
    final cat2PillFresh = find.byKey(const ValueKey('browse_cat_2'));
    final cat2FocusFresh = Focus.of(
      tester.element(
        find.descendant(of: cat2PillFresh, matching: find.byType(MouseRegion)),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    cat2FocusFresh.requestFocus();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('cat2-片0'), findsWidgets);
    expect(browseCtrl.offset, lessThan(160));

    // 3. Also verify HomePage background/foreground + manager refresh keeps offset > 500.
    CupoFocusNavigationTracker.reset();
    final homeCtrl = ScrollController();
    addTearDown(homeCtrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: HomePage(
            sourceManager: manager,
            scrollController: homeCtrl,
            onOpenDetail: (_) {},
            onPlayItem: (_) {},
            onResumeHistory: (_) {},
            onGoSettings: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    homeCtrl.jumpTo(600);
    await tester.pump();
    expect(homeCtrl.offset, greaterThan(500));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.runAsync(() => manager.loadHome(forceRefresh: false));
    await tester.pump(const Duration(milliseconds: 200));
    expect(homeCtrl.offset, greaterThan(500));
    expect(tester.takeException(), isNull);
  });

  testWidgets('BrowsePage keeps left category pill visible when moving right & supports real multi-dim filter drawer',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    CupoFocusNavigationTracker.reset();

    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_browse_filter_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final manager = (await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.saveSites([
        const SiteConfig(
          key: 'filter_demo',
          name: '筛选测试站',
          type: SiteType.cmsJson,
          apiUrl: 'https://filter.example.com/api.php/provide/vod/',
        ),
      ]);
      final m = SourceManager(
        storage: storage,
        cmsEngine: _MockPagedBrowseCmsEngine(),
      );
      await m.init();
      await m.setActiveSite('filter_demo', refreshHome: true);
      return m;
    }))!;

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: BrowsePage(
            sourceManager: manager,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Category 1 ('电影筛选') auto-opens the multi-dimensional filter drawer!
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsOneWidget);
    final cat1LeftBefore =
        tester.getTopLeft(find.byKey(const ValueKey('browse_cat_1'))).dx;
    expect(cat1LeftBefore, greaterThanOrEqualTo(0));

    // Move directional focus right onto cat 3 & cat 4: left pill ('电影筛选')
    // MUST stay visible in place (not shoved off left side by alignment=0.45)!
    for (final id in ['3', '4']) {
      final pill = find.byKey(ValueKey('browse_cat_$id'));
      final focus = Focus.of(
        tester.element(find.descendant(of: pill, matching: find.byType(MouseRegion))),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      focus.requestFocus();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('browse_cat_1'))).dx,
        closeTo(cat1LeftBefore, 1.0),
      );
    }

    // Switch back to '电影筛选', click '科幻' filter pill, and verify filtered reload!
    await tester.tap(find.byKey(const ValueKey('browse_cat_1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('browse_filter_class_科幻')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text('筛选 · 1'), findsOneWidget);
    expect(find.text('cat1-科幻-片0'), findsWidgets);

    // Reset filter restores unfiltered list (wait past 300ms CinemaBackdrop fade)!
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.byKey(const ValueKey('browse_filter_reset')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text('筛选'), findsOneWidget);
    expect(find.text('cat1-片0'), findsWidgets);

    // Verify full 2D D-Pad focus matrix across far-right Filter toggle, filter
    // rows, action bar, Column 6 first-row poster ArrowUp, & Back-key closure!
    final togglePill = find.byKey(const ValueKey('browse_filter_toggle'));
    await tester.tap(togglePill); // currently open -> close first
    await tester.pump();
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsNothing);

    await tester.tap(togglePill); // re-open -> auto-focuses row 0 ('channel' / 频道)
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsOneWidget);
    final channelCat1Focus = Focus.of(
      tester.element(
        find.descendant(
          of: find.byKey(const ValueKey('browse_filter_channel_1')),
          matching: find.byType(MouseRegion),
        ),
      ),
    );
    expect(channelCat1Focus.hasFocus, isTrue);

    // Even if focus is explicitly on far-right Filter toggle, pressing ArrowDown
    // MUST enter row 0 ('channel') instead of shooting past the drawer onto Column 6 poster!
    final toggleFocus = Focus.of(
      tester.element(
        find.descendant(of: togglePill, matching: find.byType(MouseRegion)),
      ),
    );
    toggleFocus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(channelCat1Focus.hasFocus, isTrue);

    // Step down through all filter rows (channel -> by -> class -> area -> year -> apply -> first poster)!
    for (final key in ['by', 'class', 'area', 'year']) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      final rowFirst = Focus.of(
        tester.element(
          find.descendant(
            of: find.byKey(ValueKey('browse_filter_${key}_')),
            matching: find.byType(MouseRegion),
          ),
        ),
      );
      expect(rowFirst.hasFocus, isTrue, reason: 'Expected ArrowDown to enter $key');
    }

    // One more ArrowDown lands on '完成筛选 · 去选片' button!
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    final applyBtnFocus = Focus.of(
      tester.element(
        find.descendant(
          of: find.byKey(const ValueKey('browse_filter_apply')),
          matching: find.byType(MouseRegion),
        ),
      ),
    );
    expect(applyBtnFocus.hasFocus, isTrue);

    // ArrowDown from bottom action bar lands straight on first PosterCard!
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    final poster1Focus = Focus.of(
      tester.element(find.byType(PosterCard).first),
    );
    expect(poster1Focus.hasFocus, isTrue);

    // Even from rightmost Column 6 first-row poster, ArrowUp while drawer is
    // open MUST intercept back into filter drawer instead of skipping to top!
    final poster6Focus = Focus.of(
      tester.element(find.byType(PosterCard).at(5)),
    );
    poster6Focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(applyBtnFocus.hasFocus, isTrue);

    // Re-activating an already selected non-empty option collapses drawer & focuses poster #1!
    await tester.ensureVisible(find.byKey(const ValueKey('browse_filter_class_科幻')));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.byKey(const ValueKey('browse_filter_class_科幻')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.tap(find.byKey(const ValueKey('browse_filter_class_科幻')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsNothing);
    expect(Focus.of(tester.element(find.byType(PosterCard).first)).hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('CupoShell Android Back closes Browse filter drawer & stays on Browse',
      (WidgetTester tester) async {
    final env = await _createSeededTvEnv(tester);
    addTearDown(() => env.tempDir.deleteSync(recursive: true));

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: env.manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, 1);

    await tester.tap(find.byKey(const ValueKey('browse_filter_toggle')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsNothing);
    expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'BrowsePage rapid right-arrow traversal past 全球口碑 to Filter preserves settled 热播电影',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_browse_guard_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final manager = (await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.saveSites([
        const SiteConfig(
          key: 'douban_sim',
          name: '豆瓣模拟',
          type: SiteType.cmsJson,
          apiUrl: 'https://douban.example.com/api.php/provide/vod/',
        ),
      ]);
      final m = SourceManager(
        storage: storage,
        cmsEngine: _MockDoubanMultiCatBrowseEngine(),
      );
      await m.init();
      await m.setActiveSite('douban_sim', refreshHome: true);
      return m;
    }))!;

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: BrowsePage(
            sourceManager: manager,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // Focus starts / rests on 热播电影 (movie_hot_gaia), which is already settled.
    final hotMoviePill = find.byKey(const ValueKey('browse_cat_movie_hot_gaia'));
    expect(
      tester.widget<CupoFocusPill>(hotMoviePill).selected,
      isTrue,
    );
    Focus.of(
      tester.element(find.descendant(of: hotMoviePill, matching: find.byType(MouseRegion))),
    ).requestFocus();
    await tester.pump();

    // Quickly traverse ArrowRight across tv_hot & tv_global_best_weekly (even if
    // the last transient pill crossed 280ms, it did NOT settle for 900ms), then
    // land on browse_filter_toggle and press Enter.
    final tvGlobalPill = find.byKey(const ValueKey('browse_cat_tv_global_best_weekly'));
    Focus.of(
      tester.element(find.descendant(of: tvGlobalPill, matching: find.byType(MouseRegion))),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 300));
    // Even if 全球口碑 triggered its 280ms preview, user keeps moving right onto 筛选:
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Guard MUST restore settled category back to 热播电影 & display scope!
    expect(
      tester.widget<CupoFocusPill>(hotMoviePill).selected,
      isTrue,
    );
    expect(
      tester.widget<CupoFocusPill>(tvGlobalPill).selected,
      isFalse,
    );
    expect(find.textContaining('当前范围：热播电影'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'BrowsePage row-0 频道 switches Douban pool immediately & preserves CMS filters across channels',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_channel_row_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final doubanEngine = _MockChannelDoubanEngine();
    final manager = (await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.saveSites([
        const SiteConfig(
          key: 'cms_chan_demo',
          name: 'CMS频道测试',
          type: SiteType.cmsJson,
          apiUrl: 'https://cms.example.com/api.php/provide/vod/',
        ),
      ]);
      final m = SourceManager(
        storage: storage,
        doubanDiscoveryEngine: doubanEngine,
        cmsEngine: _MockPagedBrowseCmsEngine(),
      );
      await m.init();
      await m.setActiveSite(DoubanDiscoveryEngine.siteKey, refreshHome: true);
      return m;
    }))!;

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: BrowsePage(
            sourceManager: manager,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));

    // Open filter drawer on Douban -> row 0 is 频道 with 全部 selected by default.
    await tester.tap(find.byKey(const ValueKey('browse_filter_toggle')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsOneWidget);
    expect(find.byKey(const ValueKey('browse_filter_channel_')), findsOneWidget);
    expect(
      tester
          .widget<CupoFocusPill>(
            find.byKey(const ValueKey('browse_filter_channel_')),
          )
          .selected,
      isTrue,
    );
    expect(
      find.byKey(const ValueKey('browse_filter_channel_tv')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('browse_filter_channel_variety')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('browse_filter_channel_anime')),
      findsOneWidget,
    );

    // Switch 频道 -> 电视剧 while all other rows remain 全部: refreshes wall immediately!
    await tester.tap(find.byKey(const ValueKey('browse_filter_channel_tv')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text('豆瓣电视剧频道-片0'), findsWidgets);
    expect(doubanEngine.lastFilters?.channel, 'tv');

    // Switch back to 全部 + select 科幻: passes channel='' & genreClass='科幻'.
    await tester.tap(find.byKey(const ValueKey('browse_filter_channel_')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.tap(find.byKey(const ValueKey('browse_filter_class_科幻')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(doubanEngine.lastFilters?.channel, '');
    expect(doubanEngine.lastFilters?.genreClass, '科幻');
    expect(find.text('豆瓣全部科幻-片0'), findsWidgets);

    // Now switch to 3rd-party CMS site: row 0 频道 lists main categories and
    // preserves compatible 科幻 filter when switching from cat 1 to cat 2!
    await tester.runAsync(() => manager.setActiveSite('cms_chan_demo', refreshHome: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('browse_filter_class_科幻')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text('cat1-科幻-片0'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('browse_filter_channel_2')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('browse_filter_drawer')), findsOneWidget);
    expect(
      tester
          .widget<CupoFocusPill>(
            find.byKey(const ValueKey('browse_cat_2')),
          )
          .selected,
      isTrue,
    );
    expect(find.text('cat2-科幻-片0'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'SettingsPage renders Baidu Netdisk card, verifies SVIP/Free badge, opens QR modal & saves pasted Cookie',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_bd_ui_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final mockBaidu = _MockWidgetBaiduEngine();
    final customManager = (await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.setBaiduCookie('BDUSS=initial_free; STOKEN=s1');
      final resolver = _MockWidgetPanResolver(
        storage: storage,
        baiduDrive: mockBaidu,
      );
      final m = SourceManager(storage: storage, panResolver: resolver);
      await m.init();
      return m;
    }))!;

    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: SettingsPage(sourceManager: customManager),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    expect(find.byKey(const ValueKey('settings_baidu_card')), findsOneWidget);
    expect(find.textContaining('普通免费用户 · 自动 1080P 免限速'), findsOneWidget);

    // Tap paste cookie button -> enter SVIP Cookie -> verify SVIP status updates!
    await tester.ensureVisible(
      find.byKey(const ValueKey('settings_baidu_paste_btn')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('settings_baidu_paste_btn')));
    await tester.pump();
    await tester.enterText(
      find.byType(TextField).last,
      'BDUSS=svip_pasted; STOKEN=s2',
    );
    await tester.tap(find.text('校验并保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(customManager.storage.baiduCookie, 'BDUSS=svip_pasted; STOKEN=s2');
    expect(find.textContaining('SVIP 超级会员 · 自动原画极速'), findsOneWidget);

    // Open Baidu QR modal -> autofocus Close button dismisses cleanly on Enter!
    await tester.tap(find.byKey(const ValueKey('settings_baidu_qr_btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('百度网盘官方扫码登录（零 AppKey）'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('百度网盘官方扫码登录（零 AppKey）'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'DetailPage prioritizes bound cloud routes, displays provider badges & PosterCard distinguishes Direct vs Pan',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_detail_pan_ui_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final manager = (await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      // Only Baidu is bound initially; Quark is unbound.
      await storage.setBaiduCookie('BDUSS=bound_bd; STOKEN=s1');
      final m = SourceManager(storage: storage);
      await m.init();
      return m;
    }))!;

    final sampleVod = VodItem(
      id: '9901',
      siteKey: 'wogg_demo',
      siteName: '玩偶示范',
      title: '沙丘2',
      year: '2024',
      playSources: [
        PlaySource(
          name: '夸克网盘',
          episodes: [
            PlayEpisode(
              name: 'Dune.Part.Two.2024.S02E01.2160p.DV.mp4',
              url: 'https://pan.quark.cn/s/99aa88bb77cc',
              panProvider: 'quark',
            ),
          ],
        ),
        PlaySource(
          name: '非凡m3u8',
          episodes: [
            PlayEpisode(
              name: 'HD正片',
              url: 'https://cdn.example.invalid/live.m3u8',
            ),
          ],
        ),
        PlaySource(
          name: '百度网盘',
          episodes: [
            PlayEpisode(
              name: 'Dune.2024.2160p.WEB-DL.HDR10-HDS.mkv',
              url: 'https://pan.baidu.com/s/1BoundBd01',
              panProvider: 'baidu',
            ),
            PlayEpisode(
              name: '百度网盘 #2',
              url: 'https://pan.baidu.com/s/1BoundBd02',
              panProvider: 'baidu',
            ),
          ],
        ),
      ],
    );

    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Column(
          children: [
            SizedBox(
              height: 256,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PosterCard(
                    width: 140,
                    title: '直连片源',
                    remarks: 'HD中字',
                    isPanSource: false,
                  ),
                  const SizedBox(width: 12),
                  PosterCard(
                    width: 140,
                    title: '多盘片源',
                    remarks: '4K HDR',
                    playSources: sampleVod.playSources,
                    isPanSource: true,
                  ),
                ],
              ),
            ),
            Expanded(
              child: DetailPage(
                sourceManager: manager,
                initialItem: sampleVod,
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    // PosterCard corner badges distinguish 直连 vs 网盘 · 夸克 / 百度.
    expect(find.text('直连'), findsOneWidget);
    expect(find.text('网盘 · 夸克 / 百度'), findsOneWidget);

    // DetailPage sorts bound Baidu route FIRST (detail_route_0), Direct SECOND, Unbound Quark THIRD.
    expect(
      find.text('百度网盘 (2) · 已绑定 · 自动: SVIP原画/普通1080P'),
      findsOneWidget,
    );
    expect(find.text('非凡m3u8 (1) · 直连'), findsOneWidget);
    expect(find.text('夸克网盘 (1) · 未绑·点此扫码'), findsOneWidget);
    expect(
      tester.widget<CupoFocusPill>(find.byKey(const ValueKey('detail_route_0'))).label,
      contains('百度网盘'),
    );

    // Purified Baidu episode chips carry [百度] badge & stripped clutter.
    expect(find.text('[百度] 4K HDR10+'), findsNothing); // 4K HDR (not 10+)
    expect(find.text('[百度] 4K HDR'), findsOneWidget);
    expect(find.text('[百度] 资源2'), findsOneWidget);

    // Clear Baidu cookie & tap unbound Quark route -> verifies binding banner & pure unit helper.
    await tester.tap(find.byKey(const ValueKey('detail_route_2')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text('去扫码绑定'), findsOneWidget);
    expect(find.text('[夸克] S02E01 · 4K 杜比视界'), findsOneWidget);

    // Direct helper sanity check for UC & bare share.
    expect(
      DetailPage.formatEpisodeChipLabel(
        const PlayEpisode(
          name: '沙丘2 UC原盘',
          url: 'https://drive.uc.cn/s/uc123',
          panProvider: 'uc',
        ),
      ),
      '[UC] 原盘',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'PosterCard rejects 1x1 & 4x8 transparent GIFs with placeholder UI and fires onPosterInvalid',
      (WidgetTester tester) async {
    // Authentic 4x8 transparent GIF89a (same byte signature returned by gimg0.baidu.com on error).
    final tiny4x8Gif = Uint8List.fromList([
      0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x04, 0x00, 0x08, 0x00, 0x91, 0x02,
      0x00, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0x00, 0x00,
      0x00, 0x21, 0xf9, 0x04, 0x01, 0x00, 0x00, 0x02, 0x00, 0x2c, 0x00, 0x00,
      0x00, 0x00, 0x04, 0x00, 0x08, 0x00, 0x00, 0x02, 0x05, 0x94, 0x8f, 0xa9,
      0x8b, 0x05, 0x00, 0x3b,
    ]);

    // Generate a valid 32x48 PNG poster for the positive control assertion.
    final validPng = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawRect(
        const Rect.fromLTWH(0, 0, 32, 48),
        Paint()..color = const Color(0xFF3366CC),
      );
      final picture = recorder.endRecording();
      final img = await picture.toImage(32, 48);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      return data!.buffer.asUint8List();
    });

    final invalidUrls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: Row(
            children: [
              PosterCard(
                key: const ValueKey('tiny_gif_card'),
                width: 140,
                title: '小城良方',
                remarks: '完结',
                posterUrl: 'https://gimg0.baidu.com/fake-4x8.gif',
                debugImageProvider: MemoryImage(tiny4x8Gif),
                onPosterInvalid: invalidUrls.add,
              ),
              PosterCard(
                key: const ValueKey('valid_png_card'),
                width: 140,
                title: '小城良方（臻彩）',
                remarks: '4K HDR 60帧',
                posterUrl: 'https://img2.doubanio.com/valid.jpg',
                debugImageProvider: MemoryImage(validPng!),
                onPosterInvalid: invalidUrls.add,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Tiny 4x8 card must fall back to movie icon placeholder and fire callback.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('tiny_gif_card')),
        matching: find.byIcon(Icons.movie_creation_outlined),
      ),
      findsOneWidget,
    );
    expect(invalidUrls, ['https://gimg0.baidu.com/fake-4x8.gif']);

    // Valid 32x48 poster renders Image without showing placeholder or firing callback.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('valid_png_card')),
        matching: find.byType(Image),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('valid_png_card')),
        matching: find.byIcon(Icons.movie_creation_outlined),
      ),
      findsNothing,
    );
  });

  testWidgets(
      'SearchPage backfills same-title missing poster from sibling & falls back to Douban MediaMetaService',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_poster_backfill_');
    const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getTemporaryDirectory' ||
          call.method == 'getApplicationSupportDirectory') {
        return tempDir.path;
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, null);
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    final env = await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.setDoubanScrapeEnabled(true);
      await storage.saveSites(const [
        SiteConfig(
          key: 'wogg_4k',
          name: '玩偶哥哥 4K',
          type: SiteType.panHtml,
          apiUrl: 'http://edgeong.wogg.333232.xyz',
        ),
      ]);
      final metaService = _MockDoubanPosterMetaService(storage: storage);
      final manager = SourceManager(
        storage: storage,
        panSiteEngine: _MockMissingPosterPanEngine(),
        mediaMetaService: metaService,
      );
      await manager.init();
      return (manager: manager, metaService: metaService);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: SearchPage(
            sourceManager: env!.manager,
            externalQuery: '小城良方',
            externalQueryNonce: 1,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final cards = tester.widgetList<PosterCard>(find.byType(PosterCard)).toList();
    expect(cards, hasLength(3));
    // Card 1 & Card 2 both share cleaned title `小城良方`: Card 2 borrows Card 1's Douban poster!
    expect(
      cards[0].posterUrl,
      'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg',
    );
    expect(
      cards[1].posterUrl,
      'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg',
    );
    // Card 3 (`无图新剧`) had no sibling poster -> silently backfilled via MediaMetaService!
    expect(cards[2].posterUrl, 'https://img9.doubanio.com/douban_fallback.jpg');
    expect(env.metaService.queriedTitles, ['无图新剧']);
  });

  testWidgets(
      'TV SearchPage built-in keyboard handles A-Z/backspace/clear, 350ms debounced auto-search without stealing focus, and suggestion select',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_tv_kb_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final cms = _MockTvAutoSearchCmsEngine();
    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    await storage.setDoubanScrapeEnabled(false);
    await storage.saveSites(const [
      SiteConfig(
        key: 'mock_cms',
        name: '极速影院',
        type: SiteType.cmsJson,
        apiUrl: 'https://example.invalid/api.php/provide/vod/',
      ),
    ]);

    final manager = SourceManager(
      storage: storage,
      cmsEngine: cms,
      pinyinSuggestService: _MockTvPinyinSuggestService(),
    );
    await manager.init();

    // Compact 960x540 Hisense Android 9 TV logical viewport.
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: SearchPage(
            sourceManager: manager,
            forceTvMode: true,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();

    // Built-in keyboard is shown with ZERO TextField (never pops system IME).
    expect(find.byType(TvSearchKeyboard), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.byKey(const ValueKey('tv_search_display')), findsOneWidget);

    // Focus key X and type X -> C -> L -> F via taps, keeping focus on key F.
    final keyF = find.byKey(const ValueKey('tv_kb_key_F'));
    await tester.tap(find.byKey(const ValueKey('tv_kb_key_X')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('tv_kb_key_C')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('tv_kb_key_L')));
    await tester.pump();

    // Put explicit keyboard focus on key F before triggering it so we verify
    // arriving auto-search results NEVER steal focus away from the keyboard!
    final keyFFocus = tester
        .widget<Focus>(
          find.descendant(of: keyF, matching: find.byType(Focus)).first,
        )
        .focusNode!;
    keyFFocus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('tv_search_display')),
        matching: find.text('XCLF'),
      ),
      findsOneWidget,
    );
    // Before 350ms debounce fires, no auto-search should have run yet.
    expect(cms.queriedKeywords, isEmpty);

    // Advance past 350ms debounce -> triggers BOTH Pinyin suggestions AND live auto-search!
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(cms.queriedKeywords, ['XCLF']);
    expect(find.byKey(const ValueKey('search_suggest_小城良方')), findsOneWidget);
    expect(find.byType(PosterCard), findsAtLeastNWidgets(1));
    // Crucial: focus MUST remain on key F on the virtual keyboard!
    expect(keyFFocus.hasFocus, isTrue);

    // Test Backspace (`XCLF` -> `XCL`) and Clear (`XCL` -> ``).
    await tester.tap(find.byKey(const ValueKey('tv_kb_backspace')));
    await tester.pump();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('tv_search_display')),
        matching: find.text('XCL'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('tv_kb_clear')));
    await tester.pump();
    expect(find.byKey(const ValueKey('search_suggest_小城良方')), findsNothing);
    expect(find.byType(PosterCard), findsNothing);

    // Retype XCLF, let debounce fetch suggestion, then tap Chinese suggestion ->
    // runs Chinese search & automatically focuses the first result PosterCard!
    for (final ch in const ['X', 'C', 'L', 'F']) {
      await tester.tap(find.byKey(ValueKey('tv_kb_key_$ch')));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('search_suggest_小城良方')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(cms.queriedKeywords.last, '小城良方');
    final firstPoster = find.byType(PosterCard).first;
    expect(firstPoster, findsOneWidget);
    expect(Focus.of(tester.element(firstPoster), scopeOk: true).hasFocus, isTrue);

    // Optional system keyboard toggle works & returns cleanly to built-in keyboard.
    await tester.tap(find.byKey(const ValueKey('tv_kb_system_toggle')));
    await tester.pump();
    expect(find.byType(CupoTvTextField), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('tv_kb_back_builtin')));
    await tester.pump();
    expect(find.byType(TvSearchKeyboard), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'TV CupoShell D-Pad keeps focus inside Search keyboard on ArrowUp/Search and smoothly traverses Right<->Left with results',
      (WidgetTester tester) async {
    CupoDeviceProfile.debugOverrideIsTv = true;
    addTearDown(CupoDeviceProfile.resetForTesting);

    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_tv_shell_kb_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final cms = _MockTvAutoSearchCmsEngine();
    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    await storage.setDoubanScrapeEnabled(false);
    await storage.saveSites(const [
      SiteConfig(
        key: 'mock_cms',
        name: '极速影院',
        type: SiteType.cmsJson,
        apiUrl: 'https://example.invalid/api.php/provide/vod/',
      ),
    ]);
    final manager = SourceManager(
      storage: storage,
      cmsEngine: cms,
      pinyinSuggestService: _MockTvPinyinSuggestService(),
    );
    await manager.init();

    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // Open left rail -> navigate down twice to Search tab (index 2) -> Enter.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Should be on SearchPage in TV mode with focus directly on key `A`!
    FocusNode nodeOf(Finder finder) => tester
        .widget<Focus>(
          find.descendant(of: finder, matching: find.byType(Focus)).first,
        )
        .focusNode!;

    expect(find.byType(TvSearchKeyboard), findsOneWidget);
    final keyA = find.byKey(const ValueKey('tv_kb_key_A'));
    expect(nodeOf(keyA).hasFocus, isTrue);

    // ArrowUp from A -> Backspace; ArrowUp AGAIN -> stays clamped on Backspace
    // (must NOT jump to Browse tab or open navigation rail!).
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    final keyBksp = find.byKey(const ValueKey('tv_kb_backspace'));
    expect(nodeOf(keyBksp).hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(nodeOf(keyBksp).hasFocus, isTrue);
    expect(find.byType(TvSearchKeyboard), findsOneWidget);

    // Move right across action row: Backspace -> Clear -> Search, then press Enter.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    final keySearch = find.byKey(const ValueKey('tv_kb_search'));
    expect(nodeOf(keySearch).hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    // Pressing Search stays on SearchPage & keeps keyboard visible.
    expect(find.byType(TvSearchKeyboard), findsOneWidget);
    expect(nodeOf(keySearch).hasFocus, isTrue);

    // Populate suggestions via tapping XCLF and waiting 400ms, then press
    // ArrowRight from `搜索` -> smoothly lands on first suggestion pill;
    // pressing ArrowLeft from that pill -> returns right back to keyboard (NOT left rail)!
    for (final ch in const ['X', 'C', 'L', 'F']) {
      await tester.tap(find.byKey(ValueKey('tv_kb_key_$ch')));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    nodeOf(keySearch).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    final suggestPill = find.byKey(const ValueKey('search_suggest_小城良方'));
    expect(nodeOf(suggestPill).hasFocus, isTrue);

    // ArrowLeft from first suggestion returns cleanly to keyboard (rail stays collapsed!).
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(nodeOf(keySearch).hasFocus, isTrue);
    expect(_railWidth(tester), lessThan(90));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'PlayerTouchGestureLayer: left drag adjusts brightness & restores on exit, right drag adjusts volume & fades HUD after 700ms',
      (WidgetTester tester) async {
    CupoDeviceProfile.debugOverrideIsMobileTouch = true;
    addTearDown(CupoDeviceProfile.resetForTesting);

    final calls = <MethodCall>[];
    const channel = MethodChannel(PlayerDeviceControls.channelName);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getBrightness':
          return 0.40;
        case 'getVolume':
          return 0.30;
        default:
          return null;
      }
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var tapCount = 0;
    var doubleTapCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: PlayerTouchGestureLayer(
            onTap: () => tapCount++,
            onDoubleTapDown: (_) => doubleTapCount++,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    // Left-half upward vertical drag (x=180 < 422, y=260 -> y=140, ~120px up)
    await tester.dragFrom(const Offset(180, 260), const Offset(0, -120));
    await tester.pump();

    final brightnessCalls =
        calls.where((c) => c.method == 'setBrightness').toList();
    expect(brightnessCalls, isNotEmpty);
    final lastBrightness =
        ((brightnessCalls.last.arguments as Map)['brightness'] as num)
            .toDouble();
    expect(lastBrightness, greaterThan(0.70));
    expect(
      find.byKey(const ValueKey('player_gesture_hud_brightness')),
      findsOneWidget,
    );
    final hudOpacityActive = tester.widget<AnimatedOpacity>(
      find.byKey(const ValueKey('player_gesture_hud_opacity')),
    );
    expect(hudOpacityActive.opacity, 1.0);

    // Wait 700ms post-release -> HUD fades out smoothly to opacity 0.0
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.byKey(const ValueKey('player_gesture_hud_opacity')),
          )
          .opacity,
      1.0,
    );
    await tester.pump(const Duration(milliseconds: 250));
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.byKey(const ValueKey('player_gesture_hud_opacity')),
          )
          .opacity,
      0.0,
    );

    // Right-half upward vertical drag (x=660 > 422, y=260 -> y=140)
    await tester.dragFrom(const Offset(660, 260), const Offset(0, -120));
    await tester.pump();

    final volumeCalls = calls.where((c) => c.method == 'setVolume').toList();
    expect(volumeCalls, isNotEmpty);
    final lastVolume =
        ((volumeCalls.last.arguments as Map)['volume'] as num).toDouble();
    expect(lastVolume, greaterThan(0.60));
    expect(
      find.byKey(const ValueKey('player_gesture_hud_volume')),
      findsOneWidget,
    );
    expect(tapCount, 0);
    expect(doubleTapCount, 0);

    // Exiting player restores pre-entry brightness (0.40) and ends native session
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));

    final resetCalls =
        calls.where((c) => c.method == 'resetBrightness').toList();
    expect(resetCalls, hasLength(1));
    expect(
      ((resetCalls.single.arguments as Map)['brightness'] as num).toDouble(),
      closeTo(0.40, 0.001),
    );
    expect(calls.where((c) => c.method == 'endSession'), hasLength(1));
  });

  testWidgets(
      'PlayerTouchGestureLayer: blocks top/bottom edge zones, locks horizontal drag without brightness/volume clash, preserves tap & double-tap, and disables on TV/desktop',
      (WidgetTester tester) async {
    CupoDeviceProfile.debugOverrideIsMobileTouch = true;
    addTearDown(CupoDeviceProfile.resetForTesting);

    final calls = <MethodCall>[];
    const channel = MethodChannel(PlayerDeviceControls.channelName);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getBrightness') return 0.50;
      if (call.method == 'getVolume') return 0.50;
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var tapCount = 0;
    var doubleTapCount = 0;
    Duration? committedSeek;

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: PlayerTouchGestureLayer(
            onTap: () => tapCount++,
            onDoubleTapDown: (_) => doubleTapCount++,
            allowHorizontalSeek: true,
            currentPosition: const Duration(seconds: 60),
            totalDuration: const Duration(minutes: 10),
            onHorizontalSeekCommit: (d) => committedSeek = d,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    // 1. Top edge zone (< 44pt) drag must be ignored completely
    await tester.dragFrom(const Offset(160, 20), const Offset(0, 140));
    await tester.pump();
    expect(calls.where((c) => c.method == 'setBrightness'), isEmpty);
    expect(calls.where((c) => c.method == 'setVolume'), isEmpty);

    // 2. Bottom edge zone (> height - 36pt = 354pt) drag must be ignored completely
    await tester.dragFrom(const Offset(660, 372), const Offset(0, -140));
    await tester.pump();
    expect(calls.where((c) => c.method == 'setBrightness'), isEmpty);
    expect(calls.where((c) => c.method == 'setVolume'), isEmpty);

    // 3. Horizontal drag (with slight vertical drift) locks horizontal and never touches brightness/volume
    await tester.dragFrom(const Offset(200, 200), const Offset(220, -24));
    await tester.pump();
    expect(calls.where((c) => c.method == 'setBrightness'), isEmpty);
    expect(calls.where((c) => c.method == 'setVolume'), isEmpty);
    expect(committedSeek, isNotNull);
    expect(committedSeek!.inSeconds, greaterThan(60));

    // 4. Single tap toggles OSD cleanly
    await tester.tapAt(const Offset(420, 200));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tapCount, 1);

    // 5. Double tap triggers double-tap handler cleanly
    await tester.tapAt(const Offset(420, 200));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(const Offset(420, 200));
    await tester.pump(const Duration(milliseconds: 100));
    expect(doubleTapCount, 1);

    // 6. TV mode disables mobile touch brightness/volume gestures completely
    calls.clear();
    CupoDeviceProfile.debugOverrideIsMobileTouch = null;
    CupoDeviceProfile.debugOverrideIsTv = true;
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: PlayerTouchGestureLayer(
            onTap: () => tapCount++,
            onDoubleTapDown: (_) => doubleTapCount++,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.dragFrom(const Offset(180, 240), const Offset(0, -120));
    await tester.dragFrom(const Offset(660, 240), const Offset(0, -120));
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls.where((c) => c.method == 'beginSession'), isEmpty);
    expect(calls.where((c) => c.method == 'setBrightness'), isEmpty);
    expect(calls.where((c) => c.method == 'setVolume'), isEmpty);
    expect(
      find.byKey(const ValueKey('player_gesture_hud_opacity')),
      findsNothing,
    );
  });

  testWidgets(
      'LivePage displays QR push entry copy and hot-refreshes channel grid when LAN push imports M3U / TXT live sources',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_live_page_qr_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    tester.view.physicalSize = const Size(1024, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: LivePage(
            sourceManager: manager,
            onGoSettings: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    // Empty state explicitly promotes LAN QR live source push
    expect(find.text('手机扫码推送直播源'), findsOneWidget);

    // Push M3U live source via LanPushServer helper -> LivePage hot-refreshes immediately
    const sampleM3u = '''
#EXTM3U
#EXTINF:-1 group-title="央视",CCTV-1
http://127.0.0.1/live/cctv1.m3u8
#EXTINF:-1 group-title="央视",CCTV-6
http://127.0.0.1/live/cctv6.m3u8
''';
    await tester.runAsync(() async {
      final res = await LanPushServer.applyPayloadToSourceManager(
        manager,
        const LanPushPayload(
          type: LanPushType.liveText,
          name: '扫码M3U频道',
          value: sampleM3u,
        ),
      );
      expect(res.ok, isTrue);
      expect(res.channelCount, 2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('扫码M3U频道'), findsOneWidget);
    expect(find.text('央视 (2)'), findsOneWidget);
    expect(find.text('CCTV-1'), findsOneWidget);
    expect(find.text('CCTV-6'), findsOneWidget);
    expect(find.byKey(const ValueKey('live_lan_push_btn')), findsOneWidget);

    // Push a second TVBox TXT live source -> auto-switches and renders new channels
    const sampleTxt = '''
精选卫视,#genre#
湖南卫视,http://127.0.0.1/live/hn.m3u8
''';
    await tester.runAsync(() async {
      final res = await LanPushServer.applyPayloadToSourceManager(
        manager,
        const LanPushPayload(
          type: LanPushType.liveText,
          name: '扫码TXT频道',
          value: sampleTxt,
        ),
      );
      expect(res.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('扫码TXT频道'), findsOneWidget);
    expect(find.text('精选卫视 (1)'), findsOneWidget);
    expect(find.text('湖南卫视'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'PlayerTouchGestureLayer: restores brightness on background, resamples updated system brightness on resume, and never clobbers new brightness on exit',
      (WidgetTester tester) async {
    CupoDeviceProfile.debugOverrideIsMobileTouch = true;
    addTearDown(CupoDeviceProfile.resetForTesting);

    var mockSystemBrightness = 0.35;
    final calls = <MethodCall>[];
    const channel = MethodChannel(PlayerDeviceControls.channelName);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getBrightness':
          return mockSystemBrightness;
        case 'getVolume':
          return 0.50;
        default:
          return null;
      }
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: PlayerTouchGestureLayer(
            onTap: () {},
            onDoubleTapDown: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    // 1. User swipes left half upward to set custom playback brightness.
    await tester.dragFrom(const Offset(180, 260), const Offset(0, -100));
    await tester.pump(const Duration(milliseconds: 800));
    final setBeforeBg =
        calls.where((c) => c.method == 'setBrightness').toList();
    expect(setBeforeBg, isNotEmpty);
    final customBrightness =
        ((setBeforeBg.last.arguments as Map)['brightness'] as num).toDouble();
    expect(customBrightness, greaterThan(0.65));

    // 2. App transitions to inactive -> paused: restores initial 0.35 once (no duplicate on paused).
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();

    final resetOnBg =
        calls.where((c) => c.method == 'resetBrightness').toList();
    expect(resetOnBg, hasLength(1));
    expect(
      ((resetOnBg.single.arguments as Map)['brightness'] as num).toDouble(),
      closeTo(0.35, 0.001),
    );

    // 3. User raises system brightness in Control Center to 0.85 while backgrounded,
    //    then returns to app -> resamples 0.85 baseline & re-applies custom playback brightness.
    mockSystemBrightness = 0.85;
    final setCountBeforeResume =
        calls.where((c) => c.method == 'setBrightness').length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final setAfterResume =
        calls.where((c) => c.method == 'setBrightness').toList();
    expect(setAfterResume.length, greaterThan(setCountBeforeResume));
    expect(
      ((setAfterResume.last.arguments as Map)['brightness'] as num).toDouble(),
      closeTo(customBrightness, 0.001),
    );

    // 4. Exiting player restores the NEW 0.85 baseline (never clobbering with stale 0.35!).
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));

    final allResets =
        calls.where((c) => c.method == 'resetBrightness').toList();
    expect(allResets, hasLength(2));
    expect(
      ((allResets.last.arguments as Map)['brightness'] as num).toDouble(),
      closeTo(0.85, 0.001),
    );
  });

  testWidgets(
      'PlayerTouchGestureLayer: rapid resumed->inactive while getBrightness is in flight never writes custom brightness back in background',
      (WidgetTester tester) async {
    CupoDeviceProfile.debugOverrideIsMobileTouch = true;
    addTearDown(CupoDeviceProfile.resetForTesting);

    Completer<double?>? pendingResumeSample;
    final calls = <MethodCall>[];
    const channel = MethodChannel(PlayerDeviceControls.channelName);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getBrightness':
          if (pendingResumeSample != null) {
            return pendingResumeSample.future;
          }
          return 0.40;
        case 'getVolume':
          return 0.50;
        default:
          return null;
      }
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: PlayerTouchGestureLayer(
            onTap: () {},
            onDoubleTapDown: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    // User adjusts custom brightness, then backgrounds the app.
    await tester.dragFrom(const Offset(180, 260), const Offset(0, -100));
    await tester.pump(const Duration(milliseconds: 800));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();

    // App briefly resumes (getBrightness in flight), then immediately goes inactive again.
    final setCountBeforeRace =
        calls.where((c) => c.method == 'setBrightness').length;
    pendingResumeSample = Completer<double?>();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();

    // Now the stale getBrightness completes while already backgrounded -> must NOT call setBrightness!
    pendingResumeSample.complete(0.90);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(
      calls.where((c) => c.method == 'setBrightness').length,
      setCountBeforeRace,
    );
  });

  testWidgets(
      'LivePage auto-plays last watched channel on first entry, stays on list after Back (no loop), and re-arms only after leaving & re-entering tab',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_live_auto_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    const sampleM3u = '''
#EXTM3U
#EXTINF:-1 group-title="央视",CCTV-1
http://127.0.0.1/live/cctv1.m3u8
#EXTINF:-1 group-title="央视",CCTV-6
http://127.0.0.1/live/cctv6.m3u8
''';
    await tester.runAsync(() async {
      final imported = await manager.importLivePlaylistText(
        sampleM3u,
        name: '家庭直播',
      );
      await storage.setLastLiveChannel(
        sourceUrl: imported.source.url,
        groupName: '央视',
        channelName: 'CCTV-6',
      );
    });

    final launched = <({int groupIndex, int channelIndex, String channelName})>[];
    Completer<void>? activePlayerRoute;

    Future<void> launchMockPlayer(
      List<LiveGroup> groups,
      int gIdx,
      int cIdx,
      String sourceUrl,
    ) {
      launched.add((
        groupIndex: gIdx,
        channelIndex: cIdx,
        channelName: groups[gIdx].channels[cIdx].name,
      ));
      activePlayerRoute = Completer<void>();
      return activePlayerRoute!.future;
    }

    Widget buildHost(bool isActive) => MaterialApp(
          theme: CupoTheme.build(),
          home: Scaffold(
            body: LivePage(
              sourceManager: manager,
              isActiveTab: isActive,
              onGoSettings: () {},
              onOpenLivePlayer: launchMockPlayer,
            ),
          ),
        );

    // 1. Entering Live tab directly auto-plays saved last channel (CCTV-6).
    await tester.pumpWidget(buildHost(true));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('CCTV-1'), findsOneWidget);
    expect(launched, hasLength(1));
    expect(launched.single.channelName, 'CCTV-6');

    // 2. User presses Back from PlayerPage -> returns to Live channel list without looping!
    activePlayerRoute!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(launched, hasLength(1));
    expect(find.text('CCTV-1'), findsOneWidget);

    // 3. Switching away to another tab and coming back re-arms auto-play cleanly.
    await tester.pumpWidget(buildHost(false));
    await tester.pump();
    await tester.pumpWidget(buildHost(true));
    await tester.pump();
    await tester.pump();
    expect(launched, hasLength(2));
    activePlayerRoute!.complete();
    await tester.pump();

    // 4. Disabling liveAutoPlayOnEnter prevents auto-play on next tab entry.
    await storage.setLiveAutoPlayOnEnter(false);
    await tester.pumpWidget(buildHost(false));
    await tester.pump();
    await tester.pumpWidget(buildHost(true));
    await tester.pump();
    await tester.pump();
    expect(launched, hasLength(2));
  });

  testWidgets(
      'CupoShell lights red dot on Settings when silent update check finds newer release and SettingsPage displays update card',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_update_ui_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();

    final updater = UpdateService(
      currentVersion: '1.0.19',
      textFetcher: (_) async => jsonEncode({
        'version': '1.0.20',
        'build': 21,
        'tag': 'v1.0.20',
        'notes': '新版本带来更快直播起播与画幅记忆',
        'assets': [
          {
            'name': 'CupO-X-v1.0.20-android-arm64_v8a.apk',
            'sha256':
                'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
            'size': 1024,
            'url':
                'https://github.com/kbykb/CupO-X/releases/download/v1.0.20/CupO-X-v1.0.20-android-arm64_v8a.apk',
          },
        ],
      }),
    );

    final manager = SourceManager(
      storage: storage,
      updateService: updater,
    );
    await manager.init();

    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: manager));
    await tester.pump();

    expect(find.byKey(const ValueKey('settings_update_dot')), findsNothing);

    await tester.runAsync(() => updater.checkForUpdate(silent: true));
    await tester.pump();

    // Red dot appears on Settings nav icon in CupoShell without interrupting dialog!
    expect(find.byKey(const ValueKey('settings_update_dot')), findsOneWidget);

    // Navigate to Settings and verify About & Update card renders new version + channel
    await tester.tap(find.text('导入订阅'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byKey(const ValueKey('settings_about_update_card')), findsOneWidget);
    expect(find.text('新版 v1.0.20'), findsOneWidget);
    expect(find.byKey(const ValueKey('settings_check_update_btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings_install_update_btn')), findsOneWidget);
  });

  testWidgets(
      'TV CupoShell rail traversal past Live (4) to Settings (5) never triggers LivePage fullscreen auto-play while rail is focused',
      (WidgetTester tester) async {
    final env = await _createSeededTvEnv(tester);
    addTearDown(() => env.tempDir.deleteSync(recursive: true));

    await tester.runAsync(() async {
      await env.manager.importLivePlaylistText(
        '#EXTM3U\n#EXTINF:-1 group-title="央视",CCTV-1\nhttp://127.0.0.1/cctv1.m3u8\n',
        name: '客厅直播',
      );
    });

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: env.manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    // Open left rail -> step down to Live (index 4) and pause > 120ms so rail
    // auto-switches tab index to 4 while _railFocused is still true.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    for (var i = 0; i < 4; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pump(const Duration(milliseconds: 200));

    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      4,
    );
    // LivePage must NOT be marked active while rail is focused -> zero fullscreen hijack!
    final liveWidget = tester.widget<LivePage>(find.byType(LivePage));
    expect(liveWidget.isActiveTab, isFalse);

    // Step down once more to Settings (index 5) smoothly.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      5,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Zero-source SearchPage renders friendly QR & Settings onboarding (TV focus lands on QR button) and auto-unlocks search after importing a site',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_zero_search_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    var wentSettings = false;
    final searchKey = GlobalKey<SearchPageState>();

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: SearchPage(
            key: searchKey,
            sourceManager: manager,
            forceTvMode: true,
            onOpenDetail: (_) {},
            onGoSettings: () => wentSettings = true,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey('search_empty_no_sites_card')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('search_empty_qr_btn')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('search_empty_settings_btn')),
      findsOneWidget,
    );
    expect(find.textContaining('可按右键点选上方中文联想片名'), findsNothing);

    // TV initial focus targets QR onboarding button directly
    expect(searchKey.currentState!.focusInitialTvTarget(), isTrue);
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('search_empty_settings_btn')));
    await tester.pump();
    expect(wentSettings, isTrue);

    // Once a site is added, SearchPage immediately switches to the TV keyboard search UI
    await tester.runAsync(() async {
      await manager.addCustomSite(
        const SiteConfig(
          key: 'demo_cms',
          name: '演示影视',
          type: SiteType.cmsJson,
          apiUrl: 'https://demo.example.com/api.php/provide/vod',
        ),
      );
    });
    await tester.pump();
    expect(
      find.byKey(const ValueKey('search_empty_no_sites_card')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('tv_search_display')), findsOneWidget);
  });

  testWidgets(
      'SettingsPage promotes top update banner on first screen and keeps update button focused without dropping TV focus while busy',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_set_upd_focus_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();

    var checkCount = 0;
    final secondCheckGate = Completer<String>();
    final updater = UpdateService(
      currentVersion: '1.0.19',
      textFetcher: (_) {
        checkCount++;
        if (checkCount == 1) {
          return Future.value(
            jsonEncode({
              'version': '1.0.20',
              'build': 21,
              'tag': 'v1.0.20',
              'notes': 'v1.0.20 全面排雷升级',
              'assets': [
                {
                  'name': 'CupO-X-v1.0.20-android-arm64_v8a.apk',
                  'sha256':
                      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
                  'size': 2048,
                  'url':
                      'https://github.com/kbykb/CupO-X/releases/download/v1.0.20/CupO-X-v1.0.20-android-arm64_v8a.apk',
                },
              ],
            }),
          );
        }
        return secondCheckGate.future;
      },
    );

    final manager = SourceManager(storage: storage, updateService: updater);
    await manager.init();
    await tester.runAsync(() => updater.checkForUpdate(silent: true));

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(body: SettingsPage(sourceManager: manager)),
      ),
    );
    await tester.pump();

    // Top banner appears immediately above the TV Quick Actions card!
    final bannerFinder = find.byKey(const ValueKey('settings_top_update_banner'));
    final quickCardFinder = find.byKey(const ValueKey('settings_quick_quark_qr'));
    expect(bannerFinder, findsOneWidget);
    expect(
      find.byKey(const ValueKey('settings_top_install_update_btn')),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(bannerFinder).dy,
      lessThan(tester.getTopLeft(quickCardFinder).dy),
    );

    // Focus bottom check-update button, press Enter -> busy state must NOT drop focus!
    final checkBtnFinder = find.byKey(const ValueKey('settings_check_update_btn'));
    await tester.ensureVisible(checkBtnFinder);
    await tester.pumpAndSettle();

    final btnFocus = Focus.of(
      tester.element(
        find.descendant(of: checkBtnFinder, matching: find.text('检查更新')),
      ),
    );
    btnFocus.requestFocus();
    await tester.pump();
    expect(btnFocus.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(updater.isBusy, isTrue);
    expect(find.text('正在检查...'), findsOneWidget);
    expect(btnFocus.hasFocus, isTrue);
    expect(FocusManager.instance.primaryFocus, equals(btnFocus));

    secondCheckGate.complete(
      jsonEncode({
        'version': '1.0.20',
        'tag': 'v1.0.20',
        'assets': const [],
      }),
    );
    await tester.pumpAndSettle();
  });

  testWidgets(
      'HomePage zero-source onboarding includes direct QR push button and LivePage load-error state shows focusable Retry + QR buttons',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupox_home_live_err_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    // 1. HomePage zero-source onboarding exposes direct QR push CTA
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: HomePage(
            sourceManager: manager,
            onOpenDetail: (_) {},
            onPlayItem: (_) {},
            onResumeHistory: (_) {},
            onGoSettings: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey('home_onboarding_lan_push_btn')),
      findsOneWidget,
    );

    // 2. LivePage load error state exposes Retry & QR buttons
    await tester.runAsync(() async {
      await manager.addCustomLiveSource(
        const LiveSourceConfig(
          name: '坏链直播源',
          url: 'file:///nonexistent_cupox_live_playlist_12345.m3u',
        ),
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: LivePage(
            sourceManager: manager,
            onGoSettings: () {},
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('live_error_retry_load_btn')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('live_error_scan_btn')), findsOneWidget);
  });

  test('EpisodePickerHelper pure layout decision & variety pan title formatting', () {
    expect(EpisodePickerHelper.visualLength('01'), 2);
    expect(EpisodePickerHelper.visualLength('第01集'), 6);
    expect(
      EpisodePickerHelper.visualLength('2026.10.29_第3期_加更版_4K'),
      26,
    );

    // Short drama/anime routes stay in compact multi-column grid mode.
    expect(
      EpisodePickerHelper.hasLongTitles(const ['第01集', '第02集', 'EP03', '04']),
      isFalse,
    );
    expect(
      EpisodePickerHelper.hasLongTitles(const ['[百度] 4K HDR', '[百度] 资源2']),
      isFalse,
    );
    // 40-episode drama with a single moderately longer finale stays compact.
    expect(
      EpisodePickerHelper.hasLongTitles([
        for (var i = 1; i <= 39; i++) '第${i.toString().padLeft(2, '0')}集',
        '第40集大结局彩蛋',
      ]),
      isFalse,
    );

    // Variety / cloud long names trigger full-title flexible layout.
    expect(
      EpisodePickerHelper.hasLongTitles(const [
        '2026.10.29_第3期（上）正片_4K',
        '2026.10.29_第3期_加更版_4K',
      ]),
      isTrue,
    );
    expect(
      EpisodePickerHelper.hasLongTitles(const [
        '2026.10.29 正片',
        '2026.11.05 抢鲜版',
      ]),
      isTrue,
    );
    expect(
      EpisodePickerHelper.hasLongTitles(const [
        '先导片',
        '2026.10.29_第1期_正片_4K',
      ]),
      isTrue,
    );

    // Column counts across all 5 platform widths.
    expect(
      EpisodePickerHelper.columnCountForWidth(328, isLongTitleMode: true),
      1,
    );
    expect(
      EpisodePickerHelper.columnCountForWidth(459, isLongTitleMode: true),
      1,
    );
    expect(
      EpisodePickerHelper.columnCountForWidth(460, isLongTitleMode: true),
      2,
    );
    expect(
      EpisodePickerHelper.columnCountForWidth(780, isLongTitleMode: true),
      2,
    );
    expect(
      EpisodePickerHelper.columnCountForWidth(1248, isLongTitleMode: true),
      2,
    );

    expect(
      EpisodePickerHelper.columnCountForWidth(328, isLongTitleMode: false),
      3,
    );
    expect(
      EpisodePickerHelper.columnCountForWidth(400, isLongTitleMode: false),
      4,
    );
    expect(
      EpisodePickerHelper.columnCountForWidth(780, isLongTitleMode: false),
      5,
    );
    expect(
      EpisodePickerHelper.columnCountForWidth(1248, isLongTitleMode: false),
      6,
    );

    final longNarrow = EpisodePickerHelper.resolveLayout(
      labels: const ['2026.10.29_第3期_加更版_4K'],
      availableWidth: 328,
    );
    expect(
      longNarrow,
      const EpisodeLayoutSpec(
        isLongTitleMode: true,
        columnCount: 1,
        maxLines: 4,
      ),
    );

    final shortDesktop = EpisodePickerHelper.resolveLayout(
      labels: const ['第01集', '第02集'],
      availableWidth: 1248,
    );
    expect(
      shortDesktop,
      const EpisodeLayoutSpec(
        isLongTitleMode: false,
        columnCount: 6,
        maxLines: 1,
      ),
    );

    // Variety cloud files keep their full distinguishing edition label.
    expect(
      DetailPage.formatEpisodeChipLabel(
        const PlayEpisode(
          name: '2026.10.29_第3期（下）加更版_4K',
          url: 'https://pan.quark.cn/s/ep2',
          panProvider: 'quark',
          panFileName: '2026.10.29_第3期（下）加更版_4K.mkv',
        ),
        maxLen: 160,
      ),
      '[夸克] 2026.10.29_第3期（下）加更版_4K',
    );
    expect(
      DetailPage.formatEpisodeChipLabel(
        const PlayEpisode(
          name: '2026.10.29_第3期（下）加长完整版_4K',
          url: 'https://pan.quark.cn/s/ep3',
          panProvider: 'quark',
          panFileName: '2026.10.29_第3期（下）加长完整版_4K.mkv',
        ),
        maxLen: 160,
      ),
      '[夸克] 2026.10.29_第3期（下）加长完整版_4K',
    );

    // Movie extended / complete editions purify normally and preserve 加长版 spec.
    expect(
      DetailPage.formatEpisodeChipLabel(
        const PlayEpisode(
          name: '指环王.2001.加长版.2160p.REMUX.mkv',
          url: 'https://pan.quark.cn/s/lotr1',
          panProvider: 'quark',
        ),
        maxLen: 160,
      ),
      '[夸克] 4K 原盘 加长版',
    );
    expect(
      DetailPage.formatEpisodeChipLabel(
        const PlayEpisode(
          name: '指环王.2001.完整版.2160p.HDR.mkv',
          url: 'https://pan.quark.cn/s/lotr2',
          panProvider: 'quark',
        ),
        maxLen: 160,
      ),
      '[夸克] 4K HDR',
    );

    // Bare provider names without index fall back to panFileName (aligned with DetailPage).
    expect(
      EpisodePickerHelper.tileLabel(
        const PlayEpisode(
          name: '夸克网盘',
          url: 'https://pan.quark.cn/s/raw1',
          panProvider: 'quark',
          panFileName: '2026.10.29_第3期_加更版_4K.mkv',
        ),
      ),
      '2026.10.29_第3期_加更版_4K.mkv',
    );
    expect(
      EpisodePickerHelper.tileLabel(
        const PlayEpisode(
          name: 'UC网盘',
          url: 'https://drive.uc.cn/s/raw2',
          panProvider: 'uc',
          panFileName: '2026.10.29_第3期_沉浸版_4K.mkv',
        ),
      ),
      '2026.10.29_第3期_沉浸版_4K.mkv',
    );
    expect(
      EpisodePickerHelper.tileLabel(
        const PlayEpisode(
          name: '百度网盘',
          url: 'https://pan.baidu.com/s/raw3',
          panProvider: 'baidu',
          panFileName: '2026.10.29_第3期_抢鲜版_4K.mkv',
        ),
      ),
      '2026.10.29_第3期_抢鲜版_4K.mkv',
    );
  });

  testWidgets(
      'PlayerEpisodeSheet adapts short compact multi-col grid & 96-ep long 1/2-col flexible-height ListView across 360x640, 812x375, 960x540, 1280x720, 1280x800 with TV D-Pad & zero overflow',
      (WidgetTester tester) async {
    final longEpisodes = List<PlayEpisode>.generate(96, (i) {
      if (i == 0) {
        return const PlayEpisode(
          name: '先导片',
          url: 'https://pan.quark.cn/s/ep0',
          panProvider: 'quark',
          panFileName: '先导片_嘉宾初见_4K.mkv',
        );
      }
      if (i == 1) {
        return const PlayEpisode(
          name: '2026.10.29_第3期_加更版_4K',
          url: 'https://pan.quark.cn/s/ep1',
          panProvider: 'quark',
          panFileName: '2026.10.29_第3期_加更版_4K.mkv',
        );
      }
      if (i == 2) {
        return const PlayEpisode(
          name: '2026.10.29_第3期（上）正片_沉浸纯享版_杜比视界_4K',
          url: 'https://pan.quark.cn/s/ep2',
          panProvider: 'quark',
          panFileName: '2026.10.29_第3期（上）正片_沉浸纯享版_杜比视界_4K.mkv',
        );
      }
      if (i == 3) {
        return const PlayEpisode(
          name:
              '2026.11.05_第4期（下）抢鲜加长未播花絮纯享无删减完整版_2160p_WEB-DL_H265_DV_HDR10Plus_DDP5.1_Atmos_MultiSub_ExtraLongTorrentReleaseName_4K',
          url: 'https://pan.quark.cn/s/ep3',
          panProvider: 'quark',
          panFileName:
              '2026.11.05_第4期（下）抢鲜加长未播花絮纯享无删减完整版_2160p_WEB-DL_H265_DV_HDR10Plus_DDP5.1_Atmos_MultiSub_ExtraLongTorrentReleaseName_4K.mkv',
        );
      }
      final editions = ['正片', '加更版', '沉浸版', '抢鲜版'];
      final epNum = (i ~/ 4) + 1;
      final title =
          '2026.11.${(1 + (i % 28)).toString().padLeft(2, '0')}_第$epNum期_${editions[i % 4]}_4K';
      return PlayEpisode(
        name: title,
        url: 'https://pan.quark.cn/s/ep$i',
        panProvider: 'quark',
        panFileName: '$title.mkv',
      );
    });
    final longSource = PlaySource(name: '夸克网盘', episodes: longEpisodes);

    final selectedIndices = <int>[];
    Future<void> pumpSheetAt(
      Size viewport, {
      required PlaySource source,
      double bottomInset = 0,
    }) async {
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: MediaQuery(
            data: MediaQueryData(
              size: viewport,
              padding: EdgeInsets.only(bottom: bottomInset),
              viewPadding: EdgeInsets.only(bottom: bottomInset),
            ),
            child: Scaffold(
              body: PlayerEpisodeSheet(
                key: ValueKey(
                  'sheet_${viewport.width.toInt()}x${viewport.height.toInt()}_${source.name}_${source.episodes.length}',
                ),
                source: source,
                currentEpisodeIndex: 0,
                onSelectEpisode: selectedIndices.add,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    // 1. Portrait phone (360x640, iOS SafeArea) -> 1-column full-width ListView,
    //    no redundant top preview bar, maxLines=4, softWrap=true, height >= 44dp.
    await pumpSheetAt(const Size(360, 640), source: longSource, bottomInset: 34);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('episode_long_list')), findsOneWidget);
    expect(find.byKey(const ValueKey('player_episode_preview_bar')), findsNothing);
    expect(find.textContaining('当前预览：'), findsNothing);

    final tile0Portrait = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_0')),
    );
    final tile1Portrait = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_1')),
    );
    // 1 column: tile 0 and tile 1 align horizontally & stack vertically.
    expect(tile0Portrait.left, closeTo(tile1Portrait.left, 1.0));
    expect(tile1Portrait.top, greaterThan(tile0Portrait.bottom));
    expect(tile0Portrait.width, greaterThan(300));
    expect(tile0Portrait.height, greaterThanOrEqualTo(44.0));
    expect(tile1Portrait.height, greaterThanOrEqualTo(44.0));

    final tile1Text = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey('player_episode_tile_1')),
        matching: find.byType(Text),
      ),
    );
    expect(tile1Text.data, '2026.10.29_第3期_加更版_4K');
    expect(tile1Text.softWrap, isTrue);
    expect(tile1Text.maxLines, 4);
    expect(tile1Text.overflow, TextOverflow.ellipsis);

    // Lightweight Tooltip (180ms) on long-press does NOT trigger episode switch.
    final tooltip1 = tester.widget<Tooltip>(
      find.descendant(
        of: find.byKey(const ValueKey('player_episode_tile_1')),
        matching: find.byType(Tooltip),
      ),
    );
    expect(tooltip1.waitDuration, const Duration(milliseconds: 180));
    expect(tooltip1.message, '2026.10.29_第3期_加更版_4K.mkv');
    await tester.longPress(find.byKey(const ValueKey('player_episode_tile_2')));
    await tester.pump(const Duration(milliseconds: 250));
    expect(selectedIndices, isEmpty);

    // Tap selects episode cleanly.
    await tester.tap(find.byKey(const ValueKey('player_episode_tile_1')));
    await tester.pump();
    expect(selectedIndices, [1]);
    selectedIndices.clear();

    // 2. Landscape phone (812x375, iOS SafeArea) -> 2 equal-height columns, 0 overflow.
    await pumpSheetAt(const Size(812, 375), source: longSource, bottomInset: 21);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('episode_long_list')), findsOneWidget);
    final tile0Land = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_0')),
    );
    final tile1Land = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_1')),
    );
    final tile2Land = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_2')),
    );
    expect(tile0Land.top, closeTo(tile1Land.top, 1.0));
    expect(tile0Land.height, closeTo(tile1Land.height, 0.5));
    expect(tile1Land.left, greaterThan(tile0Land.right));
    expect(tile2Land.top, greaterThan(tile0Land.bottom));

    // 3. Compact TV (960x540) -> 2 columns, 0 overflow, D-Pad cross-row navigation & Enter select.
    await pumpSheetAt(const Size(960, 540), source: longSource);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('episode_long_list')), findsOneWidget);
    final tile0Tv = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_0')),
    );
    final tile1Tv = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_1')),
    );
    expect(tile0Tv.top, closeTo(tile1Tv.top, 1.0));
    expect(tile1Tv.left, greaterThan(tile0Tv.right));

    // Initial autofocus is on tile 0 -> ArrowRight (tile 1) -> ArrowDown (tile 3) -> ArrowLeft (tile 2) -> Enter.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(selectedIndices, [2]);
    selectedIndices.clear();
    expect(tester.takeException(), isNull);

    // 4. Standard TV (1280x720) & Desktop/Tablet (1280x800) -> 2 columns, smooth 96-ep scroll, hover, 0 overflow.
    await pumpSheetAt(const Size(1280, 720), source: longSource);
    expect(tester.takeException(), isNull);
    await pumpSheetAt(const Size(1280, 800), source: longSource);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('episode_long_list')), findsOneWidget);
    final tile0Desk = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_0')),
    );
    final tile1Desk = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_1')),
    );
    final tile2Desk = tester.getRect(
      find.byKey(const ValueKey('player_episode_tile_2')),
    );
    expect(tile0Desk.top, closeTo(tile1Desk.top, 1.0));
    expect(tile1Desk.left, greaterThan(tile0Desk.right));
    expect(tile2Desk.top, greaterThan(tile0Desk.bottom));

    // Scroll deep into the 96-episode virtualized list with zero overflow.
    await tester.drag(
      find.byKey(const ValueKey('episode_long_list')),
      const Offset(0, -1800),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 5. Short episode names stay compact multi-column GridView (3 cols on 360x640, 6 cols on 1280x800).
    final shortSource = PlaySource(
      name: '非凡直连',
      episodes: List<PlayEpisode>.generate(
        30,
        (i) => PlayEpisode(
          name: '第${(i + 1).toString().padLeft(2, '0')}集',
          url: 'https://example.com/${i + 1}.m3u8',
        ),
      ),
    );
    await pumpSheetAt(const Size(360, 640), source: shortSource);
    expect(tester.takeException(), isNull);
    var shortGrid = tester.widget<GridView>(
      find.byKey(const ValueKey('episode_short_grid')),
    );
    var shortDelegate =
        shortGrid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
    expect(shortDelegate.crossAxisCount, 3);

    await pumpSheetAt(const Size(1280, 800), source: shortSource);
    expect(tester.takeException(), isNull);
    shortGrid = tester.widget<GridView>(
      find.byKey(const ValueKey('episode_short_grid')),
    );
    shortDelegate =
        shortGrid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
    expect(shortDelegate.crossAxisCount, 6);
    final shortTileText = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey('player_episode_tile_0')),
        matching: find.byType(Text),
      ),
    );
    expect(shortTileText.maxLines, 1);
  });

  testWidgets(
      'DetailPage renders 96-ep long titles in 1-col (360x640) & 2-col (812x375, 960x540, 1280x800) with maxLines=4, no preview bar, lightweight Tooltip, and compact short-route grid with 0 overflow',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupo_detail_ep_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final manager = (await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final m = SourceManager(storage: storage);
      await m.init();
      return m;
    }))!;

    final longEpisodes = List<PlayEpisode>.generate(96, (i) {
      if (i == 0) {
        return const PlayEpisode(
          name: '2026.10.29_第3期（上）正片_4K',
          url: 'https://example.com/v0.m3u8',
        );
      }
      if (i == 1) {
        return const PlayEpisode(
          name: '2026.10.29_第3期_加更版_4K',
          url: 'https://example.com/v1.m3u8',
        );
      }
      if (i == 2) {
        return const PlayEpisode(
          name: '2026.10.29_第3期_沉浸纯享版_无删减完整版_杜比视界_4K',
          url: 'https://example.com/v2.m3u8',
        );
      }
      return PlayEpisode(
        name: '2026.11.${(1 + (i % 28)).toString().padLeft(2, '0')}_第${i + 1}期_抢鲜版_4K',
        url: 'https://example.com/v$i.m3u8',
      );
    });
    final shortEpisodes = List<PlayEpisode>.generate(
      24,
      (i) => PlayEpisode(
        name: '第${(i + 1).toString().padLeft(2, '0')}集',
        url: 'https://example.com/s$i.m3u8',
      ),
    );
    final varietyVod = VodItem(
      id: 'variety_96',
      siteKey: 'cms_var',
      siteName: '综艺直连',
      title: '再见爱人第六季',
      playSources: [
        PlaySource(name: '综艺长标题线路', episodes: longEpisodes),
        PlaySource(name: '常规短集名线路', episodes: shortEpisodes),
      ],
    );

    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    for (final entry in const [
      (size: Size(360, 640), expectedCols: 1),
      (size: Size(812, 375), expectedCols: 2),
      (size: Size(960, 540), expectedCols: 2),
      (size: Size(1280, 800), expectedCols: 2),
    ]) {
      tester.view.physicalSize = entry.size;
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: DetailPage(
            key: ValueKey(
              'detail_vp_${entry.size.width.toInt()}x${entry.size.height.toInt()}',
            ),
            sourceManager: manager,
            initialItem: varietyVod,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Top preview bar is completely removed to maximize vertical list space.
      expect(
        find.byKey(const ValueKey('detail_episode_preview_bar')),
        findsNothing,
      );
      expect(find.textContaining('当前预览：'), findsNothing);
      expect(find.byKey(const ValueKey('episode_long_list')), findsOneWidget);

      final tile0Finder = find.byKey(const ValueKey('detail_episode_tile_0'));
      final tile1Finder = find.byKey(const ValueKey('detail_episode_tile_1'));
      await tester.ensureVisible(tile1Finder);
      await tester.pumpAndSettle();

      final rect0 = tester.getRect(tile0Finder);
      final rect1 = tester.getRect(tile1Finder);
      expect(rect0.height, greaterThanOrEqualTo(44.0));
      expect(rect1.height, greaterThanOrEqualTo(44.0));
      if (entry.expectedCols == 1) {
        expect(rect0.left, closeTo(rect1.left, 1.0));
        expect(rect1.top, greaterThan(rect0.bottom));
      } else {
        expect(rect0.top, closeTo(rect1.top, 1.0));
        expect(rect0.height, closeTo(rect1.height, 0.5));
        expect(rect1.left, greaterThan(rect0.right));
      }

      final tile1Text = tester.widget<Text>(
        find.descendant(of: tile1Finder, matching: find.byType(Text)),
      );
      expect(tile1Text.data, '2026.10.29_第3期_加更版_4K');
      expect(tile1Text.softWrap, isTrue);
      expect(tile1Text.maxLines, 4);

      final tooltip = tester.widget<Tooltip>(
        find.descendant(of: tile1Finder, matching: find.byType(Tooltip)),
      );
      expect(tooltip.waitDuration, const Duration(milliseconds: 180));
      expect(tooltip.message, '2026.10.29_第3期_加更版_4K');

      // Long-press opens tooltip fallback without pushing PlayerPage.
      await tester.longPress(tile1Finder);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(DetailPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    // Switch to short-title route on 1280x800 -> compact multi-column GridView.
    final shortRouteFinder = find.byKey(const ValueKey('detail_route_1'));
    await tester.ensureVisible(shortRouteFinder);
    await tester.pumpAndSettle();
    await tester.tap(shortRouteFinder);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('episode_short_grid')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'DetailPage TV 960x540 pure D-Pad arrowDown auto-scrolls outer CustomScrollView into lower long-title episodes without ensureVisible',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('cupo_detail_dpad_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final manager = (await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final m = SourceManager(storage: storage);
      await m.init();
      return m;
    }))!;

    final longEpisodes = List<PlayEpisode>.generate(
      20,
      (i) => PlayEpisode(
        name:
            '2026.10.${(10 + i).toString().padLeft(2, '0')}_第${i + 1}期（下）加更纯享完整版_杜比视界_4K',
        url: 'https://example.com/tv_long_$i.m3u8',
      ),
    );
    final vod = VodItem(
      id: 'tv_dpad_long_20',
      siteKey: 'cms_tv',
      siteName: '综艺直连',
      title: '再见爱人第六季',
      playSources: [
        PlaySource(name: '综艺4K直连', episodes: longEpisodes),
      ],
    );

    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: DetailPage(
          sourceManager: manager,
          initialItem: vod,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Embedded episode collection must NOT register a dead nested Scrollable.
    final longListFinder = find.byKey(const ValueKey('episode_long_list'));
    expect(longListFinder, findsOneWidget);
    expect(
      find.descendant(
        of: longListFinder,
        matching: find.byType(Scrollable),
      ),
      findsNothing,
    );

    final outerScrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(outerScrollable.position.pixels, 0.0);

    // Pure D-Pad arrowDown navigation (no tester.ensureVisible):
    // 立即播放 -> 线路 pill -> row 0 (ep0) -> row 1 -> ... -> row 6+ (ep12+).
    for (var step = 0; step < 8; step++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }

    // Outer CustomScrollView MUST have auto-scrolled well past 0.
    expect(outerScrollable.position.pixels, greaterThan(0.0));

    // Identify which episode tile currently holds primaryFocus and assert it is
    // a lower-row tile that is visibly scrolled inside the 960x540 viewport.
    final primaryCtx = FocusManager.instance.primaryFocus?.context;
    expect(primaryCtx, isNotNull);
    int? focusedEpIndex;
    for (var i = 0; i < longEpisodes.length; i++) {
      final tileFinder = find.byKey(ValueKey('detail_episode_tile_$i'));
      if (find
          .descendant(
            of: tileFinder,
            matching: find.byElementPredicate((e) => e == primaryCtx),
          )
          .evaluate()
          .isNotEmpty) {
        focusedEpIndex = i;
        break;
      }
    }
    expect(focusedEpIndex, isNotNull);
    expect(focusedEpIndex!, greaterThanOrEqualTo(8));

    final focusedRect = tester.getRect(
      find.byKey(ValueKey('detail_episode_tile_$focusedEpIndex')),
    );
    expect(focusedRect.top, greaterThanOrEqualTo(0.0));
    expect(focusedRect.bottom, lessThanOrEqualTo(540.0));
    expect(tester.takeException(), isNull);
  });
}

class _MockTvAutoSearchCmsEngine extends CmsSourceEngine {
  _MockTvAutoSearchCmsEngine() : super(httpClient: HttpClient());

  final List<String> queriedKeywords = [];

  @override
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    queriedKeywords.add(keyword);
    if (keyword == 'XCLF' || keyword == '小城良方') {
      return [
        VodItem(
          id: 'tv_1',
          siteKey: site.key,
          siteName: site.name,
          title: '小城良方',
          remarks: '4K HDR',
          score: '8.8',
        ),
      ];
    }
    return const [];
  }
}

class _MockTvPinyinSuggestService extends PinyinSuggestService {
  @override
  Future<List<String>> suggest(
    String query, {
    Iterable<String> localTitles = const [],
    int limit = 8,
  }) async {
    if (query.trim().toLowerCase() == 'xclf') {
      return const ['小城良方', '小城良方幕后'];
    }
    return const [];
  }
}

class _MockMissingPosterPanEngine extends PanSiteEngine {
  @override
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    return const [
      VodItem(
        id: '132965',
        siteKey: 'wogg_4k',
        siteName: '玩偶哥哥 4K',
        title: '小城良方（臻彩）',
        posterUrl:
            'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg',
        remarks: '4K HDR 60帧',
      ),
      VodItem(
        id: '132964',
        siteKey: 'wogg_4k',
        siteName: '玩偶哥哥 4K',
        title: '小城良方',
        posterUrl: '',
        remarks: '完结',
      ),
      VodItem(
        id: '132999',
        siteKey: 'wogg_4k',
        siteName: '玩偶哥哥 4K',
        title: '无图新剧',
        posterUrl: '',
        remarks: '更新至2集',
      ),
    ];
  }
}

class _MockDoubanPosterMetaService extends MediaMetaService {
  _MockDoubanPosterMetaService({required super.storage});

  final List<String> queriedTitles = [];

  @override
  Future<MediaMeta?> fetchMeta(
    String rawTitle, {
    String rawYear = '',
  }) async {
    queriedTitles.add(rawTitle);
    if (rawTitle == '无图新剧') {
      return MediaMeta(
        cleanTitle: '无图新剧',
        posterUrl: 'https://img9.doubanio.com/douban_fallback.jpg',
        cachedAt: DateTime.now().millisecondsSinceEpoch,
      );
    }
    return null;
  }
}

class _MockWidgetPanResolver extends PanResolver {
  _MockWidgetPanResolver({
    required super.storage,
    required BaiduDriveEngine baiduDrive,
  }) : super(baiduDrive: baiduDrive);
}

class _MockWidgetBaiduEngine extends BaiduDriveEngine {
  @override
  Future<BaiduQrSession> createQrLoginSession() async {
    return const BaiduQrSession(
      sign: 'widget_sign',
      qrImageUrl: 'https://passport.baidu.com/v2/api/qrcode?sign=widget_sign',
      gid: 'MOCK-GID',
    );
  }

  @override
  Future<BaiduQrPollResult> pollQrLogin(BaiduQrSession session) async {
    return const BaiduQrPollResult(
      status: BaiduQrStatus.pending,
      message: '请使用手机百度 / 百度网盘 App 扫码',
    );
  }

  @override
  Future<CloudAccountInfo?> verifyCookie(String cookie) async {
    if (cookie.contains('svip')) {
      return const CloudAccountInfo(
        nickname: '测试SVIP',
        isVip: true,
        vipType: 2,
      );
    }
    return const CloudAccountInfo(
      nickname: '测试免费用户',
      isVip: false,
      vipType: 0,
    );
  }
}

class _MockChannelDoubanEngine extends DoubanDiscoveryEngine {
  BrowseFilterSelection? lastFilters;

  @override
  Future<HomePageData> fetchHome() async {
    return HomePageData(
      categories: DoubanDiscoveryEngine.defaultCategories,
      items: const [
        VodItem(
          id: 'd_init',
          siteKey: DoubanDiscoveryEngine.siteKey,
          siteName: DoubanDiscoveryEngine.siteName,
          title: '豆瓣初始片',
        ),
      ],
    );
  }

  @override
  Future<List<VodItem>> fetchCategory(
    String collectionId, {
    int page = 1,
    int pageSize = 20,
    BrowseFilterSelection? filters,
  }) async {
    if (page > 1) return const [];
    lastFilters = filters;
    if (filters != null && !filters.isEmpty) {
      if (filters.channel == 'tv') {
        return const [
          VodItem(
            id: 'd_tv_0',
            siteKey: DoubanDiscoveryEngine.siteKey,
            siteName: DoubanDiscoveryEngine.siteName,
            title: '豆瓣电视剧频道-片0',
          ),
        ];
      }
      if (filters.channel.isEmpty && filters.genreClass.isNotEmpty) {
        return [
          VodItem(
            id: 'd_all_genre_0',
            siteKey: DoubanDiscoveryEngine.siteKey,
            siteName: DoubanDiscoveryEngine.siteName,
            title: '豆瓣全部${filters.genreClass}-片0',
          ),
        ];
      }
    }
    return [
      VodItem(
        id: '${collectionId}_0',
        siteKey: DoubanDiscoveryEngine.siteKey,
        siteName: DoubanDiscoveryEngine.siteName,
        title: '$collectionId-片0',
      ),
    ];
  }
}

class _MockDoubanMultiCatBrowseEngine extends CmsSourceEngine {
  _MockDoubanMultiCatBrowseEngine() : super(httpClient: HttpClient());

  @override
  Future<HomePageData> fetchHome(SiteConfig site) async {
    return const HomePageData(
      categories: [
        VodCategory(typeId: 'movie_hot_gaia', typeName: '热播电影'),
        VodCategory(typeId: 'tv_hot', typeName: '热播剧集'),
        VodCategory(typeId: 'tv_global_best_weekly', typeName: '全球口碑'),
      ],
      items: [],
    );
  }

  @override
  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    return [
      VodItem(
        id: '${typeId}_1',
        siteKey: site.key,
        siteName: site.name,
        title: '$typeId-片0',
      ),
    ];
  }
}

class _MockPagedBrowseCmsEngine extends CmsSourceEngine {
  _MockPagedBrowseCmsEngine() : super(httpClient: HttpClient());

  @override
  Future<HomePageData> fetchHome(SiteConfig site) async {
    return HomePageData(
      categories: const [
        VodCategory(typeId: '1', typeName: '电影筛选'),
        VodCategory(typeId: '2', typeName: '电视筛选'),
        VodCategory(typeId: '3', typeName: '动漫'),
        VodCategory(typeId: '4', typeName: '综艺'),
      ],
      items: List<VodItem>.generate(
        30,
        (i) => VodItem(
          id: 'h_$i',
          siteKey: site.key,
          siteName: site.name,
          title: 'home-片$i',
        ),
      ),
    );
  }

  @override
  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    if (page > 1) return const [];
    final genre = filters?.genreClass ?? '';
    if (genre.isNotEmpty) {
      return List<VodItem>.generate(
        12,
        (i) => VodItem(
          id: '${typeId}_${genre}_$i',
          siteKey: site.key,
          siteName: site.name,
          typeName: genre,
          title: 'cat$typeId-$genre-片$i',
        ),
      );
    }
    return List<VodItem>.generate(
      36,
      (i) => VodItem(
        id: '${typeId}_$i',
        siteKey: site.key,
        siteName: site.name,
        title: 'cat$typeId-片$i',
      ),
    );
  }
}

class _MockManySearchCmsEngine extends CmsSourceEngine {
  _MockManySearchCmsEngine() : super(httpClient: HttpClient());

  @override
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    return List<VodItem>.generate(
      12,
      (i) => VodItem(
        id: 'c_$i',
        siteKey: site.key,
        siteName: site.name,
        title: '$keyword-CMS-$i',
      ),
    );
  }
}

class _MockManySearchPanEngine extends PanSiteEngine {
  @override
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    return List<VodItem>.generate(
      6,
      (i) => VodItem(
        id: 'p_$i',
        siteKey: site.key,
        siteName: site.name,
        title: '$keyword-玩偶-$i',
      ),
    );
  }
}

class _MockSuggestSearchCmsEngine extends CmsSourceEngine {
  _MockSuggestSearchCmsEngine() : super(httpClient: HttpClient());

  @override
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    if (keyword == '庆余年') {
      return [
        VodItem(
          id: '1001',
          siteKey: site.key,
          siteName: site.name,
          title: '庆余年',
          remarks: '4K',
          score: '8.0',
        ),
      ];
    }
    return const [];
  }
}

class _MockPinyinSuggestService extends PinyinSuggestService {
  @override
  Future<List<String>> suggest(
    String query, {
    Iterable<String> localTitles = const [],
    int limit = 8,
  }) async {
    if (query.trim().toLowerCase() == 'qyn') {
      return const ['庆余年', '庆余年第二季'];
    }
    return const [];
  }
}
