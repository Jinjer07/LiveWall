# Импорт обоев Wallpaper Engine

Как LiveWall переносит обои из Мастерской Steam (Wallpaper Engine, appid 431960) и что поддерживается.
Код: `Services/WEModel.swift` (классификация), `Services/WESceneConverter.swift` (сцены),
`Services/WEEffects.swift` + `Services/WECatalog.swift` (эффекты), `Engine/MetalSceneRenderer.swift` (отрисовка),
`Engine/SceneScriptHost.swift` (SceneScript), `Engine/SceneSoundPlayer.swift` (звук).

Уровни поддержки (`WESupport`): **native** — как в WE; **approximate** — близко, но упрощённо;
**noop** — объект не нужен на Mac и молча пропускается; **unsupported** — не переносится, причина пишется в заметки импорта.

## 1. Типы проектов (`project.json` → `WEProjectKind`)

| Тип | Признак | Поддержка | Как |
|---|---|---|---|
| scene | `"type": "scene"`, `scene.pkg` / `gifscene.pkg` | native/approximate | конвертируется в сцену LiveWall (Metal) |
| video | `"type": "video"` | native | видеофайл проигрывается как есть |
| web | `"type": "web"` | native | HTML в WebKit, свойства — через `wallpaperPropertyListener` |
| preset | нет `type`, есть `preset` и `dependency` | native для video/web | основной проект + значения пресета |
| application | `"type": "application"` | unsupported | программа для Windows (.exe) |

## 2. Версии

- Версия конвертера — `WESceneConverter.version` (сейчас 4). Сцены, сделанные старой версией,
  пересобираются при запуске (`SteamService.upgradeConvertedScenes`), настройки пользователя сохраняются.
- Текстуры `.tex`: блоки TEXB0001…0004 (RGBA8888, DXT1/3/5, R8, RG88, сжатые LZ4, вложенные PNG/JPEG/MP4),
  анимированные (TEXS) — в GIF.
- Модели `.mdl`: MDLV0013–0023; кости MDLS, анимации MDLA. MDLV0013 без костей (шаг вершины 20 байт) — запекается в картинку.
- Пакет `.pkg`: заголовок PKGV любой версии.

## 3. Объекты сцены (`scene.json` → `WEObjectKind`)

| Вид | Признак | Поддержка |
|---|---|---|
| image | `image` → модель с материалом | native |
| puppet | модель с `puppet` (.mdl с костями) | native (скелетная анимация) |
| solidlayer | `models/util/solidlayer.json` | native |
| fullscreenlayer | `models/util/fullscreenlayer.json` | native: эффекты ко всему кадру под слоем (слой постобработки) |
| composelayer | `models/util/composelayer.json` | native: эффекты к области под слоем |
| text | `text` | native, в т. ч. часы через SceneScript |
| particles | `particle` | native: система частиц WE (см. раздел 5) |
| sound | `sound` | native: loop / random / single, громкость и привязка к свойству |
| light, model (3D), group | — | unsupported / noop |

Привязки свойств объекта:
- `visible: {"user": "имя"}` или `{"user": {"name", "condition"}}` — видимость по свойству обоев (`SceneCond`);
- `alpha`, `color`, `volume`: `{"user": "имя", "value": …}` — значение берётся из свойства обоев;
- `{"script": "…", "scriptproperties": {…}}` у `alpha`, `visible`, `text`, `origin`, `scale`, `angles`, `color` —
  SceneScript в JavaScriptCore, 10 раз в секунду. Доступны `engine` (timeOfDay, runtime, userProperties, …),
  `input`, `shared`, `localStorage`, `WEMath`, `WEVector`, `WEColor`, `createScriptProperties()`.
  Скрипт с ошибкой отключается, слой остаётся со своим значением.
- Свойства сцены из `project.json` (`general.properties`) появляются в настройках обоев в LiveWall;
  их значения по умолчанию хранятся в сцене (`propDefaults`).

