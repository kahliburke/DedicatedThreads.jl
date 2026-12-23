# Waiting for a word of memory to change, parked in the OS rather than spinning: macOS's
# os_sync_wait_on_address, Linux's futex, Windows's WaitOnAddress. The wait is a GC-safe foreign
# call, so a garbage collection proceeds without the parked thread, which matters for threads that
# wait most of the time. With `shared`, the word may live in memory mapped by several processes
# (Windows parks only within a process, so a shared wait there naps and looks again).

const HAS_OS_SYNC = Ref(false)

function detect_address_wait()
    HAS_OS_SYNC[] = Sys.isapple() && try
        cglobal(:os_sync_wait_on_address_with_timeout) != C_NULL
    catch
        false
    end
    return nothing
end

const ETIMEDOUT = Sys.isapple() ? 60 : 110
const OS_CLOCK_MACH_ABSOLUTE_TIME = UInt32(32)
const FUTEX_WAIT, FUTEX_WAKE, FUTEX_PRIVATE_FLAG = Cint(0), Cint(1), Cint(128)
const SYS_FUTEX = Sys.ARCH === :x86_64 ? Clong(202) : Clong(98)        # aarch64

"""
    waits_among_tasks() -> Bool

Whether a wait here yields to Julia's other tasks rather than parking the thread in the OS: while a package
is precompiling, or on a pool without threads of its own. There the task that would wake it may run on
this same thread (a precompile has one), so parking the thread would wait for good.
"""
waits_among_tasks() = generating_output() || ((pool = task_pool()) !== nothing && !pool.dedicated)

"""
    task_pool()

The pool the calling task runs on: read from the task itself where a pool runs it (allocating nothing, so a pool's
threads can wait here as often as they like without making garbage), else from the scope (see [`current_pool`](@ref)).
"""
function task_pool()
    t = current_task()
    if isdefined(t, :code)                                      # (the root task has none)
        c = t.code; c isa PoolJob && return c.pool
    end
    return current_pool()
end

"""
    wait_on_address(p::Ptr{UInt32}, expected::UInt32; timeout = Inf, shared = false) -> Symbol

Park the calling thread while the word at `p` holds `expected`. Returns `:changed` when the word
differs (on entry, or after [`wake_address`](@ref)), or `:timeout` after `timeout` seconds. Wakeups
can be spurious, so callers re-check the word. The caller keeps the memory alive.

The thread is parked in a GC-safe call: a garbage collection does not wait for it. While a package
is precompiling, or on a pool without threads of its own (see [`DedicatedPool`](@ref)), the task yields
to Julia's other tasks until the word changes instead (see [`waits_among_tasks`](@ref)).
"""
function wait_on_address(p::Ptr{UInt32}, expected::UInt32; timeout::Real = Inf, shared::Bool = false)
    unsafe_load(p, :acquire) == expected || return :changed
    tns = isfinite(timeout) ? max(round(UInt64, timeout * 1e9), UInt64(1)) : UInt64(0)
    if waits_among_tasks()
        deadline = isfinite(timeout) ? time_ns() + tns : typemax(UInt64)
        while unsafe_load(p, :acquire) == expected
            time_ns() >= deadline && return :timeout
            yield()
        end
        return :changed
    elseif HAS_OS_SYNC[]
        flags = UInt32(shared ? 1 : 0)
        r = isfinite(timeout) ?
            @ccall(gc_safe = true, os_sync_wait_on_address_with_timeout(p::Ptr{UInt32}, UInt64(expected)::UInt64, 4::Csize_t,
                   flags::UInt32, OS_CLOCK_MACH_ABSOLUTE_TIME::UInt32, tns::UInt64)::Cint) :
            @ccall(gc_safe = true, os_sync_wait_on_address(p::Ptr{UInt32}, UInt64(expected)::UInt64, 4::Csize_t, flags::UInt32)::Cint)
        return r < 0 && Libc.errno() == ETIMEDOUT ? :timeout : :changed
    elseif Sys.islinux()
        op = shared ? FUTEX_WAIT : FUTEX_WAIT | FUTEX_PRIVATE_FLAG
        ts = Ref((Int64(tns ÷ 1_000_000_000), Int64(tns % 1_000_000_000)))
        r = isfinite(timeout) ?
            @ccall(gc_safe = true, syscall(SYS_FUTEX::Clong; p::Ptr{UInt32}, op::Cint, expected::UInt32, ts::Ref{Tuple{Int64,Int64}}, C_NULL::Ptr{Cvoid}, 0::Cint)::Clong) :
            @ccall(gc_safe = true, syscall(SYS_FUTEX::Clong; p::Ptr{UInt32}, op::Cint, expected::UInt32, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid}, 0::Cint)::Clong)
        return r < 0 && Libc.errno() == ETIMEDOUT ? :timeout : :changed
    elseif Sys.iswindows() && !shared
        ms = isfinite(timeout) ? UInt32(min(cld(tns, 1_000_000), 0xfffffffe)) : 0xffffffff   # INFINITE
        r = @ccall gc_safe = true "kernelbase".WaitOnAddress(p::Ptr{UInt32}, Ref(expected)::Ref{UInt32}, 4::Csize_t, ms::UInt32)::Cint
        return r == 0 && Libc.GetLastError() == ERROR_TIMEOUT ? :timeout : :changed
    end
    # No address wait for this: nap and look again.
    deadline = isfinite(timeout) ? time_ns() + tns : typemax(UInt64)
    while unsafe_load(p, :acquire) == expected
        time_ns() >= deadline && return :timeout
        nap()
    end
    return :changed
