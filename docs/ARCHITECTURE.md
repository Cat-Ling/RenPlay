# Architecture & Runtime Bridge

RenPlay launches unmodified Ren'Py games inside an iOS/iPadOS process without JIT by combining Swift app state, an Objective-C/C runtime bridge, a dynamically loaded Ren'Py `.framework`, and Python runtime hooks.

## 1. Launch Pipeline

1. **Engine Selection ([EngineDetector.swift](../Sources/RenPlayCore/EngineDetector.swift))**:
   - At game import or SMB sync time, `RenPyVersionDetector.detectVersion(in:)` inspects `renpy/vc_version.py`, `renpy/__init__.py`, `script_version.txt`, `lib/` directory prefixes, `game/cache/bytecode-*.rpyb`, or `.rpyc` headers.
   - `EngineSelector.selectEngine(detected:available:strategy:)` matches either the closest bundled version in the same major branch (`.accurate`) or the newest in that branch (`.latest`), unless overridden per game via `GameSettings.engineMode`.
2. **Pre-Launch Setup ([EngineLauncher.swift](../Sources/RenPlay/EngineLauncher.swift))**:
   - Unpacks the selected engine script pack (`BundleResources/Engines/<version>.zip`) into `Library/Application Support/RenPlay/Engines/<version>/` on first run (stamped by `.ready_<sha256>`).
   - Syncs `base/main.py` and `base/renpy/common/99renplay_overrides.rpy` from the app bundle's packaged scripts and deletes stale compiled `.pyc` / `.rpyc` / `.rpyb` files so edits apply cleanly.
   - Creates `Save`, `Log`, and shared `_multipersistent` directories, removes stale `_reload-1.save` / `_reload-2.save` mobile suspend snapshots, and optionally writes a rotated ZIP backup (`autoBackupCount`).
   - If the game has an `SMBGameSource`, verifies share/directory/index accessibility (`SMBClient.verifyRemoteGameAccessible`) and initializes `csmb_mount` (`renplay_configure_smb_mount`) before hiding SwiftUI windows or entering Python.
   - Verifies local game folders exist and contain Ren'Py content before hiding SwiftUI windows or calling `dlopen`.
   - Applies orientation (`renplay_set_preferred_orientation`) and multi-touch gesture configuration (`renplay_configure_gestures`, skipped/forced off in Safe Mode).
   - Hides SwiftUI windows and schedules `renplay_launch_engine(...)` on `RunLoop.main` (`0.15s` timer) so UIKit keeps draining main-queue services while SDL runs.