Режим смешивания слоя (`colorBlendMode`, 0…32) — та же таблица, что у эффектов: normal, multiply, screen, add — штатным
смешиванием Metal, остальные — точной формулой WE (чтение уже нарисованного через framebuffer fetch).

## 4. Эффекты (`effects/*/effect.json`)

Параметры по умолчанию, combo, имена-синонимы и слоты масок берутся из каталога `WECatalog.swift`, который строит
`tools/we_catalog.py` по папке `assets` Wallpaper Engine: сцены хранят только изменённые значения, остальное — в
аннотациях шейдеров. Сами ассеты WE в приложение не входят.

```
python3 tools/we_catalog.py <путь к assets>   # пишет Sources/LiveWall/Services/WECatalog.swift
```

| Эффект | Поддержка |
|---|---|
| waterwaves, waterripple, waterflow, foliagesway, shake, spin, swing, scroll, transform, twirl, skew, fisheye, iris, cloudmotion, perspective, refraction, depthparallax | native (сдвиг UV) |
| opacity, tint, pulse, filmgrain, chromaticaberration, colorkey, edgedetection, localcontrast, vhs | native (цвет) |
| shine, godrays, nitro, clouds, shimmer, glitter, watercaustics | native/approximate |
| blur, blurprecise, blurradial | approximate (mip-уровни) |
| blend | native, если смешивает с текстурой; с другим слоем — unsupported |
| motionblur | noop |
| xray, reflection, cursorripple, fluidsimulation, fire, lightshafts, blendgradient | unsupported |
| workshop/… (шейдер автора) | unsupported |

Все режимы смешивания эффектов 0…32 (`common_blending.h`) реализованы в `weBlend` шейдера.
До 12 эффектов на слой, по 16 параметров; маски — файлы `.fxm` рядом со сценой.

## 5. Частицы

Система частиц WE переносится как есть (`WEPSpec`, `Engine/WEParticles.swift`) и рисуется на Metal одним вызовом на систему.

| Часть | Поддержано |
|---|---|
| Эмиттеры | sphererandom, boxrandom: rate, instantaneous, duration, origin, directions, distancemin/max, speedmin/max, реакция на звук |
| Инициализаторы | lifetimerandom, sizerandom, alpharandom, colorrandom, velocityrandom, rotationrandom, angularvelocityrandom, turbulentvelocityrandom (с exponent) |
| Операторы | movement, angularmovement, alphafade, sizechange, alphachange, colorchange, oscillatealpha, oscillatesize, oscillateposition, turbulence, controlpointattract (точка, привязанная к курсору), vortex |
| Рендереры | sprite; spritetrail, rope, ropetrail — как вытянутые по скорости спрайты |
| Материал | additive / translucent, overbright, спрайт-листы (sequence, randomframe, once, sequencemultiplier) |
| Дочерние системы | static, eventfollow, eventspawn, eventdeath (probability, maxcount) |
| Экземпляр | origin, scale, angles, instanceoverride: rate, count, size, speed, lifetime, alpha, colorn |

Текстуры из пакета обоев переносятся как есть (одноканальные R8 — как белый с прозрачностью, как в WE).
Встроенные текстуры WE (`particle/halo`, `particle/nature/rain1`, `particle/fog/fog1`…) в пакетах не лежат и в
LiveWall не входят — их заменяют процедурные похожие: halo, drop, rain, smoke, debris, leaf, petal, bubble, star,
flame, beam, shafts, lightning (`WEParticleImport.builtinKind`). Частицы-преломление не рисуются.

## 6. Нагрузка

- Лучи (shine, godrays) считаются в отдельном проходе в 4 раза меньшего разрешения и только читаются основным шейдером.
- Ограничитель: если кадр сцены занимает у видеокарты больше ~9 мс, частота снижается до 30 кадров, больше ~20 мс — до 20.

## 7. Что пока не переносится

Шейдеры авторов (`effects/workshop/…`), 3D-модели и источники света, эффекты из таблицы выше со статусом
unsupported, частицы-преломление (REFRACT), эффекты, читающие другой слой.
Заметки импорта показывают, что именно пропущено в конкретных обоях.
