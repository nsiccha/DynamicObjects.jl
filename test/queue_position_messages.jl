using TestItemRunner

@testitem "queue positions remain eager through admission and abandonment" tags=[:core] begin
using DynamicObjects
const DO = DynamicObjects
const TB = DynamicObjects.Treebars
q = DO.JobQueue(; max_running=1)
root = TB.initialize_progress!(:state; description="queue")
started = Channel{Int}(8)
releases = [Base.Event() for _ in 0:6]
seen = Int[]
observer = DO.observe_queue!(q) do item
    @test DO.queue_position(item, q) === nothing
    @test item.note == 0
    @test !isready(item.work)
    push!(seen, item.tag)
end
function take_started(expected)
    ready = timedwait(() -> isready(started), 20) === :ok
    @test ready
    ready || error("the next queued call did not start")
    @test take!(started) == expected
end
function enqueue_gated(i, status)
    DO.enqueue!(q, DO.QueuedCall(; status) do
        put!(started, i)
        wait(releases[i + 1])
        i
    end; tag=i)
end
try
    blocker = enqueue_gated(0, nothing)
    take_started(0)
    nodes = [TB.prepare_progress!(root; description="item $i") for i in 1:6]
    items = [enqueue_gated(i, nodes[i]) for i in 1:6]
    original_notes = [node.impl.message for node in nodes]
    @test seen == collect(0:6)
    @test all(i -> original_notes[i].values.position === i, 1:6)

    @test DO.abandon_queued!(q, items[[2, 5]], "test removal") == 2
    @test DO.abandon_queued!(q, items[[2, 5]]) == 0
    @test all(i -> items[i].note == 0 && TB.progress_state(nodes[i])["message"] == "", (2, 5))
    @test_throws ComputeAbandoned fetch(items[2].work)
    @test_throws ComputeAbandoned fetch(items[5].work)
    order = [1, 3, 4, 6]
    for (position, i) in enumerate(order)
        @test items[i].note == position
        @test TB.progress_state(nodes[i])["message"] == "queued · #$position"
    end

    notify(releases[1])
    for (admission, i) in enumerate(order)
        take_started(i)
        waiting = order[admission+1:end]
        @test [item.tag for item in DO.queued_items(q)] == waiting
        @test DO.queue_position(items[i], q) === nothing
        @test items[i].note == 0 && TB.progress_state(nodes[i])["message"] == ""
        @test DO.queue_settings(q).running == 1
        for (position, j) in enumerate(waiting)
            @test DO.queue_position(items[j], q) == position
            @test items[j].note == position
            @test TB.progress_state(nodes[j])["message"] == "queued · #$position"
        end
        # A previously obtained note stays a value, not a live queue reference.
        @test all(j -> original_notes[j].values.position === j, 1:6)
        notify(releases[i + 1])
        @test fetch(items[i].work) == i
    end
    @test fetch(blocker.work) == 0
    @test timedwait(() -> DO.queue_settings(q).running == 0, 20) === :ok
    @test isempty(DO.queued_items(q))
finally
    foreach(notify, releases)
    DO.configure_queue!(q; max_running=0)
    DO.unobserve_queue!(observer, q)
end
end
