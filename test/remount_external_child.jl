using TestItemRunner

@testmodule RemountExternalFixtures begin
using DynamicObjects
export ExtChild, ExtGrand, ExtRoot, REC_CALLS, REC_ELSEWHERE, rec_reset!

const REC_CALLS = Dict{String,Int}()
const REC_LOCK = ReentrantLock()
_rec_bump!(k) = lock(() -> (REC_CALLS[k] = get(REC_CALLS, k, 0) + 1), REC_LOCK)
rec_reset!() = (empty!(REC_CALLS); nothing)

# External children: everything they know arrives as constructor kwargs.
@dynamicstruct struct ExtGrand
    __parent__ = nothing
    label::String = ""
    work = (_rec_bump!("grand:" * label); Ref(label))
end

@dynamicstruct struct ExtChild
    __parent__ = nothing
    __req__ = nothing
    __prefix__ = __parent__.__prefix__ * "/" * arg
    arg::String = ""
    work = (_rec_bump!("child:" * arg); Ref(arg))
    result(stage) = (_rec_bump!(arg * ":" * stage); Ref((arg, stage)))
    slow(started, release) = begin
        _rec_bump!("slow")
        put!(started, nothing)
        wait(release)
        Ref(arg)
    end
    @include grand = ExtGrand(; label = arg * "/grand")
end

# Not the parent of anything it is passed to below.
const REC_ELSEWHERE = ExtChild(; arg = "elsewhere")

_rec_self_url(o) = o.__prefix__ * "/self"

# `__prefix__` is the context each view rebinds.
@dynamicstruct struct ExtRoot
    __prefix__ = ""
    __req__ = nothing
    url = __prefix__ * "/openapi"
    @include through_property = ExtChild(; arg = url)
    @include direct = ExtChild(; arg = __prefix__)
    # Reads the context through `__self__`, which the dependency scan cannot follow.
    @include through_self = ExtChild(; arg = _rec_self_url(__self__))
    @include constant = ExtChild(; arg = "constant")
    @include elsewhere = ExtChild(; __parent__ = REC_ELSEWHERE, arg = "other parent")
    keyed(k) = ExtChild(; __parent__ = __self__, arg = url * "/" * string(k))
    mounted(k; suffix="") = ExtChild(; __parent__ = __self__, arg = k * suffix)
    defaulted(k; path=url) = ExtChild(; __parent__ = __self__, arg = path * "/" * k)
    @fresh uncached(k) = ExtChild(; __parent__ = __self__, arg = k)
end

# The registration `@htmx` emits for every external `@include`.
for name in (:through_property, :direct, :through_self, :constant, :elsewhere, :keyed,
             :mounted, :defaulted, :uncached)
    @eval DynamicObjects._nested_struct_type(::Type{ExtRoot}, ::Val{$(QuoteNode(name))}) = ExtChild
end
DynamicObjects._nested_struct_type(::Type{ExtChild}, ::Val{:grand}) = ExtGrand
end

@testitem "an external child's constructor arguments follow each remount view's context" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot(; __prefix__="/first")
# Realized on the retained source first, as HTMXObjects' root priming does.
for name in (:through_property, :direct, :through_self, :constant, :elsewhere)
    getproperty(source, name).work
end
for prefix in ("/first", "/p/A", "")
    v = remount(source; __prefix__=prefix)
    @test v.url == prefix * "/openapi"
    @test v.through_property.arg == prefix * "/openapi"
    @test v.direct.arg == prefix
    @test v.through_self.arg == prefix * "/self"
    @test v.through_property.work[] == prefix * "/openapi"
    @test v.constant.arg == "constant"
    @test v.constant.__parent__ === v
end
# A child built the same way under every view shares the source child's work.
@test REC_CALLS["child:constant"] == 1
@test REC_CALLS["child:/first/openapi"] == 1
@test REC_CALLS["child:/p/A/openapi"] == 1
@test REC_CALLS["child:/openapi"] == 1
end

@testitem "a remount view shares the source's external child when it constructs it alike" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot(; __prefix__="/first")
retained = source.through_property
retained_work = retained.work
same = remount(source; __prefix__="/first")
other = remount(source; __prefix__="/p/A")
# Same constructor arguments: the view's own child instance over the source child's cache.
@test same.through_property !== retained
@test same.through_property.__parent__ === same
@test same.through_property.work === retained_work
# Its progress shows in the view's own tree, not in the source's.
@test same.through_property.__status__.parent === same.__status__
@test retained.__status__.parent === source.__status__
# Different arguments: a child of the view's own.
@test other.through_property.__parent__ === other
@test other.through_property.work !== retained_work
@test other.through_property.work[] == "/p/A/openapi"
@test REC_CALLS["child:/first/openapi"] == 1
@test REC_CALLS["child:/p/A/openapi"] == 1
# Reading through the view never rebuilds or replaces the source's child.
@test source.through_property === retained
@test retained.__parent__ === source
end

