# msgpack4nim unpacks Nim case objects by assigning the discriminant after
# construction; this flag relaxes that runtime check (compiler/modules.nim
# AST cache). ponytail: replace with custom unpack procs if the flag ever bites.
switch("define", "nimOldCaseObjects")

# Each backend lowers its OWN copy of the checked AST (tuck.nim), so Nim's
# lowering never mutates the tree Odin then reads. deepCopy needs enabling
# under ORC.
switch("deepcopy", "on")

# --- Build speed. This is a COMPILER project: the compiler is rebuilt on
# every test run, so build time is inner-loop time, not release time. None of
# these change emitted output.
when not defined(release) and not defined(danger):
  switch("cc", "clang")            # ~15% faster than gcc here
  # Nim's incremental mode stays off: a new member in the middle of an enum
  # leaves modules that name later ones only in a body compiled against the old
  # numbers (every diagnostic printed its neighbour's), and it saves no time
  # (16.4 s without it, 17.2 with, after a change to one module).
  switch("incremental", "off")
  switch("parallelBuild", "0")     # 0 = one C job per core
  # A debug build stops at 2000 nested calls, which a few hundred `if`s in one
  # loop or `elif`s in one chain reach. compiler/deep_stack makes room for
  # this many (the counter is an int16).
  switch("define", "nimCallDepthLimit=32000")

