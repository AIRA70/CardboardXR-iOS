# CardboardXR for iPhone (LiDAR + Liquid Glass)

A native iOS rebuild of the Android **CardboardXR** app (`com.brenpoly.cardboardxr` 1.0.0), using
ARKit + LiDAR, Vision hand tracking, SceneKit/Metal rendering and iOS 26 Liquid Glass UI.

**Needs:** an iPhone **with LiDAR** (12 Pro / 13 Pro / 14 Pro / 15 Pro / 16 Pro / 17 Pro, incl. Pro Max) on **iOS 26+**.
It runs on non-LiDAR iPhones too, but without depth-based tracking, occlusion and the room mesh.

## What's in it

| Original (Android/Unity) | iPhone version |
|---|---|
| Lobby / app library | Liquid Glass app library. Shows LiDAR room-scan progress |
| Cube Sandbox | Cubes collide with the **LiDAR room mesh** (real tables, floor, walls) and cast **real shadows** on them. Pinch near a cube to grab it, pinch along the hand ray to grab one far away, release to throw |
| Air Paint | Pinch to paint. Brushes: Glow, Tube, Ribbon, Taper. 10 colours, 4 sizes, undo/clear, dark-room mode with floor grid. Finger-paint on screen in phone mode |
| Portal | Doorway placed on the LiDAR floor. Walk through it into another world, then look back at your room through the door |
| Orb Rush | 6 rings, orbs fly in, hit them with your hand. Perfect/Good/Early/Miss, combo multiplier, 60 s rounds that speed up, best score |
| 360 Video | 360, 360 3D (TB), 180, VR180 3D (SBS), flat 2D and flat 3D. Bundled samples, import from Files, or download from a Google Drive link |
| Cardboard stereo + lens distortion | Metal barrel pre-distortion with viewer presets (Cardboard v1/v2, wide box) + IPD, k1/k2, lens spacing/height |
| Gyro + AR head tracking | ARKit LiDAR VIO (6DoF) + CoreMotion gyro **latency prediction**. 3DoF option |
| ML hand tracking | Vision 21-joint hands, each joint **lifted to 3D with LiDAR/people depth**, One Euro filtered, pinch with hysteresis |
| Gaze reticle + Cardboard button | World-anchored HUD with a gaze reticle. Select by pinch, screen tap (viewer button) or gaze dwell |
| Settings summoner | Hold an open palm still for 1 s to toggle settings |
| Room boundary | LiDAR **safety passthrough**: fades the camera in when something is close in immersive scenes |

### New on iPhone
* **Hand masking:** ARKit people segmentation + depth hide virtual objects behind your hand, and the same mask
  **cuts the floating Liquid Glass UI** wherever your hand is in front of it. In fully virtual scenes your real hands still show through.
* **LiDAR occlusion:** real furniture and walls hide virtual objects behind them.
* **Liquid Glass UI:** every panel, button, tile and the finger cursor is native iOS 26 glass (`glassEffect`, `GlassEffectContainer`).
* **Two modes:** *Phone AR* (full screen, touch + hand pointer) and *Cardboard VR* (stereo split for a viewer).
* Adaptive render resolution under thermal pressure.

### Security check of the original APK
The APK was unpacked and inspected before porting. Permissions: camera, internet, high-rate motion sensors.
I found no ad, analytics or tracking SDKs, no SMS, accessibility or device-admin use, and no unknown network endpoints.
The only runtime code loading is Google's own ARCore loader (`com.google.vr.dynamite`), which pulls ARCore from Google's ARCore app. The only device-ID call is an unused AndroidX helper that can't work without the phone-state permission, which the app doesn't request.
The only network feature is the video demo's Google Drive downloader, which this port keeps. The APK looked clean. In any case, none of its code is reused: this is a new Swift app.

## Build the IPA (free, in the cloud, works from Windows)

You can't build iPhone apps on Windows, so a GitHub Actions Mac does it for you:

1. Create a free GitHub account and a **new repository** (public repos get unlimited free Mac build minutes).
2. Upload **everything in this folder**, including the `.github` folder (*Add file → Upload files*, drag the folder contents in, then commit).
3. Open the **Actions** tab. The *Build unsigned IPA* workflow runs automatically (or press *Run workflow*). It takes about 5–10 minutes.
4. When it goes green, open **Releases** and download `CardboardXR.ipa`. It's also attached to the run as an artifact.

If the build fails, open the failed step: it prints the compiler errors. Paste them back to me and I'll fix them.

## Install on your iPhone from Windows

The IPA is unsigned, so a sideloading tool signs it with your own Apple ID:

**Sideloadly** (easiest on Windows)
1. Install Sideloadly from its official site, plus whatever it asks for (usually iTunes and iCloud from Apple's website, not the Microsoft Store versions).
2. Plug in your iPhone, trust the computer, drag `CardboardXR.ipa` into Sideloadly, enter your Apple ID and press **Start**.
3. On the iPhone: **Settings → Privacy & Security → Developer Mode → On** (it restarts), then **Settings → General → VPN & Device Management** → trust your Apple ID.

With a free Apple ID the app expires after 7 days. Re-sign it with Sideloadly to renew (AltStore can do this automatically).

## Using it
* **Phone AR mode:** tap the glass buttons, or point with your index finger (a glass cursor follows it) and pinch to press.
  Tap the camera view to place cubes, pop orbs or show the video controls.
* **Cardboard VR mode:** tap *Cardboard VR*, put the phone in the viewer (charging port on the right). Look at a button so the reticle grows, then pinch, press the viewer button, or keep looking for about 1.3 s.
* **Recenter:** the ◎ button. **Settings:** the gear, or hold an open palm up for 1 s.
* **Videos:** Import from Files, paste a Google Drive link (the file must be shared as *Anyone with the link*),
  or copy videos into the app's folder with Finder/Apple Devices. Filenames containing `180`, `sbs` or `tb` pick the right format automatically.

## Project layout
```
project.yml                 XcodeGen spec (the workflow generates the .xcodeproj)
Sources/App                 App entry, orientation lock
Sources/Core                AR session, LiDAR mesh, hand tracking, input routing, settings
Sources/Rendering           Metal compositor (passthrough, occlusion, lens distortion) + shaders
Sources/Demos               Lobby, Cube Sandbox, Air Paint, Portal, Orb Rush, 360 Video
Sources/UI                  Liquid Glass HUD, gaze targets, hand mask, panels
Resources                   App icon, sample videos from the original APK
```
If you have a Mac: `brew install xcodegen && xcodegen generate`, open `CardboardXR.xcodeproj`, pick your team and run.
