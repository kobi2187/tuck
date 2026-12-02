# compiler/system_types.nim — the system layer's data, as the parser builds it
# (docs/design/SYSTEM-DECLARATIONS.md). A `device` is a part's contract; a
# `system` is the parts wired together. Plain objects and seqs only: these sit
# inside the AST, which the module cache serialises.

type
  SysBound* = object
    ## `readGyro <= 40 us [measured]`: an upper bound, and its evidence.
    op*: string
    us*: int
    measured*: bool

  SysTransition* = object
    ## One edge of a device's protocol: `Armed -> Alarmed: Minute`. The label
    ## is one of the device's operations (`serves`, `setup`) or one of the
    ## events it raises.
    frm*, to*, label*: string
    line*: int

  SysPin* = object
    ## `PA4 [out]`: a pin a part owns. Port letter and number, parsed.
    name*: string
    port*: char           ## 'A'
    num*: int             ## 4
    dir*: string          ## "out", "in", "alt" from `[out]`; "" unstated
    line*: int

  SysBorrow* = object
    ## `borrows Ping until AudioEvents.PingDone`: the part holds a buffer lent
    ## to it until that event gives it back ("" : until the lender takes it).
    buffer*, until*: string
    line*: int

  DeviceDef* = object
    name*: string
    raises*, serves*, setup*, includes*: seq[string]
    bounds*: seq[SysBound]
    protoStart*: string           ## the protocol's state at power-up; "" = no protocol
    protocol*: seq[SysTransition]
    protoEnds*: seq[string]       ## `end:` in `protocol:`: where a part may be left on purpose
    handle*: string               ## `handle Session`: a type whose every value is a session
    exclusive*: bool              ## `handle Transaction [exclusive]`: one open at a time
    perStart*: string             ## `protocol per Session:`'s start
    perEnds*: seq[string]         ## its `end:` states: where a session may be dropped
    perProtocol*: seq[SysTransition]
    borrows*: seq[SysBorrow]
    failsOn*: seq[string]         ## `fails on AudioEvents.DmaError`: what counts as failing
    resetOp*: string              ## `reset stopStream`: back to `start` from any state
    line*: int

  SysInstance* = object
    name*, device*, phase*: string
    hw*: seq[string]              ## register-name prefixes it claims (`TIM2_`)
    pins*: seq[SysPin]
    owns*: seq[string]            ## `owns: Ping, Pong`: buffers this part holds at rest,
                                  ## or, on a supervisor, the parts it owns and restarts
    restarts*: string             ## a supervisor's strategy: one_for_one (default), one_for_all
    bindLines*: seq[string]
    bindPriority*, bindQueue*: int
    line*: int

  SysEdge* = object
    frm*, to*: string
    items*: seq[string]           ## for a `never`, "reach" marks `~>`
    pending*: bool                ## `a -> b: op [pending]`: planned, not built yet
    lends*: seq[string]           ## `a -> b: lends Ping, Pong`: buffers a may lend b
    line*: int

  SysChain* = object
    path*: seq[string]
    budgetUs*: int
    line*: int

  SysShare* = object
    ## `share target: int = 0 between speed, current [writer: speed]`: a value
    ## the listed parts share, touched only inside `lock target:`.
    name*, typ*, init*, writer*: string
    sharers*: seq[string]
    line*: int

  SystemDef* = object
    name*: string
    strict*: bool                 ## `system Quad [strict]:` — disagreements are errors
    instances*: seq[SysInstance]
    edges*, nevers*: seq[SysEdge]
    chains*: seq[SysChain]
    shared*: seq[string]
    shares*: seq[SysShare]
    line*: int