3. **Dynamic Framework Loading ([RenPlayBridge.m](../Sources/CRenPlayBridge/RenPlayBridge.m))**:
   - Redirects `stdout` and `stderr` (including `NSLog` output) to `<logDir>/renplay_session.log`.
   - Exports `RENPY_*` environment variables (calling `unsetenv` for `RENPY_LESS_MEMORY` and `RENPY_LESS_UPDATES` when disabled because Ren'Py checks `"KEY" in os.environ`).
   - Preloads `MetalANGLE.framework` with `RTLD_NOW | RTLD_GLOBAL`, then `dlopen`s `renpy<ver>.framework`, resolves `renplay_launch` (or `launcher_main`), sets `SDL_IOS_HIDE_HOME_INDICATOR`, `SDL_IOS_IDLE_TIMER_DISABLED`, and `SDL_ENABLE_SCREEN_KEYBOARD`, and invokes `entry(2, [engineBase/RenPlay, gameDir])`.
4. **Process Exit Rule**:
   - `g_loaded_framework` enforces one framework `dlopen` per iOS process lifetime. When `renplay_launch` returns `0` (or the In-Game Overlay `Exit to Library` sends `RENPLAY_CMD_QUIT`), RenPlay flushes dialogue stats and persistent data and calls `Darwin._exit(0)` / `_exit(0)` (guarded by a 300ms watchdog thread) rather than attempting in-process Python interpreter teardown.

## 2. SDL Scene Swizzling & Objective-C Shim Classes

iOS scene-based apps require `UIWindow.windowScene` on newly created SDL windows, and upstream Ren'Py `ios` modules import Obj-C `VideoPlayer` / `Log` classes via `pyobjus`:

- `renplay_install_sdl_scene_bridge()` swizzles `-[UIWindow makeKeyAndVisible]`, `-[UIWindow setHidden:]`, `-[UIWindow setRootViewController:]`, and `-[UIWindow sendEvent:]` via `UIWindow (RenPlaySDLScene)` using `renplay_resolve_target_scene()`. Whenever SDL creates an `SDL_uikitwindow` without a `windowScene`, RenPlay attaches the captured active `UIWindowScene` and installs the multi-touch gesture recognizers.
- `VideoPlayer` (backed by `RenPlayVideoView` / `AVPlayerLayer` and `AVPlayer`) presents a fullscreen video layer inside the game window's root view controller when Ren'Py requests hardware video playback.
- `Log` (`+[Log log:]`) forwards engine log messages through `NSLog` and appends them to `renplay_session.log`.
- `RenPlayRuntimeBridge` exposes `smbPreadSymbolAddress` for pyobjus fallback lookup alongside `ctypes.CDLL(None)`.
- `RenPlayVLCMediaPlayer` ([RenPlayVLCBridge.m](../Sources/CRenPlayBridge/RenPlayVLCBridge.m)) lazily `dlopen`s `MobileVLCKit.framework` with `RTLD_LOCAL` so Gallery playback of non-native videos (`.webm`, `.ogv`, `.mkv`, `.avi`) and audio (`.ogg`, `.opus`, `.flac`) stays symbol-isolated from `renpy*.framework`.

## 3. Bootstrap (`engine_main.py`) & Runtime Overrides (`99renplay_overrides.rpy`)

- [scripts/engine_main.py](../scripts/engine_main.py):
  - Stubs `os.system` (`0`), blocks external `socket.socket.connect` unless `RENPY_ALLOW_NETWORK=1` (allowing loopback), sets `cwd` and `~` expansion inside `_GAME_ROOT`, and overrides `path_to_gamedir`, `path_to_saves`, and `path_to_logdir`.
  - Routes `path_to_saves(..., "tokens")` and `"backups"` to `Saves/_tokens` and `Saves/_backups` so cryptographic save tokens stay outside per-game save slot listings.
  - Installs `_install_renplay_smb_loader(renpy)` during `predefined_searchpath` when `.renplay_smb_index.tsv` exists.
  - Installs Windows compatibility shims (`os.startfile`, `ctypes.windll` + `user32.GetSystemMetrics`) early if `RENPY_COMPAT_PATCHES=1` (and not Safe Mode).
  - Installs runtime compatibility patches ported from [JoiPlay's Ren'Py fork](https://github.com/joiplay/renpy) (`_install_renplay_compat_patches`, called during `predefined_searchpath`) under the same switch: missing fonts fall back to `DejaVuSans.ttf`, tooltip errors return `None`, uniformly indented scripts strip common leading spaces, and `renpy.loadsave` retains `pickle` and `dumps` aliases.
- [scripts/99renplay_overrides.rpy](../scripts/99renplay_overrides.rpy):
  - Runs at `init 999 python` (both Python 2.7 and Python 3.x compatible). An `init -1400 python hide` block before it adds store-level JoiPlay patches: unknown `Preference()` calls return `None`, and `config.empty_window` falls back on `AttributeError` for custom narrators without `empty_window()`.
  - Applies Safe Mode (`image_cache_size_mb = 64`, `gl_powersave = True`, `predict_statements = 0`, skipping `_renplay_keymap` underlay shortcuts and touch/input hooks) or normal switches (`developer`, `console`, `rollback_enabled`, `allow_skipping`, `preferences.skip_unseen`, `RENPY_COMPAT_PATCHES` backslash loader normalization, transparent textbox styling, `RENPY_MASTER_VOLUME`).
  - Handles screenshot callbacks (`_renplay_screenshot_callback` -> `renplay_bridge_on_screenshot_saved` when saving to Photos) and user-selected auto-load (`_renplay_check_load` + `main_menu` `FileLoad` fallback).
  - Registers `config.periodic_callbacks` (`_renplay_poll_bridge`) to drain frozen variable assignments, dialogue progress reporting, native key events, virtual mouse events, JSON RPC requests (`set_volume`, `set_transparent_textbox`, `open_console`, `reload_script`, `set_variants`, `unlock_gallery`, `list_vars`, `set_var`, `toggle_freeze`), and In-Game Overlay / gesture commands.

## 4. Artwork Validation & Fallbacks

- [ArtworkInspector.swift](../Sources/RenPlayCore/ArtworkInspector.swift) parses PNG, JPEG, WebP (`VP8 `, `VP8L`, `VP8X`), and GIF headers, decodes non-interlaced 8-bit PNGs to reject blank/transparent or solid-color placeholders, extracts game-declared main menu/splash/icon cover paths from `.rpy` scripts (both loose and `.rpa`-packed, including `gui.main_menu_background`, `screen main_menu`, `label splashscreen`, `image` declarations, ATL blocks, and auto-defined image tags), scores keyword-matched artwork fallbacks, and defines the shared cover/splash/logo/icon candidate priority list for `LibraryStore` and `SMBClient`.
- [ArtworkLoader.swift](../Sources/RenPlay/ArtworkLoader.swift) loads and validates cover images off the main thread using `CGImageSourceCreateWithURL` downsampling (`140px`, `380px`, and `960px` tiers), serves O(1) RAM-only cache lookups for smooth scrolling, persists thumbnails to the unified per-game LRU disk cache under `Library/Caches/RenPlay/Thumbnails/<gameID>/` (120 MB cap, purged on game delete, orphan sweep, and memory warning), classifies transparent logos/icons to render with `.fitWithBackdrop` instead of cropped fill, and falls back to a clean initials monogram tile when no usable image is found.
