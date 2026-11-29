@enum PoolState::UInt8 OPEN CLOSING CLOSED

"""
    DedicatedPool(n::Integer; name::Symbol, realtime::Union{Nothing,Realtime} = nothing, qos::Union{Nothing,Symbol} = nothing)
    DedicatedPool(f, n::Integer; name::Symbol, realtime = nothing, qos = nothing)

A pool of `n` dedicated OS threads, created at runtime and separate from Julia's `:default` and
`:interactive` pools. Run work on it with [`spawn`](@ref); tasks it runs, and their children,
spawn into the same pool. Call `close(pool)` when done; the do-block form closes automatically.

Threads are taken from a process-wide cache of threads released by closed pools before new ones
are started.

A task starts on whichever pool thread is free and then stays on that thread for its lifetime;
blocking operations (locks, IO, `sleep`, `wait`) free the thread for other pool tasks.

With `realtime`, each thread asks for real-time scheduling (see [`Realtime`](@ref)) while it
belongs to the pool, and returns to the ordinary policy when the pool closes; whether the system
granted it is [`realtime_granted`](@ref).

With `qos` (macOS), each thread is in that quality-of-service class while it belongs to the pool
(see [`qos!`](@ref)): `:interactive` or `:initiated` for work someone waits on, kept on the
performance cores. It returns to the class it had when the pool closes. A thread that has been under
real-time scheduling takes no class; whether each took it is [`qos_granted`](@ref).

With `dedicated = false` the pool has no threads of its own: its tasks run as ordinary Julia tasks, still the
pool's (so their `spawn`s come back to it, and `close` waits for them), with no real-time scheduling or class.
That is the default while a package is being precompiled (see [`generating_output`](@ref)), where threads made at
runtime cannot be: so a precompile workload can build and run what makes pools.
"""
mutable struct DedicatedPool
    const name::Symbol
    const dedicated::Bool
    const realtime::Union{Nothing,Realtime}
    const qos::Union{Nothing,Symbol}
    # Whether each worker's real-time request was granted, set as the worker joins.
    const granted::Vector{Bool}
    # Whether each worker took the pool's quality-of-service class, and the class it had before.
    const qosgranted::Vector{Bool}
    const priorqos::Vector{Symbol}
    # One item per worker once it has applied the pool's scheduling policy.
    const joined::Channel{Nothing}
    const workers::Vector{Worker}
    # Guards `queue`, `idle`, and writes to `state`. Critical sections are a few instructions and
    # never block, so a spin lock beats parking on contention.
    const lock::Threads.SpinLock
    # Spawned tasks no worker has started yet.
    const queue::Vector{Task}
    # `length(queue)`, written under `lock` and readable without it.
    @atomic queued::Int
    # Dispatchers parked waiting for work, most recently parked last.
    const idle::Vector{Worker}
    # Spawned tasks that have not finished. Incremented under `lock` (with the state check);
    # decremented without it.
    @atomic outstanding::Int
    @atomic state::PoolState
    # Set once the pool is closing and `outstanding` reaches zero.
    const drained::Threads.Event
    # One item per worker handed back to the thread cache.
    const released::Channel{Nothing}
    const closed::Threads.Event
    # Scope binding `current_pool()` to this pool, for tasks spawned from an empty scope.
    root_scope::Scope

    function DedicatedPool(n::Integer; name::Symbol = default_pool_name(), realtime::Union{Nothing,Realtime} = nothing,
                           qos::Union{Nothing,Symbol} = nothing, dedicated::Bool = !generating_output())
        n >= 1 || throw(ArgumentError("a thread pool needs at least one thread, got $n"))
        qos === nothing || haskey(QOS_CLASSES, qos) ||
            throw(ArgumentError("a quality-of-service class is one of $(join(keys(QOS_CLASSES), ", ")), got $qos"))
        pool = new(name, dedicated, realtime, qos, fill(false, n), fill(false, n), fill(:unspecified, n), Channel{Nothing}(n), Worker[],
                   Threads.SpinLock(), Task[], 0, Worker[], 0, OPEN, Threads.Event(), Channel{Nothing}(n), Threads.Event())
        pool.root_scope = Scope(nothing, CURRENT_POOL => pool)
        dedicated || return pool
        append!(pool.workers, acquire_workers(Int(n)))
        for (index, w) in enumerate(pool.workers)
            @atomic w.pool = pool
            put!(w.assignments, (pool, index))
        end
        # Returned once every thread runs under the pool's policy, so `realtime_granted` is final.
        for _ in 1:n
            take!(pool.joined)
        end
        return pool
    end
