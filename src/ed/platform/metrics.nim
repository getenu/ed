## Stand-in for nim-metrics under `-d:ed_embedded`: the gauges and counters
## ed declares, as no-ops (metrics imports os, times and locks, and there's
## no exporter on a device anyway).

type NoMetric* = object

template declare_public_gauge*(id: untyped, help: string, name = "",
    labels: open_array[string] = []) =
  var id* {.inject, used.}: NoMetric

template declare_public_counter*(id: untyped, help: string, name = "",
    labels: open_array[string] = []) =
  var id* {.inject, used.}: NoMetric

template set*(m: NoMetric, value: float64, label_values: open_array[string] = []) =
  discard
template inc*(m: NoMetric, amount: int64 = 1, label_values: open_array[string] = []) =
  discard