@testitem "adopting the source's external child adds nothing to the retained progress tree" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot(; __prefix__="/first")
source.constant.work
source.through_property.work
source.keyed(1).work
nodes() = length(source.__status__.children)
before = nodes()
for _ in 1:20
    v = remount(source; __prefix__="/first")
    v.constant.work
    v.through_property.work
    v.keyed(1).work
end
@test nodes() == before
end

@testitem "an indexed external child is constructed per remount view key" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot(; __prefix__="/first")
retained_work = source.keyed(1).work
same = remount(source; __prefix__="/first")
other = remount(source; __prefix__="/p/A")
@test same.keyed(1).__parent__ === same
@test same.keyed(1).work === retained_work
@test other.keyed(1).__parent__ === other
@test other.keyed(1).arg == "/p/A/openapi/1"
@test other.keyed(1).work[] == "/p/A/openapi/1"
@test REC_CALLS["child:/first/openapi/1"] == 1
@test REC_CALLS["child:/p/A/openapi/1"] == 1
end

@testitem "nested external children are constructed per view at every remount level" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot(; __prefix__="/first")
source.constant.grand.work
source.through_property.grand.work
for prefix in ("/first", "/p/A")
    v = remount(source; __prefix__=prefix)
    @test v.constant.grand.__parent__ === v.constant
    @test v.constant.grand.work[] == "constant/grand"
    @test v.through_property.grand.label == prefix * "/openapi/grand"
    @test v.through_property.grand.work[] == prefix * "/openapi/grand"
end
@test REC_CALLS["grand:constant/grand"] == 1
@test REC_CALLS["grand:/first/openapi/grand"] == 1
@test REC_CALLS["grand:/p/A/openapi/grand"] == 1
end

@testitem "a first external child read through a view shares work with the retained root" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot(; __prefix__="/first")
views = [remount(source; __prefix__="/$i", __req__=i) for i in 1:3]
children = [v.mounted("foo") for v in views]
values = [c.result("stage") for c in children]
@test all(x -> x === first(values), values)
@test REC_CALLS["foo:stage"] == 1
@test source.mounted("foo").result("stage") === first(values)
@test source.mounted("foo").__parent__ === source
@test children[1] !== children[2]
for (i, v) in enumerate(views)
    @test v.mounted("foo") === children[i]
    @test children[i].__parent__ === v
    @test children[i].__req__ == i
    @test children[i].__prefix__ == "/$i/foo"
    @test v.constant.__status__.parent === v.__status__
    @test v.constant.grand.__parent__ === v.constant
    @test v.constant.work[] == "constant"
    @test v.constant.grand.work[] == "constant/grand"
end
@test REC_CALLS["child:constant"] == REC_CALLS["grand:constant/grand"] == 1
@test source.constant.__status__.parent === source.__status__

a, b = views
bar = a.mounted("bar").work
@test bar[] == "bar"
@test b.mounted("bar").work === bar
@test a.mounted("foo"; suffix="!").work === b.mounted("foo"; suffix="!").work
@test a.mounted("foo"; suffix="!").work[] == "foo!"
@test remount(ExtRoot()).mounted("bar").work !== bar
invalidate!(source.mounted, "foo")
later = remount(source)
@test later.mounted("foo").result("stage") !== first(values)
@test later.mounted("bar").work === bar
@test REC_CALLS["foo:stage"] == 2
end

@testitem "overlapping first reads join one external child's running computation" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot()
started, release = Channel{Nothing}(Inf), Base.Event()
poll(view) = fetchindex((value, _) -> value, view.mounted("foo").slow, started, release)
first = poll(remount(source; __req__=1))
second = try
    @test first isa Pending
    @test timedwait(() -> isready(started), 20) === :ok
    poll(remount(source; __req__=2))
finally
    notify(release)
end
@test second isa Pending
@test fetch(first) === fetch(second)
@test REC_CALLS["slow"] == 1
end

@testitem "a view does not prime request-dependent, opaque or fresh external children" setup=[RemountExternalFixtures] begin
using DynamicObjects

source = ExtRoot(; __prefix__="/retained")
for prefix in ("/a", "/b")
    v = remount(source; __prefix__=prefix)
    @test v.direct.arg == prefix
    @test v.through_property.arg == prefix * "/openapi"
    @test v.through_self.arg == prefix * "/self"
    @test v.keyed(1).arg == prefix * "/openapi/1"
    @test v.defaulted("x").arg == prefix * "/openapi/x"
    @test v.uncached("foo") !== v.uncached("foo")
    @test fresh(v.mounted, "foo") !== fresh(v.mounted, "foo")
end
for name in (:direct, :through_property, :through_self)
    @test materialization_state(source, name) === :unmaterialized
end
for ip in (source.keyed, source.defaulted, source.uncached, source.mounted)
    @test isempty(entries(ip))
end
end

@testitem "an external child passed another parent stays the view's own" setup=[RemountExternalFixtures] begin
using DynamicObjects

rec_reset!()
source = ExtRoot(; __prefix__="/first")
retained_work = source.elsewhere.work
v = remount(source; __prefix__="/first")
@test v.elsewhere.__parent__ === REC_ELSEWHERE
@test v.elsewhere.work !== retained_work
end
