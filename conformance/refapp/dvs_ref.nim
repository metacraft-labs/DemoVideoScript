## `dvs-ref` — the `dvs` command line with the reference backend linked in
## process: `--backend refapp`, and one backend per planted defect
## (`refapp-stale-read`, `refapp-off-by-one`, `refapp-early-sync`,
## `refapp-read-side-effect`), one that withholds a capability, and one whose
## window redraws between a locate and a read (`refapp-churning`), and one whose
## every read takes 400 ms (`refapp-slow-read`).

import std/tables
import demo_video_script/[backend, cli]
import ./refapp_backend

when isMainModule:
  var builtins = initTable[string, BackendFactory]()
  builtins["refapp"] = proc (): Backend = newRefappBackend()
  for d in [dfStaleRead, dfOffByOne, dfEarlySync, dfReadSideEffect]:
    let defect = d
    builtins["refapp-" & $d] = proc (): Backend = newRefappBackend(defect)
  builtins["refapp-no-drag"] = proc (): Backend =
    newRefappBackend(dfNone, @["input.pointer.drag"])
  builtins["refapp-churning"] = proc (): Backend =
    newRefappBackend(dfNone, churning = true)
  builtins["refapp-slow-read"] = proc (): Backend =
    newRefappBackend(dfNone, slowReadMs = 400)
  builtins["refapp-no-mask"] = proc (): Backend =
    newRefappBackend(dfNone, @["record.mask"])
  dvsMain(builtins)
