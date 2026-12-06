# Elle MCP Server

[MCP](https://modelcontextprotocol.io/) server for Elle semantic analysis,
backed by an RDF knowledge graph (oxigraph) and program transformation tools.

## Requirements

- [Elle](https://github.com/elle-lisp/elle), built with `cargo build --release`
- Plugins: `elle-oxigraph`, and optionally `elle-syn`, from
  [elle-lisp/plugins](https://github.com/elle-lisp/plugins). Without `syn`
  the server holds no Rust graph, and `trace` refuses to run.

In an Elle checkout, `make mcp` builds both plugins.

## Usage

```sh
elle mcp-server.lisp                     # store in .elle-mcp/store
elle mcp-server.lisp -- /path/to/store   # store at /path/to/store
```

The server speaks JSON-RPC 2.0, one message per line, on stdin and stdout.
The store is an oxigraph directory. It survives a restart.

At startup the server loads every Elle primitive into the graph. It then
parses the Rust sources under `src/`, `plugins/*/src/`, `tests/`, `benches/`
and `patches/` in a background fiber, and sends
`notifications/model/populated` when that is done. It watches the working
directory, re-analyzes a `.lisp` file when it changes, and sends
`notifications/model/updated` with the functions whose signal changed.

One save can give several change events: a write truncates the file, then
fills it. So the server waits until a file has had no change for 250 ms,
and until no analysis of it is running, then analyzes it once. The
analysis sees the finished file, and a burst of changes sends one
`notifications/model/updated`.

### Shared daemon

Every stdio client starts its own server, and every server rebuilds the
knowledge graph at startup. To let several MCP clients share one process
and one graph, listen on a socket instead:

```sh
elle mcp-server.lisp --listen unix:///run/user/1000/elle-mcp.sock
elle mcp-server.lisp --listen tcp://127.0.0.1:7331
```

Each connection gets the same JSON-RPC line protocol as stdio, served in
its own fiber. A connection never sees another connection's answers, and
a client that closes does not stop the server. A stale unix socket path is
unlinked on start. `tcp://` has no authentication, so bind it to the
loopback address only.

Notifications go to every open connection. Each connection gets
`notifications/model/populated` once: when population ends, or at once
when it connects after that. Each connection open when a watched file
changes gets that change's `notifications/model/updated`. A notification
never splits a response line, because writes to one port go out one at
a time.

`--listen` and its value are removed from the argument list before the
store path is read. So `elle mcp-server.lisp --listen unix:///run/e.sock -- ./store`
also works.

## Tools

| Tool | Purpose |
|------|---------|
| `ping` | Health check |
| `sparql_query` | SPARQL SELECT / ASK / CONSTRUCT |
| `sparql_update` | SPARQL UPDATE (INSERT DATA, DELETE, etc.) |
| `load_rdf` | Load RDF data (turtle/ntriples/nquads/rdfxml) |
| `dump_rdf` | Serialize the store |
| `analyze_file` | Analyze an Elle file, load its triples, and sort its functions by signal |
| `portrait` | Portrait of a function, or of the module when no function is named |
| `signal_query` | Functions that match `silent`, `yields`, or a signal keyword such as `io` |
| `impact` | A function's signal, callers, callees, and the captures its source names |
| `verify_invariants` | Run the SPARQL ASK invariants of a file, `.elle-invariants.lisp` by default |
| `compile_rename` | Binding-aware rename |
| `compile_extract` | Extract a line range into a new function |
| `compile_parallelize` | Whether functions share no mutable capture |
| `trace` | An Elle function's calls, followed into the Rust that implements each primitive |
| `eval` | Evaluate a lambda in the server; the result stays behind a handle |
| `test_run` | Run a test target, and record the result for the commit |
| `test_status` | The recorded results for a commit |
| `test_history` | Recorded results, newest first |
| `test_gate` | Whether a commit has a passing `test` run on a clean worktree |
| `push_ready` | Push, after `test_gate` passes for HEAD |
| `push_wip` | Push without the gate |

An invariants file holds an array of structs, each with `:name`, `:query` (a
SPARQL ASK) and `:expect` (`true` or `false`).

### Test orchestration

`test_run` takes a `mode`:

- `smoke` and `test` run `make smoke` or `make test` on the release build:
  `ELLE=./target/release/elle ELLE_RIG=./target/release/elle-rig
  CARGO_PROFILE=--release`.
- `single` runs one file, named by `path`, with the binary named by `elle`.
  `elle` defaults to `./target/release/elle`. `jit` may be `off`
  (`--jit=off`), `eager` (`--jit=0`), or `adaptive` (the default policy).

`elle` and `jit` apply to `single` alone; a `smoke` or `test` run that names
either is refused. A failure is a line of stderr that holds `✗`.

The result is recorded in the store under the HEAD commit and the mode.
`test_status` answers `{"sha": …, "results": [{"mode": …, "passed": …,
"clean": …, "duration": …, "failed_count": …, "timestamp": …}]}`.

## Graph scripts

The scripts write the schema that the server writes. Elle's `std/rdf/elle`
and `std/rdf/rust` modules define it.

```sh
elle elle-graph.lisp [FILE...]    # N-Triples for analyzed Elle files
elle rust-graph.lisp [FILE...]    # N-Triples for Rust files (needs syn)
elle load-all.lisp [-- STORE]     # load primitives, Elle and Rust into STORE
elle demo-queries.lisp FILE.nt    # sample SPARQL queries over an N-Triples file
```

Without files, `elle-graph.lisp` reads `*.lisp` and every `.lisp` file under
`lib/`, `src/`, `tests/`, `demos/` and `tools/`. `rust-graph.lisp` reads the
Rust sources the server reads. `load-all.lisp` reads both sets into STORE,
`.elle-mcp/store` by default. A running server holds its store's lock, so
give `load-all.lisp` another store or stop the server first.

## Testing

`test-oxigraph-load.lisp` checks that the oxigraph plugin loads and
answers a query, so CI runs it first: a plugin fault fails it by name. Each
other test takes the elle binary as its one argument, `elle` on the PATH by
default:

```sh
elle test-oxigraph-load.lisp                    # the oxigraph plugin loads and answers
elle test-mcp.lisp ../target/release/elle       # protocol, graph tools, sockets, test records
elle test-semantic.lisp ../target/release/elle  # analysis and refactoring tools, over fixtures/
elle test-eval.lisp ../target/release/elle      # the eval tool
elle test-graph.lisp ../target/release/elle     # the graph scripts
```

Each test keeps its store and sockets in a fresh directory under the temp
root, and deletes it when it ends.
