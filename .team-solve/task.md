---
system: repl-backend-wasm
test-system: repl-backend-wasm/tests
brief: /Users/nikolaimatiushev/Projects/cl-workspace/lane-cl-stack-wasm-repl/docs/capabilities/wasm.md
---

# repl-backend-wasm 0.1.0: the REPL backend (slice 7 of cl-stack#946)

Implement the section "Slice 7: the REPL backend (repl-backend-wasm)" of the brief, at the end of the file: a `repl-protocol` backend whose session is one live `wasm-backend-lisp` instance, input in annotated WAT. Issue: https://github.com/egao1980/cl-stack/issues/981.

- Package `repl-backend-wasm` exports are fixed in `src/package.lisp`: `wasm-backend`, `make-wasm-backend`, `wasm-connection`, `connection-instance`, `connection-engine`. Add source files under `src/` and list them in the `.asd`.
- Build on `repl-protocol:session-connection` (output, events, debugger stack, listener) as the other backends do (sibling checkouts `repl-backend-python`, `repl-backend-shell` in the workspace: read, never edit).
- Public interfaces only: `repl-protocol`, `wasm-protocol` (nick `stack-wasm`), `wasm-backend-lisp`, `concurrency-protocol` (nick `stack-concurrency`) exports, plus the wasm-protocol model classes' keyword initargs (e.g. `(make-instance 'stack-wasm:instruction :op :i32.const :args (list 42))` for printing a value with `write-wat`; trim its trailing newline). No `pkg::internal`, no `find-symbol`.
- Threads, locks, condition variables and waits through `concurrency-protocol`; no `sb-*`, no direct bordeaux-threads.
- The engine already provides every stop, restart, frame, step and interrupt (wasm-protocol slice 5, wasm-backend-lisp 0.2.0): map them, do not re-implement them.
- Lisp files only through lisp-mcp (`mcp__lisp-code__edit`); explore in one lisp-image session named after your step; disconnect it (kill) before you finish.
