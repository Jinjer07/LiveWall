# Changelog

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [SemVer](https://semver.org/).

## [1.16.1] — 2026-12-10

### Fixed
- Lock screen sync could set an empty 1×1 frame (the canvas colour) as the system wallpaper and lock screen picture: right after launch or wake the frame was captured before the scene had been laid out and drawn. The renderer now refuses to snapshot until it has a real size and all textures are loaded, the sync retries every 2 s (up to 6 times, then the cover), and a frame smaller than a quarter of the screen is never set.

## [1.16.0] — 2026-12-09

### Added
- Layer images (`_rt_imageLayerComposite_<id>`): a 3D model material, a `blend` effect or an author shader can now use another layer's finished image (with its effects). Hidden layers referenced this way are kept as offscreen sources and are not drawn on screen. Converter version 10.
- Test case `12-layer-ref`: a hidden layer as a model texture and as a `blend` source.

### Fixed
- Models in format MDLV0022+ with several parts kept only the first part (e.g. a character's face without the body). All parts are read now.

### Notes
- Checked on two Workshop wallpapers that use layer images (a concert with costumes on 3D characters, the Three-Body problem) and on the user's scenes. The wallpapers were downloaded only for the check and deleted afterwards.
- Known: in an HDR scene with full ambient light, 3D characters come out overexposed (no tone mapping yet).

## [1.15.2] — 2026-12-09

### Fixed
- Author shaders with a stray semicolon in a value macro (`#define mask 1.0;`) failed to compile on Metal, so the effect (e.g. a CRT screen) disappeared. On a compile failure the translator now drops such semicolons and retries.

### Notes
- Checked 1.15.1 on five 3D Workshop wallpapers (city, angel statue, tank, concert stage, Three-Body problem): back-face culling and cropped model textures render all models correctly. The wallpapers were downloaded only for the check and deleted afterwards.

## [1.15.1] — 2026-12-09

### Fixed
- Author shaders that pass a longer vector into a shorter function parameter (`vec4` into `vec3`, `dot(vec4, vec3)`), which WE's compiler truncates silently, failed to compile on Metal, and the effect disappeared. The translator now truncates such arguments and retries.
- 3D model parts with `cullmode: normal` drew their back faces too. Flat surfaces with a bottom face fought with it in the depth buffer and came out as a checkerboard.
- A post-processing layer larger than the screen had garbage (a magenta line) in the margins beyond the frame edge. The margins are now filled with the frame's edge pixels.

### Changed
- A 3D model renders only into its on-screen bounding box, not into a full-screen texture. For skinned models the box follows the current bone matrices.
- The import checker (`tools/wetest/check.py`) now reports author shaders that fail to compile.

### Notes
- Interactive Boat [ft. Sharks] now looks like its preview. It is still GPU-heavy (about 15 ms per frame) and runs at the 30 fps cap.
- Imported Workshop scenes are rebuilt automatically on the next launch.

## [1.15.0] — 2026-12-09

### Added
- **Import test suite.** `tools/wetest/fixtures.py` generates 11 synthetic Wallpaper Engine scenes with expected results, covering every texture format, bound values, parents, effects, particles, 3D and lights, perspective, broken files, auto-size and sound. `tools/wetest/check.py` converts and renders them in an isolated home and reports mismatches, empty frames and slow frames. `tools/check_loc.py` checks that every Russian UI string has an English translation.
- **Parent transforms.** Objects with a `parent` inherit its position, scale, rotation and visibility.

### Fixed
- Characters (puppets) in the newer `.mdl` layout, whose vertices also carry a normal and a tangent, failed to assemble ("couldn't assemble the character …"). Puppets are now parsed by the general vertex-flag reader.
- An author effect that binds `previous` to a slot other than 0 (e.g. a custom multi-pass bloom) got a white texture there, and the whole frame turned white.
- 3D model textures were clamped at the edges instead of repeating, so tiled surfaces looked blocky. The material's `color` tint on model parts is now applied.
- With an auto-sized scene (`orthogonalprojection.auto`), the first image layer was positioned using the default 1920×1080 size instead of the image's.

### Notes
- Checked on 27 popular and complex Workshop wallpapers (3D, interactive, audio visualizers), downloaded only for the test and deleted afterwards.
- Imported Workshop scenes are rebuilt automatically on the next launch.

## [1.14.0] — 2026-12-09

### Added
- **3D model animation.** The skeleton and bone animations of `.mdl` models (the same format as puppets) are now read. The first visible animation layer of the object plays at its speed. Vertices are deformed on the GPU, up to 4 bones per vertex.
- **Shadows.** A light with shadows enabled gets a depth map from its point of view, up to 4 lights, with soft edges. Models cast shadows on each other and on lit image layers with a normal map. Shadows of animated models move with them.

### Changed
- Lit layers are computed at on-screen resolution instead of source resolution, so shadows on stretched layers stay sharp.

### Notes
- Static models and their shadows are still drawn once. Only animated models are redrawn each frame (two animated models with two shadow-casting lights: ~0.5 ms CPU and ~4 ms GPU per frame).
- Imported Workshop scenes are rebuilt automatically on the next launch.

## [1.13.0] — 2026-12-09

### Added
- **3D models from Wallpaper Engine.** Static `.mdl` meshes with textures per part, translucent parts and depth, placed by the scene's camera (orthographic or perspective). A model is drawn into its layer once and redrawn only when the screen size or lighting changes, so it costs nothing per frame.
- **Light sources.** Point, spot and directional lights with colour, intensity, radius and falloff, plus the scene's ambient colour. Lighting is our own PBR implementation (GGX, Smith, Schlick) with WE's falloff. Lights shine on 3D models and on image layers that have a normal map and lighting enabled in their material.

### Notes
- Model animation, shadows, reflections and fog aren't carried over yet.
- Imported Workshop scenes are rebuilt automatically on the next launch.

## [1.12.1] — 2026-12-09

### Fixed
- Scenes with particles imported in 1.11 didn't open in 1.12.0 and weren't rebuilt automatically: the saved scene lacked the new refraction fields. Missing fields are now taken from defaults, so such scenes open and are rebuilt on launch.

## [1.12.0] — 2026-12-09

### Added
- **Author shader effects from Wallpaper Engine** (`effects/workshop/…`). An author's shader is carried over as is and translated into Metal on the fly: uniforms, textures, combos, multiple passes and intermediate buffers, parameters from the scene and their bindings to wallpaper properties, time, cursor, audio spectrum and time of day. WE's common functions (blend modes, blur, colour, perspective) have their own implementations. On a set of 232 WE shaders, 213 compile (the rest are for 3D models and the editor). A shader that doesn't compile is skipped and the layer is drawn without it.
- **Refraction particles.** Particles with refraction distort the image beneath them using a normal map and multiply it by their own colour, as in WE (magic pulses, fireworks with a shock wave). WE's built-in normal maps are replaced by procedural ones (ring, swirl, dome).

### Changed
- An effect that depends on neither time, cursor nor audio is computed once instead of every frame. Consecutive refraction systems share one copy of the frame.

### Notes
- Imported Workshop scenes are rebuilt automatically on the next launch.
- Still not carried over: 3D models and lights, effects that read another layer.

## [1.11.0] — 2026-12-09

### Added
- **Real Wallpaper Engine particle systems.** Particles are no longer replaced by a similar LiveWall preset: emitters, initializers, operators (movement, fading, size and color changes, oscillation, turbulence, attraction to the cursor, vortex), trails, sprite sheets and child systems (fireworks bursting on death, trails following particles) are carried over and simulated as in WE. Particle textures from the wallpaper package are used as they are. WE's own built-in textures aren't in the packages and don't ship with LiveWall, so they're replaced by similar procedural ones (glow, drop, rain, smoke, debris, leaf, petal, bubble, star, flame, light shafts, lightning).

### Changed
- **Much lower GPU load on heavy scenes.** Shine and god-ray effects are computed at a quarter of the resolution in a separate pass (they're blurry by nature) instead of up to 200 texture reads per screen pixel: GPU time per frame went from 48 to 14 ms on “Good Times – Gojo, Geto, Shoko”, from 38 to 13 ms on “Walk in the rain” and from 9.4 to 3.4 ms on “t r u s t”.
- **Load limiter.** A scene that takes the GPU more than about 9 ms per frame runs at 30 FPS, above about 20 ms at 20 FPS; the frame rate comes back when the load drops.
- Effect masks have mip levels, and hidden puppet characters are no longer drawn.

### Notes
- Imported Workshop scenes are rebuilt automatically on the next launch.
- Not carried over yet: refraction particles, author shader effects, 3D models and lights.

## [1.10.0] — 2026-12-09

### Added
- **A general importer for Wallpaper Engine wallpapers.** Every Workshop item is now classified by project type (scene, video, web, preset, Windows application), scene object kind (image, puppet, solid, fullscreen and compose layers, text, particles, sound, light, 3D model) and effect, each with a support level. What can't be carried over is listed in the import notes with the reason. The full table is in docs/wallpaper-engine.md.
- **44 built-in WE effects are read from a catalog** of their real default parameters, combos and mask slots (tools/we_catalog.py builds it from WE's assets folder; no WE assets ship with LiveWall). Scenes store only the values the author changed, so effects with default settings no longer come out wrong.
- **About 35 effects are drawn on Metal**, up from 8: tint, scroll, transform, twirl, skew, fisheye, iris, cloud motion, perspective, refraction, depth parallax, chromatic aberration, color pulse, film grain, shine, god rays, blur, color key, nitro, clouds, shimmer, blend, edge detection, VHS, glitter, local contrast, water caustics and others, with all 33 WE blend modes.
- **Post-processing layers** (fullscreen and compose layers) apply their effects to everything under them, as in WE.
- **Exact layer blend modes.** All 33 WE layer blend modes are drawn with WE's formulas (overlay, soft light, color dodge, hue and so on), not only normal, add, screen and multiply.
- **SceneScript.** Scripts that drive a layer's visibility, opacity, text, position, scale, rotation or color run in JavaScriptCore: clocks, automatic day/night switching and similar.
- **Scene properties.** Settings the author exposed in WE (for example “Version: Day / Night / Automatic”) appear in the wallpaper settings in LiveWall and control visibility, opacity, color and sound volume of the layers bound to them.
- **Sound in scenes.** Music and ambient sound play with WE's loop, random and single modes and follow LiveWall's volume and mute.

### Fixed
- **“Death Note – Teru Mikami” was filled with solid green.** Its tint effect uses WE's “tint” blend mode, which LiveWall ignored. The manga panels are now tinted green and scroll as in WE.

### Notes
- Not carried over yet: author shader effects (effects/workshop), 3D models and lights, xray, reflection, cursor ripple, fluid simulation, fire, light shafts, gradient blend, effects that read another layer. WE particle systems are still replaced by the closest LiveWall preset.
- Imported Workshop scenes are rebuilt automatically on the next launch.

## [1.9.1] — 2026-12-09

### Fixed
- **Wallpaper Engine scene animations are carried over properly.** WE effects such as waves, shake, foliage sway, water flow, ripples, spin and swing only act inside their own mask (branch tips, strands of hair, clouds). LiveWall used to turn any of them into one wave over the whole layer, so the whole picture floated. They now keep their parameters and masks and are drawn on Metal: on “Hystar Sakura Dark” the branch swings from its base, the blossom clusters sway and the clouds drift, while the trunk and the moon stay put. Opacity and tint masks are carried over too.
- **Puppet characters are no longer broken into pieces.** A WE puppet stores the character as an atlas of separate parts (heads, hands, hair) plus a mesh with bones that puts them in place. LiveWall used to show the bare atlas. It now reads the mesh, bones and animation and plays the animation (the characters in “Good Times – Gojo, Geto, Shoko” breathe and move as in WE). Older boneless meshes are assembled as a still picture, so the demon mask in “Oni Black ~ White”, which was missing entirely, is back.
- Two-channel WE masks (flow maps) were read with the second channel in transparency, which turned “no motion” into a constant shift.
- **Already imported Workshop scenes are rebuilt automatically** from the Workshop files on the next launch, if the Workshop folder is still there. Wallpaper settings (parallax, speed, quality) stay as they are.

### Notes
- Effects that LiveWall can't draw yet (light rays, chromatic aberration, color pulse, blending with other layers) are still skipped and listed when importing. Sound in scenes isn't played.
- The editor and the WebKit fallback show puppet characters as a still first frame without the mask effects; the desktop (Metal) plays everything. A scene with three animated characters takes about 6–7% CPU.

## [1.9.0] — 2026-12-08

### Added
- **HEVC on import** (Settings → Performance, on by default). Animated GIF and WebP become HEVC video and play on the video decoder instead of WebKit (a test GIF went from 379 KB to 199 KB). H.264 video is re-encoded to HEVC at about 55% of its bitrate (a 48.8 MB Workshop video became 26.8 MB, same length and sound, PSNR ≈ 47.5 dB) and is kept only if it is at least 10% smaller. Existing items: right-click → “Transcode to HEVC”. For ordinary video the gain is file size: Macs decode H.264 and HEVC in hardware at about the same CPU cost.
- **Battery mode.** An optional FPS cap on battery power (10/15/24/30) that switches by itself when the charger is plugged in or out, and a still frame while macOS Low Power Mode is on (on by default).
- **3D wallpapers from a photo** (Add → “3D wallpaper from photo…”, or right-click an image). Near parts of the photo follow the mouse more than far ones, with a slow sway when the mouse is still; depth strength, focus and sway are adjustable. Depth comes from the photo itself when it has it (iPhone Portrait mode); otherwise it is estimated (main subject near, background receding upward), which works well on landscapes and barely shows on full-frame portraits. About 3% CPU while swaying.

### Fixed
- **Black screen instead of a video wallpaper.** A video player created while paused (for example right after sleep, while the screen was covered by windows) never showed a frame, and after wake the player could stay stopped. Video wallpapers now keep the first frame under the player, reconnect it on wake, and restart a stalled or failed player.
- Dragging in a symbolic link to a file imported the link instead of the file, and it broke in the library.

## [1.8.0] — 2026-12-06

### Added
- **Boot-loop protection.** An ordinary app can't crash the macOS kernel, but a wallpaper that drives the GPU right after login can trigger a graphics-driver or WindowServer crash, especially on beta macOS. With LiveWall launching at login, that could become a loop: login → wallpaper → crash → restart. LiveWall now remembers each session. If the Mac crashes and restarts twice in a row within 10 minutes of LiveWall starting, the next launch is a safe start: no wallpapers and no snow, the window opens with an explanation, and wallpapers come back only when you press “Turn on wallpapers” or pick one. A normal quit, shutdown, restart or logout never counts as a crash, and 10 minutes of normal running resets the counter.

### Fixed
- **Small memory leak in web wallpapers.** If a web, shader or scene page never finished loading (for example after WebKit crashed during sleep and recovery gave up), every update (system info every 3 s, weather, pause) was queued in memory forever. Settings now keep only their latest value and the queue is capped.

### Checked
- 100 simulated sleep → displays gone → wake cycles across video, web, Metal scene and shader wallpapers: memory stayed flat (±1 MB), exactly one wallpaper window and renderer survived each cycle, and old WebKit processes were closed. LiveWall's disk cache is about 23 MB and doesn't grow. Nothing runs while the Mac is asleep, so nothing can build up during sleep or hibernation.

## [1.7.2] — 2026-11-25

### Fixed
- **“Pause all wallpapers” really survives a restart now.** While starting, LiveWall briefly wrote “pause off” to disk before restoring the saved value, and a second copy launched at the same moment (login, restart, reopening the app) could read that and keep it. LiveWall now only reads its state until startup is complete, and extra copies never write anything.

### Changed
- Credits scroll twice as fast and name Nijat Afandiyev for idea and production.

## [1.7.1] — 2026-11-25

### Fixed
- **Workshop sync no longer fails with “NSURLErrorDomain error -999”.** Steam redirects the subscriptions page on the way (`/my/…` → `/id/<name>/…`), and LiveWall took the interrupted first load for an error. It now waits for the final page, and gives a clear message if Steam doesn't answer within 45 seconds.
- **Wallpaper Engine scenes with a video background no longer show gray noise.** Such scenes keep an mp4 inside the texture, and the converter read it as pixels. A full-screen video texture is now extracted and the wallpaper is imported as a video wallpaper (layers on top of the video, usually particles, are not carried over). Re-import a scene that already shows noise: delete it from the library and sync again.

## [1.7.0] — 2026-11-25

### Added
- **Holiday theme** (Settings → Appearance, on by default): candy-cane red and white palette, candy stripes on the selected sidebar item, primary buttons and page headers, a twinkling garland of red and white bulbs along the top of the window, and crossed candy canes with holly next to the logo. The twinkling runs on Core Animation, so it doesn't redraw the interface.

### Performance
- **Scenes render natively on Metal** instead of WebKit (Settings → Performance → “Scenes on Metal”, on by default). The same layers, parallax, particles, text and widgets, waves, glow, color grading, blend modes and weather tinting, drawn straight into a `CAMetalLayer` without a WebKit process or the JavaScript bridge. On a 4K Wallpaper Engine scene at 60 FPS the load dropped from about 20% to 4–6% CPU. Shaders and web wallpapers still use WebKit; the scene editor too. If Metal is unavailable or a scene can't be read, LiveWall falls back to WebKit by itself.
- **Smart FPS** (on by default): when nothing happens, wallpapers draw at most 20 fps; on mouse movement and music beats they go up to your FPS limit for a moment. With a 60 FPS limit a Metal scene uses about 1.6% CPU at rest.

### Fixed
- **“Pause all wallpapers” is kept after a restart.** It used to reset every time LiveWall started.
- **The lock screen wallpaper can be turned off.** Turning off “Same wallpaper on the lock screen” now brings back the desktop picture you had before LiveWall and deletes its still frames; previously the last frame stayed. The setting has its own Lock screen section in Settings and a toggle in the menu bar menu.

## [1.6.2] — 2026-11-25

### Added
- **Same wallpaper on the lock screen** (Settings → Displays, on by default). A few seconds after a wallpaper changes, LiveWall sets a full-resolution still frame of it as the system desktop picture, which macOS shows on the lock screen.
- **Snow toggle in the menu bar menu.**
- The Snow tab says why snow is paused right now, and Reduce Motion is now its own pause setting.

### Fixed
- **Snow didn't show at all with Reduce Motion on:** it was silently stopped. Reduce Motion now pauses snow only if you turn that setting on.
- **Snow used about a quarter of the CPU:** the whole screen was redrawn and sent to the system every frame. Flakes and drifts are now Core Animation layers composited by the GPU; snow costs about 1–2% CPU.
- **A white strip stayed for seconds after closing a window:** its drift now collapses in about half a second, without the highlight line.
- **Wallpapers went blank when WebKit restarted or lost its WebGL context** (for example under memory pressure): they now reload by themselves with their FPS, settings and volume, up to 5 times in 5 minutes.

## [1.6.1] — 2026-11-24

Snow polish by [@Nanda070](https://github.com/Nanda070) in [#2](https://github.com/Jinjer07/LiveWall/pull/2).

### Changed
- **Snow drifts:** they build up faster and taper toward the edges of a window. The mouse pointer now plows snow aside into ridges instead of removing it. Flakes are soft round discs with a calmer sway.
- **Moving or closing a window:** its drift no longer travels with the window. It stays in place and collapses from the corner, and window frames are polled at 30 Hz while something moves, so drifts do not lag.

### Fixed
- An empty window edge was drawn as a white line. Only drifts that actually hold snow are drawn now.
- With Stage Manager on, macOS reports untransformed window frames, so drifts hung in the air. Snow no longer settles on windows while Stage Manager is on (the Snow tab says so).

## [1.6.0] — 2026-11-24

Most of this release was contributed by [@Nanda070](https://github.com/Nanda070) in [#1](https://github.com/Jinjer07/LiveWall/pull/1).

### Added
- **Snow tab:** snow over the desktop. Three depth layers, gusty wind, crystals on the nearest flakes, soft drifts on the top edges of windows that move with the window, the cursor pushes flakes and sweeps drifts, string lights under the menu bar. The transparent layer never catches clicks. Off by default.
- **Separate pause settings for snow and wallpapers** (battery, full-screen app, maximized window, lock and sleep), on the Snow tab. Snow also stops under Reduce Motion and halves its density in Low Power Mode.
- **Multi-select in the library:** Cmd-click, Shift-click, Cmd+A and a selection bar (favorite, delete). **Cmd+Backspace** deletes the selection after a confirmation; the files go to the Trash.
- **Playlists start on launch** (the last active one, or the last chosen one if no wallpaper is set) instead of after the first interval.

### Fixed
- **Huge text in imported Wallpaper Engine scenes** (“Date” and “D a y” overlapping): for tall text boxes the font size came from the box height. They now use `pointsize`, and sizes are clamped to the editor's range. Re-import affected scenes to apply the fix.
- **Delay when clicking a wallpaper:** the pair of single-click and double-click handlers made SwiftUI wait out the double-click interval. Selection is now instant.
- **Cmd+Backspace in the library search field** no longer opens “Delete selected wallpapers?”. The shortcut only works while the wallpaper grid has focus, so in text fields it deletes to the start of the line as usual.

### Docs
- All documentation is now in English; the Russian README is in [README.ru.md](README.ru.md).

## [1.5.0] — 2026-11-24

### Added
- **Pause when another app is focused** (Settings → Performance). Wallpapers play only while you are on the desktop (Finder) or in LiveWall. Off by default.

### Fixed
- **The “Find” button for the weather city:** on macOS 27 the text field in Settings was invisible, so the search looked broken. The field now has a border and a hint, Enter searches too, and the button is disabled while the field is empty.
- The same fix for invisible text fields in Workshop (Steam login, steamcmd path, ID/link), Playlists (name) and the scene editor (layer name, text).

## [1.4.1] — 2026-11-24

### Performance
- The audio meter on the “Now” card and the pulsing LIVE dot are drawn with Core Animation layers and no longer redraw the SwiftUI interface. CPU with the window open dropped from about 17% to 4%.

## [1.4.0] — 2026-11-24

Testing and fixes on macOS 27.

### Changed
- **Audio reactivity through a Core Audio system tap** (macOS 14.2+): only the “System Audio Recording Only” permission is needed instead of “Screen Recording”, and the screen is not captured. Older systems keep using ScreenCaptureKit.

### Fixed
- **Two copies of the app at once** (window restoration after a reboot plus launch at login): wallpapers were drawn twice and the load doubled. The second copy now hands over to the first and quits.
- **Signing out of Steam** no longer touches the regular Steam client's files; it only resets the sign-in of the steamcmd that LiveWall installed.
- **Workshop wallpapers you deleted** no longer come back on sync; “Import all” brings them back explicitly.
- **False Steam sign-in errors:** only steamcmd lines with `FAILED (…)` and `ERROR!` count as errors.
- **Black covers** for wallpapers whose Workshop preview is a GIF with a dark first frame: the middle frame is used.
- **Interface:** wrapping of “Library” and its counter in the sidebar, pages overlapping while switching sections, wrapping of the “Sync Workshop” button, system buttons in Workshop restyled to match the app, Settings shows the real version instead of “LiveWall 1.0”.
- **Install instructions** for macOS 15+ (Gatekeeper: “Open Anyway”).

## [1.3.1] — 2026-11-24

### Fixed
- The system prompt “LiveWall would like to record the screen and audio” no longer appears on every launch. Without permission, LiveWall quietly shows “Grant access” and “Relaunch LiveWall” buttons in Settings, and the macOS prompt appears only when you press them or turn on audio reactivity.

## [1.3.0] — 2026-11-24

### Added
- **Steam sign-in inside LiveWall**, no Terminal needed: username and password, then a Steam Mobile confirmation or a Steam Guard code. Under the hood the official steamcmd runs in a hidden pseudo-terminal; the password goes only to it and is never stored.
- **One-click steamcmd install** (Valve's official archive, no Homebrew).
- **“Sync Workshop”**: LiveWall fetches your Wallpaper Engine subscriptions itself (through a built-in steamcommunity.com window, QR sign-in from Steam Mobile), downloads new ones, converts scenes and adds everything to the “Wallpaper Engine” playlist.
- “Sign out” clears the saved steamcmd sign-in and Steam cookies.

## [1.2.2] — 2026-11-24

### Fixed
- macOS no longer asks for permissions (“Screen & System Audio Recording”, “Calendars”) again after every update. The app is signed with a stable certificate, so the system recognizes it by certificate rather than by the fingerprint of a particular build. After installing 1.2.2 the permission has to be granted one last time.

## [1.2.1] — 2026-11-24

### Fixed
- Clicking the LiveWall icon in the Dock, Launchpad or Finder while the app runs in the background now opens the main window (macOS used to just show the desktop).

## [1.2.0] — 2026-11-24

### Added
- **Wallpaper Engine scene converter.** Unpacks `scene.pkg` and `.tex` textures (LZ4, DXT1/3/5, RGBA, embedded JPG/PNG), keeps images at their original resolution and builds a LiveWall scene: layers, depth parallax, particles (rain, snow, ash, sparks…), blend modes, text clocks and similar effects.
- WE GIF scenes become animated GIF wallpapers; pixel art scales without blurring.
- Workshop presets: settings and their own files on top of the base web project.
- An “Import all and create a playlist” button in Workshop.

### Limitations
- WE puppet animation of characters and custom WE shaders are not converted: those layers stay static.

## [1.1.0] — 2026-11-24

### Added
- **Gallery**: 6 scenes and 6 shaders from the repository, one-click install, cached previews.
- **Time of day and weather**: scenes get darker at night, warmer at sunset and show rain or snow from Open-Meteo weather. Shaders get `iAmbient`, web wallpapers get the `lw-ambient` event.
- **Widgets**: tokens `{cpu}` `{ram}` `{battery}` `{charging}` `{track}` `{artist}` `{event}` `{eventTime}` `{temp}` `{weather}` `{city}` and presets in the scene editor.
- **Auto-updates through GitHub Releases**: banner, download with progress, SHA-256 check, app swap and relaunch.
- **English interface**: switches on the fly; dates in scenes are translated too.

### Performance
- Previews are decoded in the background with an LRU cache of 200 images.
- Cursor polling and system data collection run only while wallpapers are visible.
- Endless animations remain only where they are needed; the audio meter updates at most 12 times a second.

## [1.0.0] — 2026-11-24

First stable release.

### Added
- App icon (generated by `tools/make_icon.swift`).
- Documentation: README, user guide, wallpaper formats, architecture.

## [0.9.0-beta] — 2026-11-24

Full functionality and redesign, without the icon and docs.

### Features
- Desktop engine: video, web, images and GIFs, slideshows, GLSL shaders, scenes; multiple displays and a “stretch” mode.
- Wallpaper Engine web wallpaper API, import of Steam Workshop projects and downloads through steamcmd.
- Scene editor: layers, particles, parallax, waves, glow, color grading, clock and date.
- System audio reactivity (ScreenCaptureKit + vDSP FFT).
- Library with tags and favorites, playlists by timer and time of day, `.wallpkg` packages, launch at login.
- Charcoal and crimson design: custom sidebar with a mini player, animated cards and chips, splash screen, terms of use, credits, 7-page onboarding.

### Performance
- Scene load cut from about 42% to 6% CPU:
  - 15 FPS limit by default and an adaptive boost to 30 FPS on mouse movement;
  - 1× rendering, an opaque WebView, no `preserveDrawingBuffer`;
  - pause when windows cover ≥85% of the desktop;
  - the SwiftUI interface is unloaded while the window is closed.

### Fixed
- WebKit didn't call `requestAnimationFrame` in the desktop window; added a custom frame scheduler.
- Assigned wallpapers were reset on launch.
- Global mouse monitoring asked for Accessibility access; the cursor is now polled without permissions.

[1.7.2]: https://github.com/Jinjer07/LiveWall/compare/v1.7.1...v1.7.2
[1.7.1]: https://github.com/Jinjer07/LiveWall/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/Jinjer07/LiveWall/compare/v1.6.2...v1.7.0
[1.6.2]: https://github.com/Jinjer07/LiveWall/compare/v1.6.1...v1.6.2
[1.6.1]: https://github.com/Jinjer07/LiveWall/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/Jinjer07/LiveWall/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/Jinjer07/LiveWall/compare/v1.4.1...v1.5.0
[1.4.1]: https://github.com/Jinjer07/LiveWall/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/Jinjer07/LiveWall/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/Jinjer07/LiveWall/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/Jinjer07/LiveWall/compare/v1.2.2...v1.3.0
[1.2.2]: https://github.com/Jinjer07/LiveWall/compare/v1.2.1...v1.2.2
[1.2.1]: https://github.com/Jinjer07/LiveWall/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/Jinjer07/LiveWall/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/Jinjer07/LiveWall/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/Jinjer07/LiveWall/compare/v0.9.0-beta...v1.0.0
[0.9.0-beta]: https://github.com/Jinjer07/LiveWall/releases/tag/v0.9.0-beta
