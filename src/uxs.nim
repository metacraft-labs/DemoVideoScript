## `uxs` — the UXS (UX Scenario) command line, alias for `dvs`
## (see demo_video_script/cli.nim).
## Out-of-process backends are reached with `--backend cmd:PROGRAM`.

import demo_video_script/[cli, orphans]

when isMainModule:
  installOrphanReaper()
  dvsMain()
