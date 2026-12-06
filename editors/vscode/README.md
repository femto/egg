# Egg for VS Code

Language support for the [Egg programming language](https://femto.github.io/egg-lang/) (`.egg` files) — a systems language where a function's power is in its signature, and memory is safe without a GC or lifetime annotations.

- Keywords, types, `@builtins`, numbers (`1_000`, `0x1F`), strings
- `fn name` definitions and calls, capitalized user types
- `use cap.io` capability declarations
- `//` comments, with `expect:` / `panic:` / `error:` test directives
- Bracket matching, auto-closing, `//` toggle comment, brace indentation
- Go to definition (F12 / Cmd-click) on functions, types, constants, locals
  and parameters, into imported files, std and packages (`json.parse` opens
  the package's source)
- Hover shows a function's signature or a variable's type
- Outline and Cmd-Shift-O list the file's functions
- Errors as you type, with the same codes as `eggc check`
- Breakpoints in `.egg` files, for debugging with lldb or gdb

## Install

From the VS Code Marketplace (search *Egg Language*):

    code --install-extension femto.egg-lang

Or from the packaged file in a local checkout:

    code --install-extension egg-lang-0.0.7.vsix

Build it from source with `npm install && npx @vscode/vsce package
--no-dependencies` in this folder.

## Language server

Everything except highlighting and breakpoints comes from `eggc lsp`
([install Egg](https://femto.github.io/egg-lang/)), which
uses the real lexer, parser and checker. The extension starts it from, in
order: the `egg.serverPath` setting; in an open egg checkout, a native
`build/bin/eggc` (built with Spinel) if it is newer than the compiler
sources, else `bin/eggc`; `eggc` on PATH. A native eggc runs directly. The
Ruby script needs Ruby 3.0+: the extension uses the
`egg.rubyPath` setting, else the first Ruby 3+ on PATH or in the usual
rbenv, mise, asdf, rvm and Homebrew locations. (VS Code started from the
Dock may not see your shell's PATH and would otherwise find macOS's Ruby
2.6.)

v0 programs are one file, so lookups stay within the current file. While
a file has a syntax error, navigation uses its last version that parsed.

## Debugging

`eggc build -g` emits `#line` directives and compiles with `-g` (and `-O0`), so a
native debugger stops on `.egg` lines. This extension only lets you set
breakpoints; the debugging itself goes through a C debugger extension:
CodeLLDB (`vadimcn.vscode-lldb`) or C/C++ (`ms-vscode.cpptools`, for gdb).

The [egg repository](https://github.com/femto/egg) ships `.vscode/launch.json` and `.vscode/tasks.json`:
open a `.egg` file, set a breakpoint, press F5. Variables show under their
C names (`v_n` for `n`).

## Links

- [Egg website & install](https://femto.github.io/egg-lang/)
- [Learn Egg](https://femto.github.io/egg-lang/learn/)
- [Language spec](https://femto.github.io/egg-lang/spec/)
- [GitHub repository](https://github.com/femto/egg)
- [Report an issue](https://github.com/femto/egg/issues)
