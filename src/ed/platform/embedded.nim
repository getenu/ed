## Platform layer for `-d:ed_embedded`: bare-metal targets (a microcontroller,
## `--os:any`, no OS threads), where std/times, std/locks, threading/channels,
## netty and std/net don't exist or don't make sense.
##
## It provides just the slice of each that ed uses, with the same names, so the
## rest of ed compiles unchanged:
##
## - **Time.** `MonoTime`/`Duration`, from a clock the app supplies with
##   `set_ed_clock` (microseconds since boot; the default is a counter that only
##   moves when read, which is enough for ordering).
## - **Locks.** No-ops: contexts on one core never race. Ed's process-wide
##   registries (types, dead handles) are written at bootstrap and by their
##   context's own core, never concurrently.
## - **Channels.** `Chan[T]`: a fixed-capacity ring of `T` in memory both
##   sides can reach. Moves values in and out, as threading/channels does.
##   Two contexts on two cores (an RP2040's core0/core1) talk through a pair
##   of these, guarded by the critical section the app installs with
##   `set_ed_critical` (a hardware spinlock, say). On one core it's a no-op.
##
## The network stubs are `platform/netty.nim` (named for the module they stand
## in for, which ed's types refer to by name).

import std/isolation
export isolation

# --- clock ---------------------------------------------------------------------

type
  EdClock* = proc(): int64 {.nimcall, gcsafe, raises: [].}
    ## Microseconds since some fixed point (boot), monotonic.

