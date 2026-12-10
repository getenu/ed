## Compile-time feature switches. Each `ed_no_*` define compiles a feature out
## entirely -- its code, its message handlers and its per-type instantiations
## -- for builds where size matters more than the feature.
##
## - `-d:ed_no_network`: remote sync (listen, remote subscribe, the subscribe
##   handshake, keepalives, wire compression). Contexts in one process still
##   sync through channels.
## - `-d:ed_no_partial`: partial replicas -- fetch, paging, per-key interest,
##   materialize-on-access, and eviction (which only reclaims partial-replica
##   bodies). Every subscriber is a full replica.
## - `-d:ed_no_store`: the durable store (append log, snapshots, replay).
##
## `-d:ed_embedded` implies `ed_no_network` and `ed_no_store`: a bare-metal
## target has no sockets and no filesystem.

const
  ed_network* = not (defined(ed_no_network) or defined(ed_embedded))
  ed_partial* = not defined(ed_no_partial)
  ed_store* = not (defined(ed_no_store) or defined(ed_embedded))
