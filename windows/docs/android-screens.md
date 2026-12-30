# Android Screens on Windows

The Screens entry in More opens the Android device hub. It uses the existing `AndroidDeviceList` cache and `AndroidSdkBridge`; the phone host receives that same SDK bridge instance. Nothing starts or stops when the page opens.

The list contains Android Studio AVDs (off and running) and adb-connected Android phones. Running devices sort first. Search and Android-kind filters keep the selected canvas. An AVD stays selected when starting gives it an adb serial. The canvas shows one device or All running; captures stop when the page leaves, and grid captures skip off-screen tiles. The inspector folds before the list in narrow windows, and its visibility is saved in the app's existing data root.

Home, Back, taps, long presses, swipes, picture, recording, rotate, fit and zoom use the existing SDK transport. Settings read actual appearance and font scale; unsupported settings are absent. Apps lists user-installed package ids and real version codes, installs APKs, opens apps and removes them. Info reads the model, system, screen and language, and copies the device id. Screens and its tools follow the app's existing access and subscription rules.

Tools are registered at the app's existing MCP door and reach its existing stdio tool bridge. The supported Mac names are `devices_list`, `devices_open`, `devices_shutdown`, `devices_screenshot`, `devices_button`, `devices_tap`, `devices_swipe`, `devices_type`, `devices_tree`, `devices_find`, `devices_set`, `devices_open_app`, `devices_record`, and `devices_recording`. Android argument names are retained; unsupported Mac options are not advertised. Calls publish the caller's display name and last action to Screens, including tap marks. Caller use expires and disappears on disconnect.

Differences from the Mac model:

- Apple devices, filters and system actions: Windows Android scope only.
- Create, rename, erase, delete, cold-start, restart and Show in Finder: the existing Windows SDK adapter has no supported device-management or folder action for these. Start and shut down are available for emulators.
- Annotate and send to Hoot: the Windows implementation is tied to the remote phone-screen protocol, not a local Android canvas command. No non-working local control is shown.
- Language, location and sound changes: no readable, writable device-wide setting in the reused adapter. Language is read in Info when present. Appearance and text size are read back after changes.
- App labels/icons and version names: the existing SDK package listing returns package ids and version codes. These real values are shown.
- AI tools: `devices_set` supports appearance and named text sizes; its other Mac settings are absent. `devices_open` does not create devices. `devices_open_app` works on Screens, not a Windows session phone panel, and does not pass app launch extras. Swipe pinch/hold options, annotation history, app log and multi-step tools are not offered. Recording uses Android's existing 120-second recorder and explicit stop/save, rather than the Mac's longer recording service.

`AndroidScreensProofWindow` is an isolated component entry point, before accounts, keeper, hooks or activation registration. It requires `TD_TEST=1`, `TD_ANDROID_SCREENS_PROOF` inside an explicit `--user-data-dir` under `C:\TD-test`. It reads real discovery, invokes Refresh through UI Automation and renders light/dark at 1000, 1280 and 1600. It never supplies sample devices or changes the system theme. This is test-copy proof, not proof on the person's installed app.
