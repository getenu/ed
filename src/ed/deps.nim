import ed/features
export features

when defined(ed_embedded):
  # Bare metal: platform/embedded stands in for times/monotimes, locks and
  # threading/channels, and platform/netty for the network (see those files).
  import std/[tables, importutils, strutils, sequtils, sets, atomics]
  # (pretty, a debug printer ed re-exports, needs a terminal.)
  import pkg/flatty
  import ed/platform/[embedded, netty]
  export
    tables, importutils, strutils, sequtils, flatty, sets, atomics, embedded
  export netty except Message
else:
  import std/[tables, monotimes, times, importutils, strutils, sequtils, sets, locks, atomics]
  import pkg/threading/channels
  import pkg/[flatty, netty, pretty]
  # Calendar types stay out: times' seconds/milliseconds/minutes/hours build
  # TimeInterval and times.now() is a DateTime -- none of them mix with the
  # Duration/MonoTime arithmetic ed uses. utils/timing exports the monotonic
  # versions.
  export times except seconds, milliseconds, minutes, hours, now
  export
    tables, monotimes, importutils, strutils, sequtils, channels, flatty, pretty,
    sets, locks, atomics

  export netty except Message
