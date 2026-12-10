## Smallest useful Ed program, compiled with an RP2040 firmware's flags
## (see embedded.sh). Exercises a context, a value, a seq and tracking.

import ed

proc bootstrap()  # defined last, so Ed.bootstrap sees every Ed type used

proc run*(): int =
  bootstrap()
  let count = ed(0)
  var items = Ed[seq[int]].init
  var seen = 0
  count.track proc(changes: seq[Change[int]]) {.gcsafe.} =
    seen += changes.len
  items.track proc(changes: seq[Change[int]]) {.gcsafe.} =
    seen += changes.len
  count.value = 1
  items.add 2
  seen

proc bootstrap() =
  Ed.bootstrap

when is_main_module:

  echo "seen ", run()