end

const ERROR_TIMEOUT = 1460

"A short sleep in the OS, GC-safe: a tenth of a millisecond, or Windows's shortest."
nap() = Sys.iswindows() ? (@ccall gc_safe = true "kernel32".Sleep(1::UInt32)::Cvoid) : (@ccall gc_safe = true usleep(100::Cuint)::Cint; nothing)

"""
    wake_address(p::Ptr{UInt32}; all = true, shared = false)

Wake threads parked in [`wait_on_address`](@ref) on `p`: all of them, or one. Store the new
value before waking; `shared` must match the waiters'.
"""
function wake_address(p::Ptr{UInt32}; all::Bool = true, shared::Bool = false)
    if HAS_OS_SYNC[]
        flags = UInt32(shared ? 1 : 0)
        all ? ccall(:os_sync_wake_by_address_all, Cint, (Ptr{UInt32}, Csize_t, UInt32), p, 4, flags) :
              ccall(:os_sync_wake_by_address_any, Cint, (Ptr{UInt32}, Csize_t, UInt32), p, 4, flags)
    elseif Sys.islinux()
        op = shared ? FUTEX_WAKE : FUTEX_WAKE | FUTEX_PRIVATE_FLAG
        @ccall syscall(SYS_FUTEX::Clong; p::Ptr{UInt32}, op::Cint, (all ? typemax(Cint) : Cint(1))::Cint)::Clong
    elseif Sys.iswindows() && !shared
        all ? @ccall("kernelbase".WakeByAddressAll(p::Ptr{UInt32})::Cvoid) : @ccall("kernelbase".WakeByAddressSingle(p::Ptr{UInt32})::Cvoid)
    end
    return nothing
end

"""
    Parker()

A wakeup for one waiting thread, parked by [`park`](@ref) in the OS (GC-safe, see
[`wait_on_address`](@ref)) and released by [`unpark`](@ref). An `unpark` that lands before the
`park` is kept, so none is lost.
"""
mutable struct Parker
    @atomic word::UInt32
end
Parker() = Parker(0)

word_ptr(p::Parker) = Ptr{UInt32}(pointer_from_objref(p))     # `word` is the first field

"""
    park(p::Parker; timeout = Inf) -> Bool

Wait until `p` is unparked, consuming the wakeup; `false` if `timeout` seconds passed first.
"""
function park(p::Parker; timeout::Real = Inf)
    deadline = isfinite(timeout) ? time_ns() + round(UInt64, timeout * 1e9) : typemax(UInt64)
    GC.@preserve p while true
        (@atomicswap p.word = UInt32(0)) == 1 && return true
        left = deadline == typemax(UInt64) ? Inf : (Int64(deadline) - Int64(time_ns())) / 1e9
        left <= 0 && return false
        wait_on_address(word_ptr(p), UInt32(0); timeout = left)
    end
end

"""
    unpark(p::Parker)

Wake the thread parked on `p`, or let its next [`park`](@ref) return at once.
"""
function unpark(p::Parker)
    GC.@preserve p begin
        @atomic p.word = UInt32(1)
        wake_address(word_ptr(p); all = false)
    end
    return nothing
end