end

function DedicatedPool(f, n::Integer; kwargs...)
    pool = DedicatedPool(n; kwargs...)
    try
        return f(pool)
    finally
        close(pool)
    end
end

"""
    generating_output() -> Bool

Whether this process is precompiling a package (or otherwise writing out compiled code): where a pool is made
without threads of its own unless asked (see [`DedicatedPool`](@ref)).
"""
generating_output() = ccall(:jl_generating_output, Cint, ()) != 0

const POOL_COUNTER = Threads.Atomic{Int}(0)
default_pool_name() = Symbol("pool", Threads.atomic_add!(POOL_COUNTER, 1) + 1)

const CURRENT_POOL = ScopedValue{Union{Nothing,DedicatedPool}}(nothing)

"""
    current_pool()

The pool that [`spawn`](@ref) without an explicit pool submits to: set by [`with_pool`](@ref)
and inherited by every task a pool runs. `nothing` outside any pool.
"""
current_pool() = CURRENT_POOL[]

"""
    with_pool(f, pool::DedicatedPool)
    with_pool(f, nothing)

Call `f()` with `pool` as the [`current_pool`](@ref), so `spawn` calls made by `f` and by tasks
it creates go to `pool`. With `nothing`, `f()` runs outside any pool and its `spawn` calls go to
Julia's `:default` pool, even when called from a pool task; for code that hosts other code on a
pool without making that pool the guest's default.
"""
with_pool(f, pool::Union{Nothing,DedicatedPool}) = @with CURRENT_POOL => pool f()

# Wraps a spawned function to account for its completion, and marks the task as belonging to
# `pool` (read back through `current_task().code`).
struct PoolJob{F}
    f::F
    pool::DedicatedPool
end

function (job::PoolJob)()
    try
        return job.f()
    finally
        task_done!(job.pool)
    end
end

"""
    spawn(f, pool::DedicatedPool) -> Task
    spawn(f) -> Task

Run `f()` on a thread of `pool` and return its `Task`; `fetch` it for the result. Without a pool,
submit to [`current_pool`](@ref), or to Julia's `:default` pool if there is none, so code written
against `spawn` runs in whichever pool its caller chose.
"""
function spawn(f, pool::DedicatedPool)
    task = Task(PoolJob(f, pool))
    if CURRENT_POOL[] !== pool
        parent = current_scope()
        set_scope!(task, parent === nothing ? pool.root_scope : Scope(parent, CURRENT_POOL => pool))
    end
    submit!(pool, task)
    return task
end

function spawn(f)
    pool = CURRENT_POOL[]
    return pool === nothing ? Threads.@spawn(f()) : spawn(f, pool)
end

function submit!(pool::DedicatedPool, task::Task)
    w = @lock pool.lock begin
        if @atomic(pool.state) != OPEN
            :closed
        else
            @atomic pool.outstanding += 1
            pool.dedicated ? (push!(pool.queue, task); @atomic(pool.queued = length(pool.queue)); isempty(pool.idle) ? nothing : pop!(pool.idle)) :
                             :julia
        end
    end
    w === :closed && throw(InvalidStateException("thread pool $(pool.name) is closed", :closed))
    if w === :julia                                          # a pool without threads: on Julia's own
        task.sticky = false; schedule(task)
    else
        w === nothing || notify(w.wake)
    end
    return task
end

function task_done!(pool::DedicatedPool)
    # `close` stores CLOSING before reading `outstanding`, and this decrements before reading
    # `state`, so at least one side sees the pool drained.
    remaining = @atomic pool.outstanding -= 1
    remaining == 0 && @atomic(pool.state) == CLOSING && notify(pool.drained)
    return nothing
end

# Runs as the root task of each worker thread while it belongs to `pool`. A thread with nothing
# else runnable takes the next queued task. A busy thread leaves queued tasks for idle threads,
# but takes one per turn when no thread in the pool is idle, so new tasks share busy threads
# round-robin instead of waiting for the load to end. A taken task is pinned to this thread and
# runs once the dispatcher yields.
function dispatch(pool::DedicatedPool, w::Worker)
    tid = @atomic w.tid
    while true
        @atomic(pool.state) == CLOSED && return
        busy = !local_queue_empty(tid)
        if busy && @atomic(pool.queued) == 0
            yield()
            continue
        end
        next = @lock pool.lock begin
            if @atomic(pool.state) == CLOSED
                :closed
            elseif isempty(pool.queue)
                busy || push!(pool.idle, w)
                busy ? :busy : :idle
            elseif busy && !isempty(pool.idle)
                :busy
            else
                task = popfirst!(pool.queue)
                @atomic pool.queued = length(pool.queue)
                task
            end
        end
        if next === :closed
            return
        elseif next === :busy
            yield()
        elseif next === :idle
            # Woken by `submit!` or `close`.
            @atomic(pool.state) == CLOSED || wait(w.wake)
        else
            schedule(pin!(next::Task, tid))
            yield()
        end
    end
