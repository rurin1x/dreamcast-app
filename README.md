<p align="center">
</p>

<h1 align="center">Dream Cast</h1>

<p align="center">
  Современный Android-клиент для просмотра аниме в озвучке Dream Cast.
</p>

<p align="center">
  <img alt="Flutter" src="https://img.shields.io/badge/Flutter-3.x-02569B?style=flat-square&logo=flutter&logoColor=white">
  <img alt="Android" src="https://img.shields.io/badge/Android-Material%203-3DDC84?style=flat-square&logo=android&logoColor=white">
  <img alt="License" src="https://img.shields.io/badge/License-GPLv3-blue?style=flat-square">
</p>

---
<br>
<p align="center">
  <a href="https://github.com/rurin1x/dreamcast-app/releases/latest">
    <img alt="Download APK" src="https://img.shields.io/badge/Download-APK-2ea44f?style=for-the-badge&logo=android&logoColor=white">
  </a>
</p>




## ⚠️ Региональные ограничения

Dream Cast может быть недоступен в некоторых странах и сетях из-за ограничений провайдеров.

Подтверждённые проблемы доступа:
**Россия,** Austria, Belgium, Canada, China, Czech Republic, Denmark, Estonia, France, Germany, Greece, Hong Kong, Hungary, India, Ireland, Italy, Japan, Luxembourg, Malta, Portugal, Romania, Slovakia, Slovenia, Spain, United Kingdom, United States Minor Outlying Islands и United States.

Если приложение не загружает релизы или видео — попробуйте использовать VPN (Финляндия или Нидерланды).



## Скриншоты

<p align="center">
  <img src="screenshots/home.jpg" width="30%">
  <img src="screenshots/detail.jpg" width="30%">
  <img src="screenshots/s_view.jpg" width="30%">

  
</p>
<p align="center">
    <img src="screenshots/library.jpg" width="30%">
    <img src="screenshots/calendar.jpg" width="30%">
    <img src="screenshots/settings.jpg" width="30%">
</p>

<p align="center">
  <img src="screenshots/player.jpg" width="90%">
</p>

<p align="center">
  <img src="screenshots/tv-home.png" width="90%">
  <img src="screenshots/tv-details.png" width="90%">
</p>

## Что умеет

- Просмотр серий в озвучке Dream Cast
- Постеры, описания и метаданные
- Поиск по тайтлам
- Закладки и библиотека
- Сохранение прогресса просмотра
- Поддержка HLS и DASH
- Picture-in-Picture
- Календарь релизов
- Уведомления о новых сериях
- Локальный кэш
- Поддержка Android TV и ТВ-приставок (качество видео зависит от того, поддерживает ли ваша приставка аппаратное декодирование AV1)


## Android TV

Приложение ставится и на телевизоры/приставки (Android TV, Google TV), не только на телефоны:

- В манифесте объявлены `android.software.leanback` и `android.hardware.touchscreen` как `required="false"`,
  добавлен `LEANBACK_LAUNCHER` и баннер `320×180` для лаунчера TV.
- Навигация пультом: карточки, списки и кнопки получают фокус по D-pad, у выбранного элемента
  подсветка с рамкой и увеличением; на главной, в поиске, библиотеке и календаре первая карточка
  получает фокус автоматически.
- Меню разделов на широком экране — по центру, только иконки; `←` с крайней левой карточки
  переводит фокус в меню, `→` возвращает обратно в контент.
- В плеере работают клавиши пульта: `Select`/`Enter`/`Space` — play/pause, `←`/`→` — ±10 секунд,
  `↑`/`↓` — показать/скрыть управление, кнопки `Play`/`Pause` на пульте.
- Сетка подстраивается под 10-foot UI (больше колонок, крупнее подписи) и учитывает overscan.
- Страница релиза без большой обложки сверху: постер рядом с названием крупнее, все действия
  («Смотреть», закладки, серии) доступны с пульта.

Проверить локально:

```bash
sdkmanager "system-images;android-36;android-tv;x86_64"
avdmanager create avd -n dreamcast_tv -k "system-images;android-36;android-tv;x86_64" -d tv_1080p
flutter emulators --launch dreamcast_tv
flutter run
```

Управление в эмуляторе TV — стрелки и Enter, как на пульте.



## Внутри

Приложение не использует WebView.
Все данные обрабатываются напрямую через парсер и локальный слой приложения:

```text
Dream Cast
→ Dio
→ HTML/API parser
→ PlayerJS decoder
→ Repository
→ Drift cache
→ Riverpod providers
→ Flutter UI
```

Основные технологии:

- Flutter / Dart
- Riverpod
- GoRouter
- Dio
- Drift
- Material 3
- dynamic_color
- video_player
- Workmanager
- flutter_local_notifications

## Сборка

Нужны Flutter SDK и Android Studio с Android SDK.

```bash
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
```

Для релизной сборки:

```bash
flutter build apk --release
```



## Структура

```text
lib/
  app/          запуск приложения, роутер, тема
  core/         база данных, сеть, настройки, логирование
  features/
    home/       главная страница
    library/    закладки и библиотека
    notifications/
    onboarding/
    player/
    profile/
    releases/   парсинг, репозитории и экраны тайтлов
    schedule/
    settings/
```

## Лицензия

Проект распространяется по лицензии GPLv3.

Некоторые идеи парсинга вдохновлены проектом [anicli-api](https://github.com/vypivshiy/anicli-api) (MIT License).

Реализация для приложения переписана на Dart.

## Благодарности

Спасибо Dream Cast за прекрасную озвучку, open-source сообществу за инструменты.
Спасибо людям, которые тестировали приложение и помогали находить проблемы на ранних этапах разработки.

---

<p align="center">
  Dream Cast · GPLv3 · 2026
</p>
