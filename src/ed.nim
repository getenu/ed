## `Ed` - Reactive Data Framework for Enu
##
## `Ed` provides thread-safe, network-synchronized reactive data containers.
##
## **Warning:** Data consistency is eventual, not guaranteed. Do not use for
## critical data. Full consistency support planned for future versions.
##
## Basic usage:
## ```nim
## import ed
##
## Ed.bootstrap
## let name = ed("Enu")
## name.track proc(changes: auto) =
##   for change in changes:
##     echo "Changed: ", change.item
## name.value = "World"
## ```

when not defined(ed_embedded):
  import std/[monotimes]
  export monotimes

when defined(ed_embedded):
  import pkg/flatty
  export flatty
  # The app installs its clock, cross-core critical section and entropy.
  import ed/platform/embedded
  export
    EdClock, EdCritical, EdEntropy, set_ed_clock, set_ed_critical,
    set_ed_entropy
else:
  import pkg/[threading/channels, flatty]
  export channels, flatty

import ed/[types, zens, components, utils, lifecycle]
# The core container type and its helpers stay internal: apps name containers
# as `Ed[T]`.
export types except EdContainer, ed_core, as_ed
export zens, components, utils, lifecycle

when not defined(ed_embedded):
  # The network client (reconnecting remote subscribe). No network on embedded.
  import ed/client
  export client

import ed/objects
export objects
