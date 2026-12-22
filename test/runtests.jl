using SelectiveTests

# `--file`, `--name`, `--tag` and `--list` select items (see `run_test_items`);
# `--htmxo-test=<file>::<name>` is what HTMXObjects' `/tests` route passes.
run_test_items(; root=dirname(@__DIR__), item_flag="--htmxo-test", verbose=true)