var fallback_us: int64
proc fallback_clock(): int64 {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    inc fallback_us
    fallback_us

var ed_clock: EdClock = fallback_clock

proc set_ed_clock*(clock: EdClock) =
  ## Install the app's monotonic clock (e.g. the RP2040's `time_us_64`).
  ed_clock = clock

type
  Duration* = object
    ## A span of time, nanosecond resolution (as std/times' Duration).
    nanos: int64
  MonoTime* = object
    ## A monotonic instant (as std/monotimes' MonoTime).
    ticks: int64

const DurationZero* = Duration()

proc init_duration*(nanoseconds = 0'i64; microseconds = 0'i64;
    milliseconds = 0'i64; seconds = 0'i64; minutes = 0'i64; hours = 0'i64;
    days = 0'i64): Duration =
  Duration(nanos: nanoseconds + microseconds * 1_000 + milliseconds * 1_000_000 +
    (seconds + minutes * 60 + hours * 3_600 + days * 86_400) * 1_000_000_000)

proc in_nanoseconds*(d: Duration): int64 = d.nanos
proc in_microseconds*(d: Duration): int64 = d.nanos div 1_000
proc in_milliseconds*(d: Duration): int64 = d.nanos div 1_000_000
proc in_seconds*(d: Duration): int64 = d.nanos div 1_000_000_000

proc `+`*(a, b: Duration): Duration = Duration(nanos: a.nanos + b.nanos)
proc `-`*(a, b: Duration): Duration = Duration(nanos: a.nanos - b.nanos)
proc `+=`*(a: var Duration, b: Duration) = a.nanos += b.nanos
proc `-=`*(a: var Duration, b: Duration) = a.nanos -= b.nanos
proc `<`*(a, b: Duration): bool = a.nanos < b.nanos
proc `<=`*(a, b: Duration): bool = a.nanos <= b.nanos
proc `==`*(a, b: Duration): bool = a.nanos == b.nanos
proc `$`*(d: Duration): string = $(d.nanos div 1_000) & " us"

proc get_mono_time*(): MonoTime {.gcsafe.} =
  {.cast(gcsafe).}:
    MonoTime(ticks: ed_clock() * 1_000)

proc ticks*(t: MonoTime): int64 = t.ticks
proc high*(T: type MonoTime): MonoTime = MonoTime(ticks: high(int64))
proc low*(T: type MonoTime): MonoTime = MonoTime(ticks: low(int64))
proc `-`*(a, b: MonoTime): Duration = Duration(nanos: a.ticks - b.ticks)
proc `+`*(a: MonoTime, d: Duration): MonoTime = MonoTime(ticks: a.ticks + d.nanos)
proc `-`*(a: MonoTime, d: Duration): MonoTime = MonoTime(ticks: a.ticks - d.nanos)
proc `<`*(a, b: MonoTime): bool = a.ticks < b.ticks
proc `<=`*(a, b: MonoTime): bool = a.ticks <= b.ticks
proc `==`*(a, b: MonoTime): bool = a.ticks == b.ticks
proc `$`*(t: MonoTime): string = $t.ticks

proc epoch_time*(): float64 =
  ## Seconds on the app clock. There's no wall clock; ed only takes
  ## differences of these.
  float64(get_mono_time().ticks) / 1e9

# --- locks ---------------------------------------------------------------------

type Lock* = object

proc init_lock*(l: var Lock) {.inline.} = discard
proc deinit_lock*(l: var Lock) {.inline.} = discard
proc acquire*(l: var Lock) {.inline.} = discard
proc release*(l: var Lock) {.inline.} = discard
proc try_acquire*(l: var Lock): bool {.inline.} = true
template with_lock*(l: Lock, body: untyped) =
  body

# --- channels ------------------------------------------------------------------

type
  EdCritical* = proc(enter: bool) {.nimcall, gcsafe, raises: [].}
    ## Enter (true) or leave (false) a critical section shared by every core
    ## that runs a context.

proc no_critical(enter: bool) {.nimcall, gcsafe, raises: [].} = discard
var ed_critical: EdCritical = no_critical

proc set_ed_critical*(cs: EdCritical) =
  ## Install the cross-core critical section (e.g. an RP2040 hardware spinlock
  ## taken with interrupts masked). Not needed on one core.
  ed_critical = cs

template critical(body: untyped) =
  {.cast(gcsafe).}:
    ed_critical(true)
    try:
      body
    finally:
      ed_critical(false)

type
  ChanObj[T] = object
    head, count: int          # next slot to read; items queued
    slots: seq[T]
  Chan*[T] = object
    ## A bounded FIFO of T. Copies share the ring (a handle, as
    ## threading/channels' Chan). The ring lives until the program ends:
    ## contexts on a device live as long as the firmware does.
    d: ptr ChanObj[T]

proc new_chan*[T](elements: Positive = 30): Chan[T] =
  result.d = create(ChanObj[T])
  result.d.slots = new_seq[T](elements)

proc len*[T](c: Chan[T]): int =
  ## Capacity (as ed's `len` on threading/channels' Chan).
  c.d.slots.len

proc peek*[T](c: Chan[T]): int =
  ## Items queued.
  critical: result = c.d.count

proc remaining*[T](c: Chan[T]): int = c.len - c.peek
proc full*[T](c: Chan[T]): bool = c.remaining == 0

proc put[T](c: Chan[T], src: var T): bool =
  critical:
    let d = c.d
    if d.count < d.slots.len:
      d.slots[(d.head + d.count) mod d.slots.len] = move src
      inc d.count
      result = true

proc try_take*[T](c: Chan[T], src: var Isolated[T]): bool =
  ## Enqueue if there's room; on success `src` is consumed.
  var v = src.extract
  result = c.put(v)
  if not result: src = unsafe_isolate(v)

proc try_send*[T](c: Chan[T], src: sink Isolated[T]): bool =
  var src = src
  c.try_take(src)

template try_send*[T](c: Chan[T], src: T): bool =
  try_send(c, isolate(src))

proc send*[T](c: Chan[T], src: sink T) =
  ## Enqueue, waiting for room. With both contexts ticked from their own
  ## cores this waits for the other core to drain; on one core a full ring
  ## can't drain, so that's an error (size the ring, or buffer).
  var v = src
  while not c.put(v):
    when compile_option("threads"): discard
    else:
      if ed_critical == no_critical:
        raise_assert "ed: channel full (single core: nothing will drain it)"

proc try_recv*[T](c: Chan[T], dst: var T): bool =
  critical:
    let d = c.d
    if d.count > 0:
      dst = move d.slots[d.head]
      d.head = (d.head + 1) mod d.slots.len
      dec d.count
      result = true

proc recv*[T](c: Chan[T], dst: var T) =
  while not c.try_recv(dst): discard

# --- entropy -------------------------------------------------------------------

type EdEntropy* = proc(): uint64 {.nimcall, gcsafe, raises: [].}

proc clock_entropy(): uint64 {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    uint64(ed_clock()) * 0x9E37_79B9_7F4A_7C15'u64

var ed_entropy*: EdEntropy = clock_entropy
  ## Seeds incarnation numbers. The default mixes the clock; install a real
  ## source (an RP2040's ROSC random bit, say) with `set_ed_entropy`.

proc set_ed_entropy*(e: EdEntropy) = ed_entropy = e

# --- threads -------------------------------------------------------------------

proc get_thread_id*(): int =
  ## No OS threads. Context ids only use this as a readable prefix.
  0
