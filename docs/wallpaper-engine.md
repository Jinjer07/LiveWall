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

- Версия конвертера — `WESceneConverter.version` (сейчас 10). Сцены, сделанные старой версией,
  пересобираются при запуске (`SteamService.upgradeConvertedScenes`), настройки пользователя сохраняются.
- Текстуры `.tex`: блоки TEXB0001…0004 (RGBA8888, DXT1/3/5, R8, RG88, сжатые LZ4, вложенные PNG/JPEG/MP4),
  анимированные (TEXS) — в GIF.
- Модели `.mdl`: MDLV0013–0023; кости MDLS, анимации MDLA. Вершина разбирается по флагам (нормаль, касательная, кости, uv),
  в том числе у персонажей нового формата с вершиной 80 байт. MDLV0013 без костей (шаг вершины 20 байт) — запекается в картинку.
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
| model (3D) | `model` → .mdl (прямо или через json модели) | native: сетка с текстурами, анимацией костей, освещением и тенями (см. раздел 7) |
| light | `light`: point / spot / directional (tube — как point) | native: освещает 3D-модели и слои с картой нормалей |
| group | — | noop |

Родитель (`parent`): положение, масштаб и поворот ребёнка складываются с родительскими (мировая матрица T·R·S),
скрытый родитель скрывает детей, привязка видимости родителя к свойству переходит к детям.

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
| blend | native: с текстурой из пакета или с картинкой другого слоя (`_rt_imageLayerComposite`) |
| motionblur | noop |
| xray, reflection, cursorripple, fluidsimulation, fire, lightshafts, blendgradient | unsupported |
| workshop/… (шейдер автора) | native: шейдер переводится в Metal (раздел 6) |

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
flame, beam, shafts, lightning (`WEParticleImport.builtinKind`).

Частицы-преломление (комбо REFRACT) сдвигают картинку под собой по карте нормалей и умножают её на свой цвет,
как в WE: перед такой системой кадр копируется (одна копия на подряд идущие системы). Встроенные карты нормалей
WE заменены процедурными: кольцо (normal_ring_*), закручивание (normal_pinch_*), купол (остальные).

## 6. Эффекты авторов (`effects/workshop/…`)

Исходники шейдеров (`shaders/workshop/…/*.vert`, `*.frag`) копируются в папку сцены как есть (`SceneShader`,
`Services/WEShaderImport.swift`) и при показе переводятся в Metal (`Engine/WEShaderMSL.swift`):

- каждая стадия оборачивается в структуру: uniform и текстуры — её поля, функции автора — методы, `main` — `we_main`;
- типы и функции GLSL/HLSL (`vec2`, `mul`, `frac`, `texSample2D`…) и комбо — макросы препроцессора Metal;
- общие функции WE (`common.h`, `common_blending.h`, `common_blur.h`, `squareToQuad`…) — свои реализации;
- неявное укорачивание векторов (HLSL) правится по ошибкам компилятора: в присваиваниях и в аргументах функций
  (`vec4` в параметр `vec3`, `dot(vec4, vec3)`) длинный вектор укорачивается, сборка повторяется;
- если сборка всё равно не удалась, у простых макросов `#define NAME значение;` убирается лишняя «;» (WE её прощает);
- служебные uniform: время, курсор, спектр звука (16/32/64), размеры текстур, время суток; параметры — из материала
  и сцены, привязки к свойствам обоев работают;
- несколько проходов, промежуточные буферы (fbos, bind, target), текстуры из пакета; `util/…` — белая, чёрная, шум.

Эффект считается в разрешении картинки слоя (не больше 2560 по длинной стороне); если он не зависит от времени,
курсора и звука, результат считается один раз. Шейдер, который не собрался, пропускается — слой рисуется без него.
Проверка на наборе из 232 шейдеров WE: собираются 213 (остальные — для 3D-моделей и редактора).

## 7. 3D-модели и свет

- `.mdl` (MDLV00xx): части с путями материалов, флаги вершин (нормаль, касательная, кости, веса, uv, uv2),
  индексы u16 (u32 у больших сеток в v23+). После сеток — скелет и анимации (MDLS/MDLA, тот же формат, что у персонажей).
- Анимация: первый видимый слой из `animationlayers` (id анимации, скорость); все слои скрыты — поза покоя.
  Матрицы костей считаются на процессоре, вершины деформируются на видеокарте (до 4 костей на вершину).
