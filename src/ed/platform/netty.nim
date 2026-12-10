## Stand-in for netty under `-d:ed_embedded` (no network): the types ed's
## remote-sync code names, so it compiles. Nothing creates a Reactor unless an
## app listens or subscribes remotely, and that fails loudly here.

type
  Port* = distinct uint16
  Address* = object
    host*: string
    port*: Port
  Connection* = ref object
    address*: Address
  Message* = object
    conn*: Connection
    data*: string
  Socket = object
  Reactor* = ref object
    messages*: seq[Message]
    dead_connections*: seq[Connection]
    socket*: Socket

proc close*(s: Socket) = discard

proc no_network() {.noreturn.} =
  raise_assert "ed: built with -d:ed_embedded, which has no network"

proc new_reactor*(): Reactor = no_network()
proc new_reactor*(address: string, port: int): Reactor = no_network()
proc connect*(r: Reactor, address: string, port: int): Connection = no_network()
proc send*(r: Reactor, c: Connection, data: string) = no_network()
proc disconnect*(r: Reactor, c: Connection) = no_network()
proc tick*(r: Reactor) = discard
