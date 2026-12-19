# repl-backend-wasm

A [`repl-protocol`](https://github.com/egao1980/repl-protocol) backend whose session is one live WebAssembly instance in [`wasm-backend-lisp`](https://github.com/egao1980/wasm-backend-lisp). Input is annotated WAT: module fields add or redefine, bare instructions run and print their values.

Alpha. Brief: [cl-stack `docs/capabilities/wasm.md`](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/wasm.md). Epic: [cl-stack#946](https://github.com/egao1980/cl-stack/issues/946).