- Материал части: первая текстура прохода, смешивание (`translucent`/`additive` — полупрозрачная часть,
  рисуется после непрозрачных без записи глубины), `LIGHTING`, `roughness`, `metallic`, цвет `color` (по частям).
  Текстуры моделей повторяются (UV за пределами 0…1 — плитка). `cullmode: normal` — грани, обращённые от камеры,
  не рисуются (лицевые — против часовой стрелки, у зеркальной модели наоборот).
- Текстура модели — только её рамка на экране (у модели с костями — по текущим матрицам костей), а не весь экран.
- Камера: `camera.eye/center/up`, `general.fov/nearz/farz`; при `orthogonalprojection` — пиксели сцены, иначе перспектива.
- Свет — своя реализация PBR (GGX, Смит, Френель-Шлик) с затуханием `(1 − d/radius)^exponent`, как у WE;
  рассеянный свет — `general.ambientcolor`. До 8 источников; источник с условием видимости учитывается по свойству.
- Слой-картинка с `LIGHTING` и картой нормалей во втором слоте материала освещается теми же источниками.
- Тени: у источника с `castshadow` — карта глубины 1024² глазами источника (направленный — ортогональная проекция
  на рамку моделей, конус и точка — перспектива на модели), до 4 источников; край смягчается выборкой 3×3.
  Тень падает на 3D-модели и на освещённые слои с картой нормалей. Модель с `castshadow: false` тени не отбрасывает.
- Неподвижная модель рисуется в текстуру слоя один раз и перерисовывается только при смене размера экрана,
  света или теней; освещённый слой — тоже. Анимированные модели и их тени перерисовываются каждый кадр.
- Не переносятся: отражения, туман, свет «из окружения» (skylight), эффекты на 3D-моделях, морфинг (blend shapes).

## 8. Проверка импорта

- `tools/wetest/fixtures.py <папка>` — собирает синтетические сцены WE (11 случаев: текстуры всех форматов, значения
  с привязками, родители, эффекты, частицы, 3D и свет, перспектива, битые файлы, авторазмер, звук) с ожиданиями `expect.json`.
- `tools/wetest/check.py <LiveWall> <папка сцен> <рабочая папка> [--render]` — конвертирует сцены в изолированном домашнем
  каталоге, проверяет файлы, PNG, ожидания, а с `--render` рендерит кадры и проверяет ошибки, пустые кадры и время видеокарты.
  Годится и для настоящих обоев из Мастерской (тогда проверяются только общие правила).
  Несобравшийся шейдер автора тоже считается ошибкой.
- `tools/check_loc.py` — у каждой русской строки `tr("…")` есть английский перевод.

## 8a. Картинки других слоёв (`_rt_imageLayerComposite`)

Материал 3D-модели, эффект `blend` или шейдер автора могут брать готовую картинку другого слоя:
`_rt_imageLayerComposite_<id>_a` (`_b` — то же). Конвертер заранее собирает такие id из эффектов объектов
(ссылка объекта на себя — это его картинка до эффекта, не источник) и из `materials/*.json`.
Слой с таким id получает `weId`; скрытый в WE слой не пропускается, а помечается `source: true`.

Рендерер в начале кадра считает картинку каждого слоя с `weId`: базовая текстура или поза персонажа,
шейдеры автора, затем встроенные эффекты — в свою текстуру (не больше 2048). Слой-источник на экран не рисуется.
Ссылка на слой, который не перенёсся (видео, приложение), убирается с заметкой.
Готовая картинка модели пересчитывается, когда меняется картинка источника.

Модели MDLV0022+ с несколькими частями: после каждой части идёт ещё одно u32; нулевое пропускается
и читаются следующие части (раньше читалась только первая).

## 9. Нагрузка

- Лучи (shine, godrays) считаются в отдельном проходе в 4 раза меньшего разрешения и только читаются основным шейдером.
- Ограничитель: если кадр сцены занимает у видеокарты больше ~9 мс, частота снижается до 30 кадров, больше ~20 мс — до 20.

## 10. Что пока не переносится

Отражения и туман у 3D-моделей, эффекты из таблицы выше со статусом unsupported, служебные буферы `_rt_…`
в шейдерах авторов, кроме картинок слоёв (заменяются чёрным), картинки слоёв-видео и приложений,
тональная компрессия HDR (3D-персонажи при полном рассеянном свете выходят пересвеченными).
Слой постобработки больше экрана получает за краем кадра крайние пиксели кадра.
Заметки импорта показывают, что именно пропущено в конкретных обоях.
