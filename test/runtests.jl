using TestItemRunner
using SelectiveTests: item_key, parse_item_keys, ExactSelection, validate_selection

# Selective @testitem runner. Filters are passed as CLI args (also used by the
# `/tests` web route via HTMXObjects' `TestRoutes(project=...)`):
#   --htmxo-test=<file>::<name>   run one exact item
#   --name=<name>                 run items whose name matches
#   --tag=<tag>                   run items carrying a tag
#   --file=<relpath>              run items in a file
#   --list                        list matching items, run none
# No filter args → run the whole suite.
const _HTMXO_NAME_PREFIX = "--name="
const _HTMXO_TAG_PREFIX = "--tag="
const _HTMXO_FILE_PREFIX = "--file="
const _HTMXO_REQUESTED_TESTS = parse_item_keys(ARGS; flag="--htmxo-test")
const _HTMXO_REQUESTED_NAMES = Set(
    arg[length(_HTMXO_NAME_PREFIX) + 1:end]
    for arg in ARGS if startswith(arg, _HTMXO_NAME_PREFIX)
)
const _HTMXO_REQUESTED_TAGS = Set(Symbol(
    arg[length(_HTMXO_TAG_PREFIX) + 1:end]
) for arg in ARGS if startswith(arg, _HTMXO_TAG_PREFIX))
const _HTMXO_REQUESTED_FILES = Set(replace(
    arg[length(_HTMXO_FILE_PREFIX) + 1:end], '\\' => '/'
) for arg in ARGS if startswith(arg, _HTMXO_FILE_PREFIX))
const _HTMXO_LIST_ONLY = "--list" in ARGS
const _HTMXO_PROJECT_ROOT = normpath(joinpath(@__DIR__, ".."))
const _HTMXO_AVAILABLE_NAMES = Set{String}()
const _HTMXO_AVAILABLE_TAGS = Set{Symbol}()
const _HTMXO_AVAILABLE_FILES = Set{String}()

function _htmxo_test_filter(item)
    file = first(split(item_key(item; root=_HTMXO_PROJECT_ROOT), "::"; limit=2))
    push!(_HTMXO_AVAILABLE_NAMES, item.name)
    push!(_HTMXO_AVAILABLE_FILES, file)
    union!(_HTMXO_AVAILABLE_TAGS, item.tags)

    (isempty(_HTMXO_REQUESTED_NAMES) || item.name in _HTMXO_REQUESTED_NAMES) &&
        (isempty(_HTMXO_REQUESTED_TAGS) || !isdisjoint(_HTMXO_REQUESTED_TAGS, item.tags)) &&
        (isempty(_HTMXO_REQUESTED_FILES) || file in _HTMXO_REQUESTED_FILES)
end

const _HTMXO_SELECTION = ExactSelection(_HTMXO_REQUESTED_TESTS;
    root=_HTMXO_PROJECT_ROOT, filter=_htmxo_test_filter)
const _HTMXO_RUN_FILTER = _HTMXO_LIST_ONLY ?
    item -> (_HTMXO_SELECTION(item); false) : _HTMXO_SELECTION

@run_package_tests filter=_HTMXO_RUN_FILTER verbose=true

function _htmxo_require_known(label, requested, available)
    missing = setdiff(requested, available)
    isempty(missing) || error("Unknown $label selection(s): " * join(sort!(string.(collect(missing))), ", "))
end

_htmxo_require_known("name", _HTMXO_REQUESTED_NAMES, _HTMXO_AVAILABLE_NAMES)
_htmxo_require_known("tag", _HTMXO_REQUESTED_TAGS, _HTMXO_AVAILABLE_TAGS)
_htmxo_require_known("file", _HTMXO_REQUESTED_FILES, _HTMXO_AVAILABLE_FILES)
validate_selection(_HTMXO_SELECTION;
    require_selected=(!isempty(_HTMXO_REQUESTED_TESTS) || !isempty(_HTMXO_REQUESTED_NAMES) ||
        !isempty(_HTMXO_REQUESTED_TAGS) || !isempty(_HTMXO_REQUESTED_FILES)))

if _HTMXO_LIST_ONLY
    for key in sort!(collect(_HTMXO_SELECTION.selected))
        println(key)
    end
end
