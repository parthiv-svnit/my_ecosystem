# softcam (vendored)

[tshino/softcam](https://github.com/tshino/softcam), MIT licence (see `LICENSE`): a DirectShow
virtual camera with a small sender API. Ecosystem uses it to show a paired phone's camera to
Windows apps and sites as **Ecosystem Camera** (`engine/webcam.py` sends the frames).

Changes from upstream (`VERSION` is the upstream commit):

- `src/softcam/softcam.cpp`: own CLSID `{79D2820C-3DF9-4CCB-8D41-2807AA219C54}` and the name
  "Ecosystem Camera".
- `src/softcam/softcam.cpp`, `softcam.def`: `DllInstall` with `user` registers the camera for
  the current Windows user only (no administrator).
- `src/softcamcore/FrameBuffer.cpp`: own shared memory and mutex names.
- Only the library is kept (no examples, tests or VS2019 projects).
- `src/softcam/softcam.vcxproj`: no post-build step (it copied into a `dist` folder with
  unquoted paths, which fails in a folder with a space in its path).

Built by `build.py` (MSBuild, Release x64) into `build/softcam/softcam.dll`.
