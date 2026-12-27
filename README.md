# repl-backend-wasm

A WebAssembly REPL for Common Lisp. You type annotated WAT (WebAssembly's text format, comments included) into one live module: a definition adds a function or redefines it, bare instructions run and print their values. When a call fails, the session stops in a debugger with the stack still there, as a Lisp REPL would.

It is a backend for [repl-protocol](https://github.com/egao1980/repl-protocol), the interface cl-stack tools use to drive a REPL. So anything that drives a Lisp image through repl-protocol can drive a WebAssembly session the same way. The session runs in your Lisp image on the [wasm-backend-lisp](https://github.com/egao1980/wasm-backend-lisp) interpreter, with no helper process.

## Why it exists

I want an LLM to work in a live session that keeps its state, recovers from errors without losing it, and can be saved as one portable file. A Lisp image does that. WebAssembly is a small, well-specified language that any runtime can load later, so a session can also be saved as a standard `.wasm` file.

There are three pieces:

| Repo | What it is |
|------|------------|
| [wasm-protocol](https://github.com/egao1980/wasm-protocol) | Modules as Lisp data: WAT and `.wasm` in and out, validation, the engine and debugger interface. |
| [wasm-backend-lisp](https://github.com/egao1980/wasm-backend-lisp) | The interpreter. It keeps the call stack as plain data, so a trap stops in a live debugger and functions can be redefined mid-call. |
| **repl-backend-wasm** (this one) | The REPL. |

The goal behind all three is [cl-stack-micro](https://github.com/egao1980/cl-stack-micro#wat-mode), an LLM harness. In its WAT mode the model's whole reply is WAT, run through this backend.

## Status

Alpha. Most of the code is written by AI agents (Claude) under my direction, and I review and steer.

It runs what the interpreter runs: WebAssembly 2.0 core, and from 3.0 multiple memories, 64-bit memories and tables, tail calls, typed function references, exceptions, SIMD and, since wasm-backend-lisp 0.9.0, garbage collection (structs, arrays, `i31`).

## Install

Published to the cl-stack registry. Name it in your system's `:depends-on` and run `cl-repo sync` in the project; `cl-repo install repl-backend-wasm` pulls it outside a project. It brings repl-protocol, wasm-protocol and wasm-backend-lisp with it.

```lisp
(asdf:load-system "repl-backend-wasm")
```

repl-protocol's package nickname is `stack-repl`.

## A first example

Start a session. With no arguments it begins from an empty module.

```lisp
(defvar *w* (stack-repl:repl-spawn (repl-backend-wasm:make-wasm-backend)))
```

A definition is added to the live module. The comment before it is kept as its documentation.

```lisp
(stack-repl:repl-eval *w* ";; mean of two numbers
(func $avg (param $sum i32) (param $n i32) (result i32)
  (i32.div_s (local.get $sum) (local.get $n)))")
;; => #<REPL-PROTOCOL:EVAL-RESULT added func 0 $avg>
```

Bare instructions run, and their values print as WAT:

```lisp
(stack-repl:repl-eval *w* "(call $avg (i32.const 10) (i32.const 2))")
;; => #<REPL-PROTOCOL:EVAL-RESULT (i32.const 5)>
```

`eval-result-values` gives the printed values as a list of strings: `("(i32.const 5)")`.

## What values look like

Every value prints on one line. When wasm can build it again, it prints as the WAT that does, so you can paste it back. These come from a session whose module has `$point`, `$line` and `$node` struct types, a tag `$oops` and a host import `$host`:

```lisp
(v128.const i8x16 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 2)
;; => "(v128.const i32x4 0x1 0x0 0x0 0x2000000)"
(struct.new $line (struct.new $point (i32.const 1) (i32.const 2)) (struct.new $point (i32.const 3) (i32.const 4)))
;; => "(struct.new $line (struct.new $point (i32.const 1) (i32.const 2)) (struct.new $point (i32.const 3) (i32.const 4)))"
```

A value with no such form (a cycle, an object shared twice, an exception, a host object) prints as a `;;` comment that says what it is. Pasted back, it runs nothing:

```lisp
(call $cycle)   ;; => ";; (ref $node) struct (i32.const 1) <struct $node>"
(call $catch)   ;; => ";; exn $oops (i32.const 7)"
(call $host)    ;; => ";; (ref extern) host (:HOST)"
```

To keep such a value, store it in wasm: `(global.set $keep (call $cycle))`, then use `(global.get $keep)` later.

## Fix a failing call

Dividing by zero is a trap, WebAssembly's runtime error. The session does not throw it away: `repl-eval` returns a debugger state, with the stack still live.

```lisp
(stack-repl:repl-eval *w* "(call $avg (i32.const 10) (i32.const 0))")
;; => #<REPL-PROTOCOL:DEBUGGER-STATE level 1 …: integer divide by zero: func 0 $avg, i32.div_s (body 2)>
```

Look around. Frame 0 is the innermost; the bare instructions you typed run in a function called `$repl:i32` (`$repl:` plus the result types).

```lisp
(mapcar #'stack-repl:frame-info-description (stack-repl:repl-backtrace *w*))
;; => ("func 0 $avg, i32.div_s (body 2)" "func 1 $repl:i32, call (body 2)")

(mapcar (lambda (l) (list (stack-repl:frame-local-name l) (stack-repl:frame-local-value l)))
        (stack-repl:repl-frame-locals *w* 0))
;; => (("$sum" "(i32.const 10)") ("$n" "(i32.const 0)"))

(stack-repl:repl-eval-in-frame *w* 0 "(local.get $sum)")
;; => "(i32.const 10)"
```

Now redefine `$avg` while the call is stopped, and restart its frame. It runs again with the new body:

```lisp
(stack-repl:repl-eval *w* "(func $avg (param $sum i32) (param $n i32) (result i32)
  (if (result i32) (i32.eqz (local.get $n))
    (then (i32.const 0))
    (else (i32.div_s (local.get $sum) (local.get $n)))))")
;; => #<REPL-PROTOCOL:EVAL-RESULT redefined func 0 $avg>

(stack-repl:repl-restart-frame *w* 0)
;; => #<REPL-PROTOCOL:EVAL-RESULT (i32.const 0)>
```

## Restarts take WAT

A restart is a named way to carry on from a stop. Here a load past the end of memory stops, and the `USE-VALUE` restart (index 1) makes the load return 7. Its argument is WAT, run in frame 0:

```lisp
(stack-repl:repl-eval *w* "(memory 1)")
;; => #<REPL-PROTOCOL:EVAL-RESULT added memory 0>

(stack-repl:repl-eval *w* "(i32.load (i32.const 70000))")
;; => #<REPL-PROTOCOL:DEBUGGER-STATE level 1 …: out of bounds memory access: func 1 $repl:i32, i32.load (body 1)>

(mapcar #'stack-repl:restart-info-name
        (stack-repl:debugger-state-restarts (stack-repl:repl-debugger-state *w*)))
;; => ("RETRY-INSTRUCTION" "USE-VALUE" "RESTART-FRAME" "RETURN-FROM-FRAME" "ABORT")

(stack-repl:repl-invoke-restart *w* 1 :arguments '("(i32.const 7)"))
;; => #<REPL-PROTOCOL:EVAL-RESULT (i32.const 7)>
```

## Step through a call

Start the input with `;;@step` and it stops before its first instruction. `repl-step` goes on with `:mode` `:next`, `:into` (the default) or `:out`:

```lisp
(stack-repl:repl-eval *w* ";;@step
(call $avg (i32.const 9) (i32.const 3))")
;; => #<REPL-PROTOCOL:DEBUGGER-STATE …: stepped: func 1 $repl:i32, i32.const (body 0)>

(stack-repl:repl-step *w* 0 :mode :next)   ; … i32.const (body 1)
(stack-repl:repl-step *w* 0 :mode :next)   ; … call (body 2)
(stack-repl:repl-step *w* 0 :mode :into)   ; … func 0 $avg, local.get (body 0)
(stack-repl:repl-step *w* 0 :mode :out)
;; => #<REPL-PROTOCOL:EVAL-RESULT (i32.const 3)>
```

## Save the session as `.wasm`

`save-session` writes the live module with its current state (globals at their values, memory as data) as a standard `.wasm` file. Start a new session from it with `:module`:

```lisp
(stack-repl:repl-eval *w* "(global $calls (mut i32) (i32.const 0))")
;; => #<REPL-PROTOCOL:EVAL-RESULT added global 0 $calls>
(stack-repl:repl-eval *w* "(global.set $calls (i32.const 41))")

(repl-backend-wasm:save-session *w* #p"session.wasm")   ; => #P"session.wasm"

(defvar *w2* (stack-repl:repl-spawn (repl-backend-wasm:make-wasm-backend :module #p"session.wasm")))
(stack-repl:repl-eval *w2* "(i32.add (global.get $calls) (i32.const 1))")
;; => #<REPL-PROTOCOL:EVAL-RESULT (i32.const 42)>
(stack-repl:repl-eval *w2* "(call $avg (i32.const 9) (i32.const 3))")
;; => #<REPL-PROTOCOL:EVAL-RESULT (i32.const 3)>
```

`wasm-tools validate session.wasm` passes. The `$repl…` functions are in the file too.

`:module` also takes WAT text, a `wasm-module`, or WAT written as Lisp forms ([wasm-protocol](https://github.com/egao1980/wasm-protocol#write-wat-as-lisp-forms) 0.18.0), so Lisp values can go in with backquote: ``(make-wasm-backend :module `((module (func $k (result i32) (i32.const ,n)))))``.

## Imports and limits

The first module is the only place for imports. Host functions are Lisp functions (see [wasm-backend-lisp](https://github.com/egao1980/wasm-backend-lisp#call-lisp-from-webassembly)); what they print is the eval's output. What was printed before a stop is the stop's `debugger-state-output` (0.6.0) and goes to `repl-output`; the result after a restart has the rest. Fuel, a budget of instructions per call, keeps a runaway loop from hanging the session:

```lisp
(let* ((print-i32 (stack-wasm:make-host-function '((:i32) ())
                    (lambda (n) (format t "~d~%" n) (values))))
       (w (stack-repl:repl-spawn
           (repl-backend-wasm:make-wasm-backend
            :module "(module (import \"env\" \"print\" (func $print (param i32))))"
            :imports `(("env" . (("print" . ,print-i32))))
            :fuel 1000000))))
  (let ((r (stack-repl:repl-eval w "(call $print (i32.const 42)) (i32.const 1)")))
    (list (stack-repl:eval-result-output r)
          (stack-repl:eval-result-values r)
          (stack-repl:repl-eval w "(loop $forever (br $forever))"))))
;; => ("42
;; " ("(i32.const 1)")
;;     #<REPL-PROTOCOL:DEBUGGER-STATE level 1 …: fuel exhausted: func 2 $repl, br (body 0 0)>)
```

## Reference

The full contract is the brief, [cl-stack `docs/capabilities/wasm.md`](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/wasm.md) (the REPL backend section).

### What input does

| Input | What happens |
|-------|--------------|
| Module fields (`func`, `global`, `memory`, …) | Added to the live module. A field whose `$name` exists replaces it; the type must stay the same. |
| `(module …)` | A new instance of that module replaces the session's. |
| Instructions | Run as a function with no params, named `$repl` or `$repl:<results>`. Values print as WAT. |
| `;;@step` first | The run stops before its first instruction. |
| Comments | Kept, and attached to the next field; `repl-documentation` returns them. |

Input that does not read, validate or fit (a type change, a new import, instructions that need operands) comes back as an aborted result with the reason, without a debugger level.

### This package

| Function | What it does |
|----------|--------------|
| `make-wasm-backend &key module imports fuel max-depth` | The backend for `repl-spawn`. MODULE is WAT text, a `wasm-module`, or a `.wasm` file or its octets. |
| `save-session conn destination` | The live module as `.wasm`: a pathname, a binary stream, or NIL for the octets. |
| `connection-instance`, `connection-engine` | The live instance and its engine, for wasm-protocol calls. |

`repl-connect` is not supported: sessions live in this image.

### Capabilities

`:eval :output :interrupt :compile-string :compiler-notes :redefine-function :patch-live-frame :break-on-error :backtrace :frame-locals :eval-in-frame :step :restart-arguments :restart-frame :return-from-frame :describe :documentation :arglist :completions :apropos :macroexpand`

Not supported yet: contexts, loading files, frame source, the inspector, cross-references, tracing, threads, channels.

### Restarts at a stop

`RETRY-INSTRUCTION`, `USE-VALUE`, `RESTART-FRAME`, `RETURN-FROM-FRAME`, then `ABORT`; at a step also `CONTINUE` and the step restarts. Restart arguments are WAT instructions run in frame 0.

## Tests

```bash
cl-repo test
```

runs `repl-backend-wasm/tests`: input rules, values, every stop and restart, stepping, interrupts, timeouts, look-ups, saving, and repl-protocol's own conformance checks.

Demos: [cl-stack-demos `harness/wasm`](https://github.com/egao1980/cl-stack-demos/tree/main/harness/wasm) (section 10 is this REPL) and [`harness/micro`](https://github.com/egao1980/cl-stack-demos/tree/main/harness/micro) (an LLM working in it through cl-stack-micro).

## License

MIT
