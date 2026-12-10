## Two contexts syncing over platform/embedded's ring channels, the shape a
## dual-core microcontroller uses (one context per core). Run natively with
## the embedded profile to check the shims at runtime:
##
##   nim c -r -d:ed_embedded -d:nim_type_names -d:nim_preview_hash_ref \
##     --mm:arc --threads:off --path:src embedded/sync.nim

import ed

proc bootstrap()  # defined last, so Ed.bootstrap sees every Ed type used

proc run*(): string =
  bootstrap()
  var
    io = EdContext.init(id = "io")
    ui = EdContext.init(id = "ui")
  ui.subscribe(io)
  io.tick           # the authority accepts the subscription

  var count = Ed[int].init(ctx = io)
  var names = Ed[seq[string]].init(ctx = io)
  ui.tick
  var ui_count = Ed[int](ui[count])
  var ui_names = Ed[seq[string]](ui[names])

  var ui_seen = 0
  ui_count.track proc(changes: seq[Change[int]]) {.gcsafe.} =
    ui_seen += changes.len

  for i in 1 .. 200:      # well past the ring's capacity, ticking as we go
    count.value = i
    if i mod 50 == 0:
      names.add "n" & $i
    io.tick
    ui.tick

  # And back the other way: the ui side writes, io sees it.
  ui_names.add "from ui"
  ui.tick
  io.tick

  result = "count=" & $ui_count.value & " names=" & $ui_names.value.len &
    " io_names=" & $names.value.len & " ui_seen=" & $ui_seen
  io.destroy
  ui.destroy

proc bootstrap() =
  Ed.bootstrap

when is_main_module:
  echo run()
