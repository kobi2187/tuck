## Room for the compiler's recursion.
##
## Every pass walks the tree by calling itself, so how deep a program may go is
## how much stack there is. The usual 8 MB held an `elif` chain of about 500
## branches, or a sum of about 900 terms, in a debug build; past that the
## compiler crashed. Linux grows the main thread's stack up to the limit in
## force when it needs the page, and leaves 128 MB free below it, so raising
## the limit here is enough. Elsewhere the limit is fixed when the process
## starts, and this does nothing.

when defined(linux):
  import std/posix

  const
    StackResource = 3.cint                ## RLIMIT_STACK (<bits/resource.h>)
    Wanted = 120 * 1024 * 1024            ## under the 128 MB kept free

  proc deepenStack*() =
    ## Raises this process's own stack limit, as far as it is allowed to.
    var lim: RLimit
    if getrlimit(StackResource, lim) != 0: return
    if lim.rlim_cur < 0 or lim.rlim_cur >= Wanted: return  # unlimited, or enough
    lim.rlim_cur =
      if lim.rlim_max < 0: Wanted else: min(Wanted, lim.rlim_max)
    discard setrlimit(StackResource, lim)
else:
  proc deepenStack*() = discard
    ## Nothing to do: see the module comment.
