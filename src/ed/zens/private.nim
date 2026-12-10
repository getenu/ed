import ed/[core, types {.all.}]

proc init*(
    _: type Change, T: type, changes: set[ChangeKind], field_name = ""
): Change[T] =
  Change[T](changes: changes, type_name: $Change[T], field_name: field_name)

proc init*[T](
    _: type Change, item: T, changes: set[ChangeKind], field_name = ""
): Change[T] =
  result = Change[T](
    item: item, changes: changes, type_name: $Change[T], field_name: field_name
  )

proc init*[T](
    _: type Change,
    item: T,
    changes: set[ChangeKind],
    index: int,
    shift = false,
    field_name = "",
): Change[T] =
  ## A positional change (see BaseChange.positional): a seq op addressed by
  ## `index` rather than by value, so replicas apply it at the same position.
  result = Change[T](
    item: item,
    changes: changes,
    type_name: $Change[T],
    field_name: field_name,
    positional: true,
    index: index,
    shift: shift,
  )

proc add_source*(source: var HashSet[string], id: string) {.inline.} =
  ## `source.incl id`, but an empty set starts small: a HashSet allocates 64
  ## slots on its first `incl`, and a source set holds one or two ids.
  if source.len == 0:
    source = init_hash_set[string](2)
  source.incl id

proc init*(
    _: type OperationContext,
    source: HashSet[string] = init_hash_set[string](2),
    ctx: EdContext = nil,
    origin = "",
    op_id: int64 = 0,
    base_lsn: int64 = 0,
): OperationContext =
  result = OperationContext()
  result.source = source
  result.origin = origin
  result.op_id = op_id
  result.base_lsn = base_lsn
  if ?ctx:
    result.source.add_source ctx.id
  when defined(ed_trace):
    result.trace = get_stack_trace()

template setup_op_ctx*(self: EdContext) =
  let op_ctx =
    if ?op_ctx:
      op_ctx
    else:
      OperationContext.init(source = [self.id].to_hash_set)

template privileged*() =
  private_access EdContext
  private_access EdBase
  private_access EdObject
  private_access EdBodyBase
  private_access EdBody
  private_access Lifetime
  private_access EdRef
  private_access DestroyListener
