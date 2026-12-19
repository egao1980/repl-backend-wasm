# repl-backend-wasm

A [`repl-protocol`](https://github.com/egao1980/repl-protocol) backend whose session is one live WebAssembly instance in [`wasm-backend-lisp`](https://github.com/egao1980/wasm-backend-lisp), in this Lisp (no helper process). Input is annotated WAT: module fields add or redefine, bare instructions run and print their values, comments are kept.

Alpha. Brief: [cl-stack `docs/capabilities/wasm.md`, slice 7](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/wasm.md). Epic: [cl-stack#946](https://github.com/egao1980/cl-stack/issues/946).

```lisp
(asdf:load-system "repl-backend-wasm")
(defvar *w* (stack-repl:repl-spawn (repl-backend-wasm:make-wasm-backend)))

(stack-repl:repl-eval *w* ";; mean of two numbers
(func $avg (param $sum i32) (param $n i32) (result i32)
  (i32.div_s (local.get $sum) (local.get $n)))")       ; ("added func 0 $avg")
(stack-repl:repl-eval *w* "(call $avg (i32.const 10) (i32.const 2))")   ; ("(i32.const 5)")
(stack-repl:repl-eval *w* "(call $avg (i32.const 10) (i32.const 0))")   ; a debugger-state
(stack-repl:repl-backtrace *w*)          ; func 0 $avg, i32.div_s (body 2) / func 1 $repl:i32, call (body 2)
(stack-repl:repl-eval *w* "(func $avg (param $sum i32) (param $n i32) (result i32)
  (if (result i32) (i32.eqz (local.get $n)) (then (i32.const 0))
    (else (i32.div_s (local.get $sum) (local.get $n)))))")   ; ("redefined func 0 $avg")
(stack-repl:repl-restart-frame *w* 0)                        ; ("(i32.const 0)")
```

## Input

| Input | What happens |
|-------|--------------|
| Module fields | `redefine-fields` on the live instance: a known `$name` is redefined (same type), the rest added. Values: `"added func 1 $add"`, `"redefined func 0 $avg"`. |
| `(module …)` | A new instance of that module replaces the session's. |
| Instructions | Run as the body of `$repl` / `$repl:<results>` (`$repl:i32`), a function `[] → [results]` kept in the module. Values printed as WAT: `"(i32.const 42)"`. |
| `;;@step` first | The run stops before its first instruction. |

Read, validation and refusal errors (imports, starts, a type change, instructions that need operands) are aborted results, no debugger level.

## Backend

`(make-wasm-backend &key module imports fuel max-depth)`: MODULE the first module (WAT text, a `wasm-module`, or a `.wasm` file or its octets; the only place for imports and a start), IMPORTS as `instantiate`'s (host functions; what they print is the eval's output), FUEL and MAX-DEPTH bound every call. `connection-instance`, `connection-engine`. `repl-connect` is not supported.

## Capabilities

`:eval :output :interrupt :compile-string :compiler-notes :redefine-function :patch-live-frame :break-on-error :backtrace :frame-locals :eval-in-frame :step :restart-arguments :restart-frame :return-from-frame :describe :documentation :arglist :completions :apropos :macroexpand`.

Stops are the engine's (traps, host errors, interrupt, steps): restarts `RETRY-INSTRUCTION`, `USE-VALUE`, `RESTART-FRAME`, `RETURN-FROM-FRAME`, `CONTINUE`, `STEP-*`, then `ABORT`. Restart arguments are WAT instructions run in frame 0.

Not claimed: contexts, load / compile-file, frame source, inspector, xref, trace, threads, channels.

## Save

`(save-session conn destination)`: the live instance as a standard `.wasm` (wasm-protocol's `snapshot-instance`): globals at their values, memory as data segments, tables as element segments, `$names` and comments kept. DESTINATION a pathname (returned), a binary stream, or NIL for the octets. The `$repl…` functions stay in it. A pending stop or a running call signals `wasm-call-running`. Load it back with `(make-wasm-backend :module #p"session.wasm" :imports …)`, the same imports. repl-protocol has no capability keyword for this; `connection-info` features list `"snapshot"`.

## Tests

`cl-repo test` runs `repl-backend-wasm/tests`: input rules, values, stops and every restart, stepping, interrupt, timeout, look-ups, and `repl-protocol/conformance:run-capability-conformance` with WAT phrases.
