---
system: repl-backend-wasm
test-system: repl-backend-wasm/tests
brief: ../lane-cl-stack-wasm-print/docs/capabilities/wasm.md
---

# repl-backend-wasm#6: printed values for WebAssembly 3.0 results

Implement the brief section "Printed values (repl-backend-wasm 0.3.0)" (in the brief named above, under "Slice 7"). The tests in `tests/values-test.lisp` are the contract; the other test files must stay green.

- Every value the backend prints (repl-eval results, repl-frame-locals, repl-eval-in-frame) goes through one printer.
- A value with a constant form: `stack-wasm:value-constant` (wasm-protocol 0.16.0) gives the instructions; `stack-wasm:write-wat` with `:module` (the session module) prints them folded; join the lines into one line (lines trimmed, joined by one space, no space before `)`).
- A value with no constant form: the `;; ` comment forms of the brief, exactly.
- Types (repl-arglist, "instructions take operands: [...]", the comment forms) print with `stack-wasm:write-wat` of the type (wasm-protocol 0.16.0, wasm-protocol#29). Drop the backend's private type printer (`type-text`, `heap-text` in `src/values.lisp`) and the private function-index lookup that `value-constant` now covers. A type index without a name in a type from the validator is shown by the session module's `$name` for that index when it has one.
- `.asd`: version 0.3.0; depends on `wasm-protocol` 0.16.0 and `wasm-backend-lisp` 0.9.0.
- Public interface only: no `stack-wasm::` internals, no `find-symbol`. Lisp files are edited only with the lisp-mcp tools (`mcp__lisp-code__edit`), never Edit/Write/sed. Explore and test in one lisp-image session named after this run (pass `connection` on every lisp-image call; the server is shared), disconnect it when done. One Lisp process at a time.
- README: keep its outline and plain style; update the Status line (GC runs since wasm-backend-lisp 0.9.0) and add a short "What values look like" example with real output from a session.