end

worker_released!(pool::DedicatedPool) = put!(pool.released, nothing)

# Runs on worker `index`'s thread as it joins `pool`, before it takes any task.
function worker_joined!(pool::DedicatedPool, index::Int)
    pool.realtime === nothing || (pool.granted[index] = realtime!(pool.realtime))
    pool.qos === nothing || (pool.priorqos[index] = qos(); pool.qosgranted[index] = qos!(pool.qos))
    put!(pool.joined, nothing)
end

# Runs on the worker's thread as it leaves `pool`, so the next pool gets an ordinary thread.
function worker_leaving!(pool::DedicatedPool, index::Int)
    pool.granted[index] && realtime!(nothing)
    pool.qosgranted[index] && (q = pool.priorqos[index]; qos!(q === :unspecified ? :default : q))
    nothing
end

"""
    realtime_granted(pool::DedicatedPool) -> Vector{Bool}

For each thread of `pool`, whether the system granted the pool's real-time request; all `false`
for a pool without one.
"""
realtime_granted(pool::DedicatedPool) = copy(pool.granted)

"""
    qos_granted(pool::DedicatedPool) -> Vector{Bool}

For each thread of `pool`, whether it took the pool's quality-of-service class; all `false` for a
pool without one, and off macOS.
"""
qos_granted(pool::DedicatedPool) = copy(pool.qosgranted)

"""
    close(pool::DedicatedPool)

Stop accepting work, wait for every spawned task to finish (including queued ones), then return
the pool's threads to the cache. Closing from one of the pool's own tasks throws, since it would
wait for itself.
"""
function Base.close(pool::DedicatedPool)
    ct = current_task()
    # Root tasks (the main task, a thread's initial task) have no `code`.
    job = isdefined(ct, :code) ? ct.code : nothing
    if job isa PoolJob && job.pool === pool
        throw(ArgumentError("cannot close thread pool $(pool.name) from one of its own tasks"))
    end
    first_closer = @lock pool.lock begin
        opening = @atomic(pool.state) == OPEN
        opening && @atomic pool.state = CLOSING
        opening
    end
    if !first_closer
        wait(pool.closed)
        return nothing
    end
    @atomic(pool.outstanding) == 0 && notify(pool.drained)
    wait(pool.drained)
    idle = @lock pool.lock begin
        @atomic pool.state = CLOSED
        parked = copy(pool.idle)
        empty!(pool.idle)
        parked
    end
    foreach(w -> notify(w.wake), idle)
    for _ in pool.workers                                    # (none for a pool without threads)
        take!(pool.released)
    end
    notify(pool.closed)
    return nothing
end

# A pool is bound to OS threads in this process. A deserialized copy (from a cache, or another
# process) would accept tasks that no thread ever runs, so refuse to serialize one.
function Serialization.serialize(::AbstractSerializer, pool::DedicatedPool)
    throw(ArgumentError("DedicatedPool :$(pool.name) is bound to this process's threads and cannot be serialized"))
end

Base.isopen(pool::DedicatedPool) = @atomic(pool.state) == OPEN

"""
    Threads.nthreads(pool::DedicatedPool)

Number of threads in `pool`.
"""
Threads.nthreads(pool::DedicatedPool) = length(pool.workers)

"""
    threadids(pool::DedicatedPool)

Julia thread ids of the threads in `pool`.
"""
threadids(pool::DedicatedPool) = [@atomic(w.tid) for w in pool.workers]

function Base.show(io::IO, pool::DedicatedPool)
    state = lowercase(string(@atomic pool.state))
    queued = @lock pool.lock length(pool.queue)
    print(io, "DedicatedPool(:", pool.name, ", ", pool.dedicated ? "$(length(pool.workers)) threads" : "on Julia's threads", ", ", state,
          ", ", queued, " queued)")
end
