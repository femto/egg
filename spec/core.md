# Egg core language specification (v2)

This is the complete definition of the v2 core: the v1 language plus
integer types of every width (section 7), modules (section 16), the `io`,
`args`, `fs`, `net`, `thread` and `alloc` capabilities (section 17), raw pointers behind `allow unsafe`
(section 18), function values (section 19), `extern fn` (section 20), and
owned buffers with `defer` (section 21).
It is written to be loaded into a model's context in one piece, together
with `grammar.ebnf` (syntax) and `diagnostics.md` (error codes).
`eggc spec` prints all three.

Every ```egg block in this file is compiled and run by `test/run.rb`, so the
examples cannot drift from the compiler. A block's `// expect:` lines are its
required output; `// error: CODE` means it must fail with that code;
`// fails: Name` means `main` must return `error.Name`.

## 1. Programs

A program is a root file plus the files it imports (section 16). A file
holds, in any order, functions, type declarations (`const Name = struct /
enum / union(enum) { ... }`), type aliases (`const Name = T`), imports (`const m = @import("m.egg")`) and
`uses` lines naming the capabilities it needs (section 17). Every function
can call every other function of its file, including itself.

The root file must have a function `main` returning `void`, `i64` or
`!void`, whose parameters are only capability values, each type at most
once: `fn main()`, `fn main(io: Io)`, `fn main(io: Io, a: Allocator)`
(E109). The runtime creates them; they are the only source of
capabilities. When `main` returns `i64`, the value becomes the process exit
status (the operating system keeps only the low bits, usually 8). When it
returns an error, the program prints `error: Name` to standard error and
exits with status 1.

Most examples below print, so they start with `uses io` and take
`io: Io`.

```egg
// expect: 3
uses io

fn main(io: Io) void {
    io.print(add(1, 2))   // add is declared below; order does not matter
}

fn add(a: i64, b: i64) i64 {
    return a + b
}
```

## 2. Lexical structure

- Source is UTF-8. Identifiers are ASCII: `[A-Za-z_][A-Za-z0-9_]*`.
- Keywords: `fn return if else while for break continue switch var const
  true false and or struct enum union distinct try catch orelse error inout sink comptime uses
  allow extern link owned null defer errdefer inline`. After a `.`, a
  keyword is a name like any other (`.struct`, an arm of a switch on
  `@typeInfo(T)`, section 14).
- Integer literals are decimal digits, optionally separated by `_`
  (`1_000_000`), at most 18446744073709551615; `0x` starts a hex one
  (`0xff`, `0xffff_0000`) and `0b` a binary one (`0b1010`). A literal's type comes from
  context (section 7); it must fit that type (E003). `-5` is unary minus
  applied to `5`, but checked as one literal, so `-128` fits `i8`.
- String literals are `"..."` on one line, with escapes `\n \r \t \\ \" \0`,
  `\xNN` (any byte, two hex digits) and `\u{N}` (a Unicode code point,
  1 to 6 hex digits, written as its UTF-8 bytes). A str is bytes, so
  `"\xff\xfe"` need not be UTF-8; `"caf\u{e9}"` is the same 5 bytes as
  `"café"`. A surrogate (`\u{d800}`) or a code point above `10ffff` is E001.
- Character literals are one byte in single quotes, `'a'`, with escapes
  `\n \r \t \\ \' \" \0` and `\xNN` (two hex digits). One is an integer
  literal, `'a'` is `97`, so its type comes from the context like any
  other: `s[i] == 'a'` compares a byte, and `const c: u8 = 'z'` is a u8.
  A character of several UTF-8 bytes (`'é'`), `''`, `'ab'` and `'\u{e9}'`
  (use a string for a code point) are E001.

```egg
// expect: 5 true
// expect: 4 240 128
// expect: 3 255 65
uses io

fn main(io: Io) void {
    const s = "caf\u{e9}"
    io.print(@len(s), " ", s == "café")
    const smile = "\u{1f600}"
    io.print(@len(smile), " ", smile[0], " ", smile[3])
    const raw = "\xff\xfe\x41"         // not UTF-8
    io.print(@len(raw), " ", raw[0], " ", raw[2])
}
```
- `//` starts a comment that runs to the end of the line.
- **Newlines end statements.** A newline may also appear after a binary
  operator, after `(` `[` `{` or `,`, before `)` `]` `}`, and before `else`.
  Anywhere else inside an expression, a newline is a syntax error (E002).
- A capitalised type name followed by `{` is a type literal: a struct
  literal (`Point{ .x = 1 }`) or a union literal (`Shape{ .circle = 2 }`).
  This is why type names start with a capital letter: `if (ok) {` stays a
  block.

```egg
// expect: 6
// expect: 3
uses io

fn Pair(comptime T: type) type {
    return struct {
        a: T
        b: T
    }
}

fn sum(p: Pair(
    i64
)) i64 {
    return p.a + p.b
}

fn main(io: Io) void {
    const total = 1 +
                  2 +
                  3
    io.print(total)
    io.print(sum(
        Pair(i64){ .a = 1, .b = 2 }
    ))
}
```

## 3. Types

| Type | Values | Notes |
| --- | --- | --- |
| `i8` `i16` `i32` `i64` | signed integers of 8 to 64 bits | section 7 |
| `u8` `u16` `u32` `u64` | unsigned integers of 8 to 64 bits | section 7 |
| `usize` | unsigned, the size of a pointer | section 7 |
| `f32` `f64` | IEEE 754 floating point, 32 and 64 bits | section 7 |
| `bool` | `true`, `false` | |
| `str` | immutable byte strings | section 8 |
| `void` | none | only as a function result (E108 elsewhere) |
| `noreturn` | none: an expression of this type never gives a value | `@panic`, and a function result; fits wherever any type is wanted (section 5) |
| struct `Name` | records of named fields | section 9 |
| enum `Name` | one of a fixed set of names | section 10 |
| `union(enum)` `Name` | one member, maybe with a payload | section 10 |
| `[N]T` | N values of type T, N >= 1 | value type; section 11 |
| `[]T` | a view of consecutive T, read-only unless `inout` | parameters, local slices and function results; section 11 |
| `!T` | a T or an error | section 13 |
| `anyerror` | an error: `error.Name` | compared with `==`, switched on, named with `@errorName`; section 13 |
| `?T` | a T or `null` | section 13 |
| `*T` | the address of a T, or `null` | using one needs `allow unsafe`; section 18 |
| `fn(T, U) R` | a function | section 19 |
| `type` | a type, at compile time only | `comptime` parameters; section 14 |
| `Io` | the io capability | received by `main`, passed down; section 17 |
| `Allocator` | the alloc capability | received by `main`, passed down; section 17 |
| `Fs` | the fs capability | received by `main`, passed down; section 17 |
| `Net` | the net capability | received by `main`, passed down; section 17 |
| `Threads` | the thread capability | received by `main`, passed down; section 17 |
| `Args` | the args capability | received by `main`, passed down; section 17 |
| `Buf(T)` | an owned heap buffer of T | moved, not copied; section 21 |
| `MultiArrayList(T)` | an owned list of the struct T, one column per field | moved, not copied; section 21 |

Every type that has runtime values, except slices and buffers, is a **value type**:
assignment, passing and returning copy the value (`void` and `type` have
no runtime values). There are **no implicit conversions**. Every
operator and every assignment, argument and return requires exactly the
expected type (E103), with these exceptions: a `T` fits where `!T` or
`?T` is expected, `error.X` fits any `!T`, and `null` any `?T`. Integers are not booleans: `if (1)`
is an error.

```egg
// error: E103
uses io

fn main(io: Io) void {
    if (1) { io.print(1) }
}
```

## 4. Declarations and names

```
const name = expr          // immutable; type inferred
const name: T = expr       // immutable; type checked against T
var name = expr            // mutable
var name: T = expr
```

Rules, all checked at compile time:

1. **Every name is declared before use** within its block (E101). Functions
   and types are the exception: they are visible everywhere in their file,
   and in other files through an import (section 16).
2. **A local lives until the end of the block that declares it.**
3. **No shadowing.** A local or parameter may not reuse the name of any
   visible local, parameter, function, type or import (E106).
4. **`const` and parameters cannot be assigned** (E105), nor can their
   fields or elements. Copy a parameter into a `var` to change it, or make
   it `inout` (section 12).
5. **Every local must be read at least once** (E110). Assigning to it, or to
   one of its fields, does not count as reading it.
6. **Every `var` must be changed at least once after its declaration**
   (E111): assigned, have a field or element assigned, or be passed as
   `inout`. If it never changes, it must be `const`.

Rules 5 and 6 follow Zig: an unused or never-changed variable is a sign the
code does not say what it means, so it is rejected rather than tolerated.

```egg
// error: E111
uses io

fn main(io: Io) void {
    var x = 1          // never changed: must be const
    io.print(x)
}
```

```egg
// error: E106
uses io

fn main(io: Io) void {
    const x = 1
    if (x > 0) {
        const x = 2    // shadows the outer x
        io.print(x)
    }
}
```

### Type aliases

`const Name = T` at the top level of a file gives the type `T` a second
name. `T` is any type, and it means what it means where the alias is
written, wherever the alias is used. Aliases are visible everywhere in
their file and through an import, like types.

```egg
// expect: 3 2
// expect: 7
uses io, alloc

const Bytes = Buf(u8)
const Id = i64
const Op = fn(i64, i64) i64
const Dot = Point              // may come before what it names
const Point = struct {
    x: i64
    y: i64

    fn sum(self: Point) i64 {
        return self.x + self.y
    }
}

fn add(x: i64, y: i64) i64 {
    return x + y
}

fn main(io: Io, a: Allocator) void {
    var b: Bytes = .empty
    defer a.free(b)
    a.push(&b, 1)
    a.push(&b, 2)
    const f: Op = add
    const n: Id = f(1, 2)
    io.print(n, " ", @len(b))
    io.print(Dot{ .x = 3, .y = 4 }.sum())
}
```

An alias is the same type, not a new one: a value of `Id` is an `i64`, they
mix without `@as`, and messages name the type itself. Everything about the
type carries over, so an alias of an owned struct can no more build one
than any other file can (E142).

A literal may use an alias of a struct or union (`Dot{ .x = 1, .y = 2 }`),
but an array literal is always written `[N]T{ ... }` or `[_]T{ ... }`: an
alias cannot stand for that prefix. An alias cannot take
type parameters: use a type function (section 14). Aliases that go round in
a circle are E119; a struct may reach itself through one
(`const Kids = Buf(Node)`, with `kids: Kids` in `Node`).

```egg
// error: E119
const A = B
const B = A

fn main() i64 {
    return 0
}
```

### Distinct types

`const Name = distinct T` makes a new type from a number type, `bool` or
`str` (or another distinct type, which is made from one of those): it has
T's values and T's operations, but it is not T, and it does not mix with T
or with any other type. Ids, flags and paths that must not be confused
with one another, or with plain numbers and text, are distinct types.

- Its operators are T's, between two values of it: `a + b`, `flags & f`,
  `a < b` and `a == b` are a `NodeId`, a `TypeFlags`, a `bool`; a distinct
  str indexes (a `u8`), slices (the same type), loops and has `@len`, and a
  distinct bool is a condition and takes `!`, `and` and `or`.
- A literal takes it from the context, as it takes any type: `const f:
  TypeFlags = 4`, `id + 1`, `path == "a.ts"`, `ok == true`.
- Anything else mixes only through `@as`, in either direction: `@as(u32,
  id)`, `@as(NodeId, n)`, `@as(str, path)`, `@as(Path, s)`. Between number
  types, `@as` converts as it does for T (section 7).
- It may declare methods, in braces after T, as a struct does:
  `const Kind = distinct i16 { fn is_keyword(self: Kind) bool { ... } }`.
- It is a map key when T is one, prints as T, and is laid out as T.
  `@typeName` gives its own name.

```egg
// expect: 8 true -2
// expect: 12 true false
// expect: c.ts true 8
// expect: 9 1
uses io

const NodeId = distinct u32
const Kind = distinct i16
const Path = distinct str
const TypeFlags = distinct u32 {
    fn has(self: TypeFlags, f: TypeFlags) bool {
        return self & f != 0
    }
}

const UNION: TypeFlags = 4
const ANY: TypeFlags = 1 << 3
const IDENT: Kind = -2

fn next(id: NodeId) NodeId {
    return id + 1
}

fn base(p: Path) Path {
    var i = @len(p) - 1
    while (i >= 0 and p[i] != '/') {
        i = i - 1
    }
    return p[i + 1..]
}

fn main(io: Io) void {
    const id: NodeId = 7
    io.print(next(id), " ", next(id) > id, " ", IDENT)
    const f = UNION | ANY
    io.print(f, " ", f.has(ANY), " ", f.has(2))
    const p: Path = "a/b/c.ts"
    io.print(base(p), " ", base(p) == "c.ts", " ", @len(p))
    const raw: u32 = @as(u32, next(id))
    io.print(raw + 1, " ", @as(NodeId, 1))
}
```

```egg
// error: E103
const NodeId = distinct u32
const TypeId = distinct u32

fn main() i64 {
    const n: NodeId = 1
    const t: TypeId = 1
    if (n == t) {
        return 1
    }
    return 0
}
```

### Constants

`const NAME = value` at the top level of a file names a value known when
compiling: a number, `bool`, text or enum literal, another constant, or
integer arithmetic on those (`+ - * / % << >> & | ^`, `-`, `~`), which the
compiler does on `i64` values, with C's division (E150 for anything else,
such as a call, and for a zero divisor of `/` or `%`, shifting by less than
0 or more than 63, or a result or step outside `i64`; a `u64` or `usize`
above `i64` is written as one literal, `const MAX: u64 =
18446744073709551615`, which a float constant may also negate). A
type may follow the name, `const OK: i32 = 0`: a number type, `bool`, `str`
or an enum (E150 for any other); without one an integer is an
`i64` and a float an `f64`, as for a local `const`, and an enum literal
needs one. The value must fit the type (E003). Constants are visible
everywhere in their file and through an import (`limits.KB`), like
functions, and a constant may name one declared after it, but not itself
(E150). `const B = A` makes B a constant when A is one, and an alias when
A is a type. Every constant is checked, used or not. A constant cannot be
assigned or passed as `inout` (E105), and no local or parameter may take its name
(E106).

```egg
// expect: 1048576 255 -2
// expect: egg true
uses io

const KB = 1024
const MB = KB * KB
const MASK: u8 = 0xF0 | 0x0F
const NAME = "egg"
const ON = true

fn main(io: Io) void {
    io.print(MB, " ", MASK, " ", -5 / 2)
    io.print(NAME, " ", ON)
}
```

## 5. Functions

```
fn name(p1: T1, inout p2: T2, sink p3: T3, comptime T: type) R { ... }
```

- A parameter is passed **by value** (the function reads it and cannot
  assign it; eggc passes one larger than 16 bytes as a pointer to it, which
  no program can tell apart), **`inout`** (section 12), **`sink`** or **`comptime`**
  (section 14). For an owned value (section 21) a plain parameter only
  borrows it, and `sink` takes it over; a `sink` parameter of a type that
  owns nothing is E145, except in a generic instance, where T may or may
  not own something.
- A call must pass exactly as many arguments as there are parameters (E104),
  each of the declared type (E103). An `inout` argument must be a place of
  exactly that type: an `i64` variable does not fit an `inout ?i64`, since
  the function writes a `?i64` into it.
- **A non-void function must return on every path** (E107). A block returns
  on every path when at least one of its statements does, where:
  - `return` always returns;
  - `if` returns only when it has an `else` and every branch returns;
  - `switch` returns when every arm returns;
  - a statement whose expression is `noreturn` (below) ends its path;
  - loops never count, even `while (true)`.
- A function returning `void` or `!void` may run off its end. `return` with
  no value is allowed only there, and a `void` function cannot return a
  value (E103).
- **`noreturn`** is the type of an expression that never gives a value:
  `@panic(msg)`, which ends the program as a runtime panic does (it prints
  `egg panic: msg`), and a call of a function whose result is `noreturn`.
  It fits wherever any type is wanted, so `x orelse @panic("none")`, `f()
  catch fail("f")` and a branch of an `if` with a value are fine, and a
  statement of that type ends its path, as `return` does: no `return` is
  needed after it, and nothing after it runs. A `noreturn` function must
  end every path in such a statement (E107) and cannot `return` (E103).
  `noreturn` is no value's type: not a variable's, a parameter's, a
  field's or an element's (E103, E108). `@panic`'s message is text, a
  `str`, `[]u8` or `Buf(u8)` (E103); there is no way to catch a panic.
- Functions declared inside a struct or union are its methods (section 9).

```egg
// expect: two 4
// panic: no kind 9
uses io

fn fail(reason: str) noreturn {
    @panic(reason)
}

fn name(k: i64) str {
    switch (k) {
        1 => {
            return "one"
        }
        2 => {
            return "two"
        }
        else => {
            fail("no kind 9")
        }
    }
}

fn first(xs: []i64) i64 {
    if (@len(xs) > 0) {
        return xs[0]
    }
    @panic("empty")
}

fn main(io: Io) void {
    const xs = [3]i64{ 4, 5, 6 }
    const n = if (xs[1] == 5) first(xs[0..]) else fail("no 5")
    io.print(name(2), " ", n)
    io.print(name(9))
}
```

```egg
// error: E107
uses io

fn sign(n: i64) i64 {
    if (n < 0) { return -1 }
}

fn main(io: Io) void {
    io.print(sign(1))
}
```

## 6. Statements

| Statement | Meaning |
| --- | --- |
| `const` / `var` declaration | section 4 |
| `x = e`, `p.f = e`, `a[i] = e` | assign to a variable, a field or an element of a mutable variable |
| `if (c) { } else if (c) { } else { }` | `c` must be `bool`; braces are required |
| `while (c) { }` | repeats while `c` is true |
| `for (xs) \|x\| { }`, `for (xs) \|x, i\| { }` | each element of an array, a slice, a `Buf` or a str (bytes, as `u8`), with its index `i` |
| `break`, `continue` | leave or restart the innermost loop (E126 outside one) |
| `switch (x) { ... }` | section 10 |
| `return` / `return e` | section 5 |
| `defer e`, `errdefer e` | run `e` when the block is left; section 21 |
| expression | must have type `void` (E113), or `noreturn`, which ends the path (section 5); a result or an error may not be dropped silently |
| `_ = e` | evaluates `e` and drops its value: not `void`, not an error union (`_ = try f()`), and nothing owned, which would never be freed (E113) |

Loop variables are constants; name one `_` to ignore it. Rule E113 is why
`two()` alone on a line is an error when `two` returns `i64`, and why a
`!void` call must be handled with `try` or `catch`.

```egg
// expect: 1
// expect: 3
uses io

fn main(io: Io) void {
    const xs = [4]i64{ 1, 2, 3, 4 }
    for (xs) |x, i| {
        if (x % 2 == 0) {
            continue
        }
        if (i > 2) {
            break
        }
        io.print(x)
    }
}
```

## 7. Expressions

Precedence, lowest first; binary operators are left-associative except
comparisons, which cannot be chained (`a < b < c` is E002), and `&`,
`|` and `^`, which cannot be mixed without parentheses (`a | b & c` is
E002; `a | b | c` is fine):

| Level | Operators | Operand types | Result |
| --- | --- | --- | --- |
| 1 | `e catch f`, `e orelse f` | `!T` / `?T`, fallback `T` | `T` (section 13) |
| 2 | `or` | bool | bool |
| 3 | `and` | bool | bool |
| 4 | `==` `!=` | both the same number type, bool, str, enum, pointer or function type; or both text (str, `[]u8`, `Buf(u8)`; section 8) | bool |
| 4 | `<` `<=` `>` `>=` | both the same number type; or both text (str, `[]u8`, `Buf(u8)`; section 8) | bool |
| 5 | `&` `\|` `^` | both the same integer type | that type |
| 6 | `<<` `>>` | an integer, shifted by any integer type | the left side's type |
| 7 | `+` `-` | both the same number type | that type |
| 7 | `+%` `-%` | both the same integer type | that type |
| 8 | `*` `/` | both the same number type | that type |
| 8 | `%` `*%` | both the same integer type | that type |
| 9 | unary `-`, `!`, `~`, `try`, `&` | signed integer or float / bool / integer / `!T` / place | |
| 10 | `a.f`, `a.m(...)`, `a.*`, `a[i]`, `a[lo..hi]`, calls | | |

- `and` / `or` short-circuit: the right side is evaluated only if needed.
- Bitwise operators bind tighter than comparisons, so `x & 1 == 0` is
  `(x & 1) == 0`, and `+` tighter than a shift: `1 << n + 1` is
  `1 << (n + 1)`. A literal on the left of a shift takes the type the
  context expects (`const m: u8 = 1 << 7`).
- Structs, unions and arrays cannot be compared with `==` (E103).
- **Evaluation is left to right.** Operands and arguments are evaluated in
  the order they are written, so `f() + g()` always calls `f` first, and
  in `f(x, bump(&x))` the first argument is the value of `x` before
  `bump` changes it. An operand may not borrow what a later or earlier one
  changes through an inout argument of a call inside it, or moves into a
  sink parameter of one (`first(b[0..], grow(a, &b))`, `b == grow(a, &b)`,
  `first(b[0..], eat(a, b))`; E117): the borrow would see the buffer
  before a resize, or after a free. Read values are copies, so
  `@len(b) + @len(grow(a, &b))` and `@len(b) + eat(a, b)` are fine.

### if with a value

`if (c) a else b` is an expression: `a` when the bool `c` is true, else
`b`, and only the chosen branch is evaluated. Both branches are
expressions, without braces, and the `else` is required (E002 otherwise,
and for a block in place of a branch); `else if` chains. An `if` that
starts a statement is the if statement (section 6). The else branch
reaches as far as an expression goes, as in Zig: `if (c) 1 else 2 + 3`
is `if (c) 1 else (2 + 3)`.

The branches have one type: the type the context expects, or else the
first branch's; a literal (`5`, `.red`) takes the other branch's type, so
`if (c) 1 else x` is x's type (E103 when they differ). `null` still needs
a `?T` or pointer from the context: `const m: ?i64 = if (c) x else null`. The
result must be a value, not `void` or a type (E103).

An if may yield a **slice** when its branches are slices or text
(`if (c) b[1..] else ""`): it views what either branch does, so it goes
where a slice may (a local `const`, an argument, a `for`, a function's
result) and borrows both branches' variables like a slice of each (E149,
E151).

An owned value moves out of the branch that makes or names it, and the
branches must agree on what they move (E134), as the branches of an if
statement do: `if (c) b else d` moves only one of two buffers, so it is
E134; use an if statement that also frees the other one. An if
with an owned value cannot be borrowed from (`n(if (c) b else d)` with a
plain `Buf` parameter, `for (if (c) b else d)`: E133), since it would hide
which variable is held; slice the branches instead (`if (c) b[0..] else
d[0..]`), which borrows both.

```egg
// expect: -1
// expect: green
// expect: 99
// expect: ello
// expect: 2
uses alloc, io

const Color = enum { red, green }

fn name(c: Color) str {
    return if (c == .red) "red" else "green"
}

// A slice result: what either branch views.
fn rest(s: []u8, n: i64) []u8 {
    return if (n < @len(s)) s[n..] else ""
}

fn main(io: Io, a: Allocator) void {
    const x: i64 = -3
    io.print(if (x < 0) -1 else 1)
    io.print(name(if (x > 0) .red else .green))
    const m: ?i64 = if (x > 0) x else null
    io.print(m orelse 99)
    const b = a.concat("hel", "lo")
    defer a.free(b)
    io.print(rest(b, 1))
    const xs = [3]i64{ 1, 2, 3 }
    const tail = if (x < 0) xs[1..] else xs[0..]
    io.print(@len(tail))
}
```

### Integer types

`i8`, `i16`, `i32`, `i64` are signed and `u8`, `u16`, `u32`, `u64` unsigned,
of that many bits; `usize` is unsigned and as wide as a pointer. Indexes,
lengths (`@len`) and `for` indexes are `i64`; the bytes of a `str` are `u8`.

Both operands of an arithmetic or ordering operator must have the same
type (E103): nothing converts implicitly. A literal takes its type from
the other operand or from what the context expects, and is `i64` when
nothing says otherwise:

```egg
// expect: 255
// expect: 248
// expect: 125
uses io

fn main(io: Io) void {
    const x: u8 = 200        // the literal is a u8
    io.print(x + 55)        // so is 55
    const n = 1000           // i64
    io.print(@as(u8, n / 4 - 1) - 1)
    const big = n > 10
    io.print(@as(u8, if (big) n / 8 else n))
}
```

`@as(T, x)` converts the integer `x` to the integer type `T`, and panics
`integer cast out of range` if the value does not fit. Only literals,
and arithmetic on literals only, take `T` as their type (`@as(u8, 300)`
is E003, and `@as(f64, 1 / 2)` is `0.5`); any other `x`, such as an `if`
whose branches are `i64`, keeps its own type and is converted.
Negating an unsigned value is E103.

### Floating-point types

`f32` and `f64` are IEEE 754 single and double precision. A literal with
a fraction or an exponent (`1.5`, `2e10`, `6.02e-23`) is a float: `f64`,
or `f32` where the context wants one. An integer literal also becomes a
float where one is expected, so `x * 2` with `x: f64` needs no `2.0`; a
fraction never becomes an integer. A literal that does not fit its type
(`1e400`, or `1e39` as an `f32`), or that is not zero but rounds to zero
(`1e-400`), is E003.

Float arithmetic follows IEEE 754 and never panics: `1.0 / 0.0` is `inf`,
`0.0 / 0.0` is `nan`, and results round to the nearest value. That is
defined behaviour, not overflow. There is no `%` on floats (declare C's
`fmod`, section 20). `@as` converts between any two number types:
to a float it rounds to the nearest value; from a float to an integer it
truncates toward zero and panics `float cast out of range` if the result
does not fit, or the value is `nan` or infinite.

`io.print` and `a.float_str(x)` write the shortest decimal that reads
back as the same value; a finite value always has a `.` or an exponent:
`0.1`, `3.0`, `1e+16`, `1.5e-07`. The others are `nan`, `inf` and `-inf`.

```egg
// expect: 0.30000000000000004
// expect: 3.5
// expect: 1e+16
// expect: 0.1
// expect: inf
// expect: -7
// expect: 0.5
uses io

fn half(x: f64) f64 {
    return x / 2
}

fn main(io: Io) void {
    io.print(0.1 + 0.2)
    io.print(half(7))
    io.print(1e16)
    const f: f32 = 0.1
    io.print(f)
    const zero = 0.0
    io.print(1 / zero)
    io.print(@as(i64, -7.9))
    io.print(@as(f64, 1 / 2))   // literals: divided as f64
}
```

```egg
// panic: float cast out of range
uses io

fn main(io: Io) void {
    const big = 1e10
    io.print(@as(i32, big))
}
```

```egg
// error: E103
uses io

fn main(io: Io) void {
    const n = 3
    io.print(1.5 * n)       // i64 and f64: convert n with @as(f64, n)
}
```

### Integer arithmetic is checked

Outside `allow unsafe` code (section 18, the one place it can arise), Egg
has no undefined behaviour. Every checked arithmetic operation (`+ - * /
%`, unary `-`), in every integer type, either produces the mathematically
correct result or stops the program with a panic; the wrapping ones
(`+% -% *%`) give the result modulo 2^N; bitwise operations work on the value's bits in
two's complement and are defined for every input except a shift amount
out of range:

| Operation | Result |
| --- | --- |
| `a + b`, `a - b`, `a * b`, `-a` | exact result, or panic `integer overflow` (for unsigned types, also when `a - b` is negative) |
| `a +% b`, `a -% b`, `a *% b` | the result modulo 2^N for the type's N bits, as two's complement for a signed type: it wraps around and never panics (`@as(u8, 200) +% 100` is `44`, `@as(i16, 200) *% 200` is `-25536`) |
| `a / b` | quotient truncated toward zero; panic `division by zero` if `b == 0`; panic `integer overflow` for the minimum value of a signed type divided by `-1` |
| `a % b` | remainder with the sign of `a` (so `a == (a / b) * b + a % b`); panic `division by zero` if `b == 0`; the minimum value `% -1` is `0` |
| `a & b`, `a \| b`, `a ^ b`, `~a` | and, or, xor and not of each bit; never panic |
| `a << n` | the bits of `a` moved up n places, the ones shifted out dropped (`@as(u8, 0x81) << 1` is `2`); panic `shift out of range` unless `0 <= n` and n is below the bit width of `a`'s type (E003 for a literal n) |
| `a >> n` | the bits moved down n places, bringing in zeros, or ones for a negative `a` (`-16 >> 2` is `-4`); the same range for n |

Indexing and slicing are checked too: panic `index out of bounds` or
`slice out of bounds`. A panic prints `egg panic: <message>` to standard
error and aborts the process with a non-zero status.

```egg
// expect: -3
// expect: -1
// expect: 3
// expect: 1
uses io

fn main(io: Io) void {
    io.print(-7 / 2)
    io.print(-7 % 2)
    io.print(7 / 2)
    io.print(7 % -2)
}
```

```egg
// panic: integer overflow
uses io

fn main(io: Io) void {
    const big = 9223372036854775807
    io.print(big + 1)
}
```

Wrapping arithmetic, `+%`, `-%` and `*%`, is for code whose definition
says modulo 2^N, such as hashes and ciphers; elsewhere `+ - *` catch the
mistake instead. A top-level constant cannot use it (E150): constant
arithmetic is exact, on i64, with no type width to wrap at.

```egg
// expect: 44 255 0
// expect: -25536 127
// expect: 16088033396387240377
uses io

fn main(io: Io) void {
    const a: u8 = 200
    const b: u32 = 0xFFFF_FFFF
    io.print(a +% 100, " ", a -% 201, " ", b +% 1)
    const c: i16 = 200
    const d: i8 = -128
    io.print(c *% c, " ", d -% 1)
    const golden: u64 = 0x9E37_79B9_7F4A_7C15
    io.print(golden *% golden)
}
```

```egg
// error: E150
uses io

const K = 0xFFFF_FFFF +% 1  // constant arithmetic is exact: write 0x1_0000_0000, or compute it in a function

fn main(io: Io) void {
    io.print(K)
}
```

```egg
// expect: 10 207 53
// expect: 2 -4 false
// expect: 128
uses io

fn main(io: Io) void {
    const a: u8 = 0b1100_1010
    io.print(a & 0x0f, " ", a | 0x0f, " ", ~a)
    io.print(@as(u8, 0x81) << 1, " ", -16 >> 2, " ", a & 1 == 1)
    const m: u8 = 1 << 7
    io.print(m)
}
```

```egg
// expect: 1
// expect: 2
// expect: 3
uses io

fn one(io: Io) i64 {
    io.print(1)
    return 1
}

fn two(io: Io) i64 {
    io.print(2)
    return 2
}

fn main(io: Io) void {
    io.print(one(io) + two(io))
}
```

## 8. Strings

`str` is an immutable sequence of bytes: a literal, a slice of a `str`, or
a copy made by `a.leak` (section 17). None of them is ever freed, so a
`str` is always valid.

- `@len(s)` is its length in bytes; `s[i]` is the byte at `i`, a `u8`,
  compared with a character literal as `s[i] == 'h'`;
  `s[lo..hi]` and `s[lo..]` are `str`s.
- `==` compares contents. `for (s) |b|` visits each byte.
- A `str` holds text that lives as long as the program, so it is copied
  freely. Text a program builds is a `Buf(u8)` it owns and frees:
  `a.concat(s, t)` and `a.int_str(n)` (section 17).

```egg
// expect: 5
// expect: 104
// expect: ell
// expect: true
uses io

fn main(io: Io) void {
    const s = "hello"
    io.print(@len(s))
    io.print(s[0])
    io.print(s[1..4])
    io.print(s[1..] == "ello")
}
```

```egg
// expect: 13
// expect: 3
uses io

fn main(io: Io) void {
    const crlf = "\r\n"
    io.print(crlf[0])        // \r is byte 13
    io.print(@len("a\r\n"))
}
```

### Text that is freed: Buf(u8)

Text a program builds is a **`Buf(u8)`**: an ordinary buffer (section
21), which owns its bytes and is freed with `a.free`. Three Allocator
methods add text at its end, growing it as `a.push` does:

| Written | Adds |
| --- | --- |
| `a.append_str(&b, s)` | the bytes of the text s |
| `a.append_int(&b, n)` | the integer n in decimal |
| `a.append_float(&b, x)` | the float x as `io.print` writes it |

**Text** here is a `str`, a `[]u8`, a `Buf(u8)`, or a slice of one of
them; each is only read. Text in any of these forms:

- is lent to a `[]u8` parameter (`fn count(s: []u8) i64` takes
  `count("abc")`, `count(b)` and `count(b[1..])`). A slice cannot be
  stored, so the bytes cannot outlive a Buf(u8) that is freed or grown;
- prints with `io.print`, as its bytes;
- compares with `==` and `!=` by its bytes, whatever kind each side is
  (`b == "id=7"`, `b[0..2] == s`); a slice may be compared directly;
- orders with `<`, `<=`, `>` and `>=` by its bytes, as unsigned numbers,
  a text sorting before any longer one it starts (`"ab" < "abc"`,
  `"B" < "a"`); text and a number cannot be ordered (E103);
- is copied by `a.concat(s, t, ...)` into a new `Buf(u8)`, or by `a.leak(t)`
  into a `str` that is never freed: `a.leak(b)` keeps the text of b after b
  is freed, at the cost of memory for the rest of the program.

The `Buf(u8)` itself follows the buffer rules: `a.append_str(&b, b)` is
E117, growing it while `for (b)` reads it is E137, and a temporary one
cannot be lent (E133). Appending needs a `Buf(u8)` and text (E103).

```egg
// expect: id=7, x=1.5
// expect: true
// expect: 2
uses io, alloc

fn count(s: []u8, c: u8) i64 {
    var n: i64 = 0
    for (s) |x| {
        if (x == c) {
            n = n + 1
        }
    }
    return n
}

fn main(io: Io, a: Allocator) void {
    var b: Buf(u8) = .empty
    defer a.free(b)
    a.append_str(&b, "id=")
    a.append_int(&b, 7)
    a.append_str(&b, ", x=")
    a.append_float(&b, 1.5)
    io.print(b)
    io.print(b[0..4] == "id=7")
    io.print(count(b, 61))
}
```

## 9. Structs and methods

```
const Point = struct {
    x: i64
    y: i64

    fn len2(self: Point) i64 { return self.x * self.x + self.y * self.y }
    fn move(inout self: Point, dx: i64) void { self.x = self.x + dx }
    fn origin() Point { return Point{ .x = 0, .y = 0 } }
}
```

- A literal names every field exactly once (E123): `Point{ .x = 1, .y = 2 }`.
- `p.x` reads a field (E122 if there is none); `p.x = 3` assigns it when
  `p` is mutable.
- A function inside a struct is a method if its first parameter has the
  struct's type: `p.len2()` passes `p` by value; `p.move(1)` passes it as
  `inout`, so `p` must be a `var` or an `inout` parameter; a `sink self`
  method takes `p` over (section 21). Any function inside the struct can be
  called as `Point.origin()` or `Point.len2(p)`.
- A struct cannot contain itself by value (E119).
- Field types may be anything except `void`, `type` and slices (E116).

```egg
// expect: 25
// expect: 4
uses io

fn main(io: Io) void {
    var p = Point.origin()
    p.move(3, 4)
    io.print(p.len2())
    io.print(p.y)
}

const Point = struct {
    x: i64
    y: i64

    fn origin() Point {
        return Point{ .x = 0, .y = 0 }
    }

    fn len2(self: Point) i64 {
        return self.x * self.x + self.y * self.y
    }

    fn move(inout self: Point, dx: i64, dy: i64) void {
        self.x = self.x + dx
        self.y = self.y + dy
    }
}
```

## 10. Enums, unions and switch

```
const Light = enum { red, yellow, green }
const Shape = union(enum) { circle: i64, rect: Size, empty }
```

- An enum value is written `Light.red`, or `.red` where the type is known
  from context (a typed declaration, an argument, a return, a comparison).
  Otherwise `.red` is E115. Enums compare with `==` and print as their name.
- A union value holds exactly one member. A member with a payload is
  written `Shape{ .circle = 2 }`; one without, `.empty` or `Shape.empty`.
  A union's payload is read only with `switch` (E122 on `u.circle`).
- Unions may have methods, like structs.
- A member may be owned (a `Buf`, an owned struct); the union is then
  owned, and a `switch` over it may take the payload out (section 21).

`switch` is a statement over an enum, a union, an integer (below) or an
error (section 13); E127 otherwise:

```
switch (shape) {
    .circle => |r| { ... }          // |r| binds the payload
    .rect, .empty => { ... }        // several members, no capture
    else => { ... }                 // anything not listed; must be last
}
```

It must handle every member exactly once, or end with `else`; an `else`
that can never run is also an error (E127). `break` and `continue` in an
arm act on the enclosing loop.

```egg
// expect: 24
// expect: green
uses io

fn main(io: Io) void {
    const shapes = [3]Shape{ Shape{ .circle = 2 }, Shape{ .rect = Size{ .w = 3, .h = 4 } }, .empty }
    var total = 0
    for (shapes) |s| {
        total = total + s.area()
    }
    io.print(total)
    io.print(next(.red))
}

const Size = struct { w: i64, h: i64 }

const Shape = union(enum) {
    circle: i64
    rect: Size
    empty

    fn area(self: Shape) i64 {
        switch (self) {
            .circle => |r| {
                return 3 * r * r
            }
            .rect => |sz| {
                return sz.w * sz.h
            }
            .empty => {
                return 0
            }
        }
    }
}

const Light = enum { red, yellow, green }

fn next(l: Light) Light {
    switch (l) {
        .red => {
            return .green
        }
        else => {
            return .red
        }
    }
}
```

```egg
// error: E127
uses io

const Light = enum { red, green }

fn main(io: Io) void {
    switch (Light.red) {
        .red => {
            io.print(1)
        }
    }
}
```

### switch on an integer

On an integer, each arm lists values of the subject's type known when
compiling: integer and character literals, constants, arithmetic on those
(as in a top-level constant), and inclusive ranges `lo...hi` of them. No
value may be in two arms, and an `else` is required, for the values no arm
lists (E127). An arm has no payload to capture. A value is read once, and
the arms are tested in order, which the C compiler turns into a jump table
where one pays. A constant must have the subject's type, as in a
comparison: `const KIND_A: i16 = 3` for a switch on an `i16` (E103).
Arithmetic is folded first, exactly, and its value must then fit the
subject's type, as a top-level constant's must fit its declared type:
`256 - 1` is an arm of a `u8` switch, `200 + 100` is not (E003).

```egg
// expect: space digit name other
// expect: 2 1 0
uses io

const OPEN: i16 = 1
const CLOSE: i16 = OPEN + 1

fn class(c: u8) str {
    switch (c) {
        ' ', '\t', '\n' => {
            return "space"
        }
        '0'...'9' => {
            return "digit"
        }
        'a'...'z', 'A'...'Z', '_' => {
            return "name"
        }
        else => {
            return "other"
        }
    }
}

fn depth(k: i16) i64 {
    switch (k) {
        OPEN => {
            return 2
        }
        CLOSE, CLOSE + 1...CLOSE + 8 => {
            return 1
        }
        else => {
            return 0
        }
    }
}

fn main(io: Io) void {
    io.print(class(' '), " ", class('7'), " ", class('q'), " ", class('#'))
    io.print(depth(1), " ", depth(5), " ", depth(-3))
}
```

```egg
// error: E127
fn main() i64 {
    const x: u8 = 3
    switch (x) {
        1, 2 => {
            return 1
        }
        0...3 => {
            return 2
        }
        else => {
            return 0
        }
    }
}
```

## 11. Arrays and slices

`[N]T` is a value: N elements stored inline, copied on assignment. Write a
literal as `[3]i64{ 1, 2, 3 }` or `[_]i64{ 1, 2, 3 }` (length from the
elements), or fill one with `@splat(v)` where the type is known. `a[i]` is
bounds-checked; `@len(a)` is N.

`[]T` is a **slice**: a read-only view of consecutive elements of an array,
written `a[lo..hi]` or `a[lo..]` (an `inout` slice is writable; section 12). Slices are **second-class** (E116): a
slice can be a parameter type, an argument, the subject of `for`, a local
`const` or `inout`, or a function's result (below), and nothing else. It
cannot be stored in a `var` or a field. So a view can never outlive the
array it looks into, without lifetime annotations. An array is not
implicitly a slice: pass `a[0..]` (E103).

`const s = x[lo..hi]` names a part of a variable, or of a part of one (E116
for a temporary, or a view through a pointer); `const t = s` names a
slice again, and `const t = if (c) x[1..] else y[1..]` either part. It is read-only, and it borrows `x` (each variable it may view: both
`x` and `y` for that if) until its last use: while
`s` is used later, on a path that can really get there, `x` cannot be moved,
assigned, resized, passed as `inout` or have its elements written (E149).
Reading `x` is always fine, and after the last use of `s` all of it is
allowed again. A `defer` that uses `s` is a use at the end of the block. A
slice of a slice borrows what the first one does.

```egg
// expect: 10
// expect: 5
// expect: 3
uses io

fn sum(xs: []i64) i64 {
    var total = 0
    for (xs) |x| {
        total = total + x
    }
    return total
}

fn main(io: Io) void {
    const a = [4]i64{ 1, 2, 3, 4 }
    io.print(sum(a[0..]))
    io.print(sum(a[1..3]))
    const zeros: [3]i64 = @splat(1)
    io.print(sum(zeros[0..]))
}
```

```egg
// expect: GET
// expect: GET /a!
uses alloc, io

fn main(io: Io, a: Allocator) void {
    var line = a.concat("GET /a", "")
    defer a.free(line)
    const method = line[0..3]
    io.print(method)
    a.push(&line, '!')          // method is finished with
    io.print(line)
}
```

```egg
// error: E149
uses alloc, io

fn main(io: Io, a: Allocator) void {
    var line = a.concat("GET /a", "")
    defer a.free(line)
    const method = line[0..3]
    a.push(&line, '!')          // may move the bytes method looks at
    io.print(method)
}
```

`inout s = &x[lo..hi]` is a writable local slice of a var array, a var Buf, or
a part of one, or of another writable slice (E105 for anything read-only, E116
for anything but `&x[lo..hi]`). `s[i] = v` writes through it, and `s` itself
cannot be reassigned (E105); one that is never written should be a `const`
(E111). It has `x` to itself: at any moment a place has either any number of
read-only slices or one writable slice. While `s` is used later, everything in
the rule above is refused, and so is reading `x` in any way, `@len(x)` too
(E149). A slice taken from `s` goes through it: `s` waits while that slice is
in use, and is usable again after its last use. Two parts of one array are
one place, even when their ranges do not overlap; two fields of a struct are
two places.

```egg
// expect: 9
// expect: 5
uses io

fn main(io: Io) void {
    var x = [3]i64{ 1, 2, 3 }
    inout s = &x[1..]
    s[0] = 4
    s[1] = 5
    inout t = &s[0..1]
    t[0] = 9
    io.print(s[0])
    io.print(x[2])              // s is finished with
}
```

```egg
// error: E149
uses io

fn main(io: Io) void {
    var x = [3]i64{ 1, 2, 3 }
    inout s = &x[1..]
    io.print(x[0])              // s is written below
    s[0] = 4
}
```

```egg
// error: E116
uses io

fn main(io: Io) void {
    const a = [3]i64{ 1, 2, 3 }
    var view = a[0..2]
    io.print(@len(view))
}
```

**Slices of slices.** A parameter may be a slice of slices, such as
`[][]u8`: a list of texts, or of other views, that the call only reads
(Go's `...string`). The caller makes it where it calls, from an array
literal of slices sliced at once, `join(a, [_][]u8{ dir, name }[0..])`, and
the call borrows every element, as if each were an argument of its own.
Nothing else may hold one (E116): not an array type, a field, a result or
an `inout` parameter, nor a local made from an array literal. In the
function, `ps[i]` and the variable of `for (ps) |p|` are slices that view
what the caller's elements do (so a result may be one of them), and
`ps[lo..hi]` is part of the list, to pass on or to name with a local
`const rest = ps[1..]`.

```egg
// expect: usr/lib/x
// expect: lib/x
// expect: 3
uses alloc, io

fn join(a: Allocator, parts: [][]u8) Buf(u8) {
    var out: Buf(u8) = .empty
    for (parts) |p| {
        if (@len(out) > 0) {
            a.push(&out, '/')
        }
        a.append_str(&out, p)
    }
    return out
}

fn last(parts: [][]u8) []u8 {
    const rest = parts[@len(parts) - 1..]
    return rest[0]
}

fn main(io: Io, a: Allocator) void {
    const name = a.concat("x", "")
    defer a.free(name)
    const path = join(a, [_][]u8{ "usr", "lib", name }[0..])
    defer a.free(path)
    io.print(path)
    const rest = join(a, [_][]u8{ "lib", last([_][]u8{ "y", name }[0..]) }[0..])
    defer a.free(rest)
    io.print(rest)
    io.print(@len(last([_][]u8{ path[0..3] }[0..])))
}
```

```egg
// error: E149
uses alloc, io

fn first(parts: [][]u8) []u8 {
    return parts[0]
}

fn main(io: Io, a: Allocator) void {
    const name = a.concat("x", "")
    const f = first([_][]u8{ name }[0..])
    a.free(name)                // f views name
    io.print(f)
}
```

**Slices as results.** A function may return `[]T`, `?[]T`, `![]T` or
`!?[]T`: a view into what one of its plain (read-only) parameters points
to, a string literal, or `null`. Its **signature** says which parameters
the result views, and callers rely on that alone, never on the body:

- `fn header(req: Request, name: []u8) ?[]u8 from req`: the parameters
  named after `from`. `from` is a word only there.
- Without `from`, a method's result views `self`, if `self` can hold
  elements of the result's type; any other function's views every plain
  parameter that can. A parameter can when such elements are behind a
  pointer in it: a slice, a `Buf` or a `str` of them, or a struct, array
  or optional holding one. So `fn trim(s: []u8) []u8` views `s`.

The body is checked against the signature (E151): what it returns must
view only those parameters, and not memory that ends with the call: a
local, a `sink` or `inout` parameter, or an array inside a parameter (or a
loop variable), which is the function's own copy. `from` must name plain
parameters that can hold such elements (E152).

At a call, the result views the arguments passed for those parameters
(a literal or a constant: nothing). It is a local slice like
`const s = x[lo..hi]` of each of them (E149), and can be named with
`const`, unwrapped with `orelse` or `if (opt) |s|`, passed on, looped
over or returned in turn. A function value's type has no parameter
names, so a call through one views every plain parameter that can.

```egg
// expect: [hi there]
// expect: example
// expect: none
uses io, alloc

fn trim(s: []u8) []u8 {
    var lo = 0
    var hi = @len(s)
    while (lo < hi and s[lo] == ' ') {
        lo = lo + 1
    }
    while (hi > lo and s[hi - 1] == ' ') {
        hi = hi - 1
    }
    return s[lo..hi]
}

// The value after "name=" in text; name is only compared.
fn value(text: []u8, name: []u8) ?[]u8 from text {
    if (@len(text) > @len(name) and text[0..@len(name)] == name and text[@len(name)] == '=') {
        return text[@len(name) + 1..]
    }
    return null
}

fn main(io: Io, a: Allocator) void {
    const line = a.concat("  hi there ", "")
    defer a.free(line)
    io.print("[", trim(line), "]")
    var key = a.concat("host", "")
    defer a.free(key)
    const got = value("host=example", key) orelse "none"
    a.push(&key, '!')           // not lent: `from text`
    io.print(got)
    io.print(value("port=1", key) orelse "none")
}
```

```egg
// error: E151
uses alloc

fn copy_of(a: Allocator, s: []u8) []u8 {
    const b = a.concat(s, "")
    defer a.free(b)
    return b[0..]               // freed when the function returns
}

fn main() void {
}
```

```egg
// error: E149
uses alloc, io

fn trim(s: []u8) []u8 {
    return s[1..]
}

fn main(io: Io, a: Allocator) void {
    var line = a.concat(" x", "")
    defer a.free(line)
    const t = trim(line)
    a.push(&line, '!')          // may move the bytes t looks at
    io.print(t)
}
```

## 12. inout parameters

An `inout` parameter lets a function change its caller's variable. The
argument is written `&x` (`&x[lo..hi]` for an inout slice, below), so a
reader of the call can see it: `x` (or a field or element of it) must be
a `var` or an `inout` parameter. Besides arguments, `&` may only start a
local borrow (below), or, in an `allow unsafe` file, take an address where
a pointer is expected (section 18); anywhere else it is E121. Inside the function, the
parameter reads and assigns like a local.

**Exclusivity** (E117): a place passed as `inout` may not appear in any
other argument of the same call, so a function never sees two views of the
same memory. Places are compared by their fields: `&v.data` and `v.len`
are separate, `&v` and `v.len` are not. A method's `inout self` is looser,
since the other arguments are computed before the call: they may read
plain values of it (`l.push(a, l.len)`, `m.mix(m.last)`), which the method
sees as they were before the call, but not take a slice of it. And in any
call, a place whose owned value is moved in (to a `sink` parameter) may
appear in no other argument, whatever that argument's mode: the callee
could free it while the other still sees it. Nor may the bounds of a
slice change what is sliced: `b[i][0..grow(a, &b)]` would move `b[i]`
while slicing it.

```egg
// expect: 3 1
uses io

const Mixer = struct {
    state: [8]u64
    last: [8]u64

    fn mix(inout self: Mixer, x: [8]u64) void {
        self.last = self.state      // x is still the old last
        self.state[0] = x[0]
    }
}

fn main(io: Io) void {
    var m = Mixer{ .state = @splat(3), .last = @splat(1) }
    m.mix(m.last)
    io.print(m.last[0], " ", m.state[0])
}
```

```egg
// expect: 21
uses io

fn swap(inout a: i64, inout b: i64) void {
    const t = a
    a = b
    b = t
}

fn main(io: Io) void {
    var x = 1
    var y = 2
    swap(&x, &y)
    io.print(x * 10 + y)
}
```

```egg
// error: E117
uses io

fn add_into(inout acc: i64, x: i64) void {
    acc = acc + x
}

fn main(io: Io) void {
    var total = 1
    add_into(&total, total)
    io.print(total)
}
```

**Mutable slices.** An `inout xs: []T` parameter is a writable view: the
argument is written `&x[lo..hi]` (or `&x[lo..]`, never just `&x`; E103),
where `x` is a `var` array, a `var` or `inout` `Buf`, or another inout
slice. The function writes elements (`xs[i] = v`, `&xs[i]` as an inout
argument) and may lend a part of it on (`&xs[1..]`), but cannot reassign
`xs` itself or resize it (E105); like every slice it cannot outlive the
call. Elements that own buffers or are owned structs cannot be assigned
(E139), since that would lose them, but `@swap`, `@replace` and `@take`
work (section 21). Exclusivity is the same as for `&x`: `f(&b[0..2], &b[2..])` is
E117, as is `f(&b[0..], b[0..])`, since the callee would see the same
memory twice. Changing elements is allowed inside a `for` loop over `x`.

```egg
// expect: 0
// expect: 7
// expect: 7
// expect: 0
uses io

fn fill(inout xs: []i64, v: i64) void {
    for (xs) |_, i| {
        xs[i] = v
    }
}

fn main(io: Io) void {
    var a = [4]i64{ 0, 0, 0, 0 }
    fill(&a[1..3], 7)
    for (a) |x| {
        io.print(x)
    }
}
```

```egg
// error: E105
uses io

fn fill(inout xs: []i64, v: i64) void {
    xs[0] = v
}

fn main(io: Io) void {
    const a = [2]i64{ 1, 2 }
    fill(&a[0..], 0)
    io.print(a[0])
}
```

**Local borrows.** `const r = &p` names the place `p` (a variable, or a
field or element of one) without copying or moving it: `r` reads as `p`
does and may be passed to plain parameters, but cannot change it. `inout
r = &p`, of a place that could be passed as `&p`, may also change it:
assign it or its fields, pass `&r` or call its `inout self` methods
(E111 if it never does; E105 for writing through a `const` borrow; a
`var` borrow is E121). Like a local slice, a borrow lasts until its last
use: while it is used later, `p` cannot be moved, assigned or borrowed as
writable (E149), and while a writable one is, `p` cannot even be read
except through it. A borrow never owns what it names, so moving it, or any
part of it, is E139: `@replace(&r.f, v)` swaps a value in instead, and a
`switch` over a borrowed union only lends its payload. The place must
be a variable's (`&make()` is E121), and a slice or `str` already views
its data (E116). A borrow (or a local slice) stands for what it names
everywhere: `&c[i]` of a local slice `c` borrows the container `c` views
(every one, for an `if` that views two), so changing or taking an owned
element through `c` or `r` is judged as changing that container, while a
`for` loop or a `switch` capture holds it (E137, E149).

```egg
// expect: maindb 0
// expect: maindb 11
// expect: 81
uses alloc, io

const Db = struct {
    name: Buf(u8)
    hits: i64

    fn bump(inout self: Db) void {
        self.hits = self.hits + 1
    }
}

const Conf = struct {
    db: Db
    port: i64
}

fn show(io: Io, d: Db) void {
    io.print(d.name, " ", d.hits)
}

fn main(io: Io, a: Allocator) void {
    var conf = Conf{ .db = Db{ .name = a.concat("main", "db"), .hits = 0 }, .port = 80 }
    defer a.free(conf)
    const db = &conf.db              // reads conf.db, owns nothing
    show(io, db)
    inout w = &conf.db               // changes it
    w.bump()
    w.hits = w.hits + 10
    show(io, conf.db)                // w is not used after this
    inout p = &conf.port
    p = p + 1
    io.print(conf.port)
}
```

```egg
// error: E149
uses alloc, io

const Db = struct { name: Buf(u8), hits: i64 }

fn main(io: Io, a: Allocator) void {
    const db = Db{ .name = a.concat("a", "b"), .hits = 0 }
    const name = &db.name
    a.free(db)                       // name is still used below
    io.print(name)
}
```

## 13. Errors

Errors are values. `!T` holds either a `T` or an error; `error.Name` is an
error (names are global, and need no declaration).

- A function returning `!T` returns either a `T` or an `error.Name`.
- `try e` unwraps `e: !T`: on an error, the current function returns that
  error at once. It is allowed only in a function that returns `!U` (E118).
- `e catch f` unwraps `e: !T`, using `f: T` when `e` is an error. For a
  `!void`, the fallback is an action of type `void`: `check() catch log()`.
- `e catch |err| f` also names the error, an `anyerror`, for the fallback
  only; `|_|` discards it, and an `err` the fallback never uses is E110. The fallback of a catch may instead leave (`catch return`,
  `catch |err| return err`, `catch break`, `catch continue`), or be a
  block. A block for a `!void` runs and then the code after it; for a `!T`
  there is no value it could give, so it must leave with `return`,
  `break` or `continue` on every path (E118); to give a value per error,
  call a function: `catch |err| fallback_for(err)`. None of these may be
  inside a `defer` (E118).
- A `!T` result cannot be ignored (E113): `try` it or `catch` it.
- `anyerror` is the type of an error. It is an ordinary value type: it
  can be stored, passed and returned (`var last: anyerror =
  error.None`), and it fits where a `!T` is expected, so `return err`
  returns it. Errors compare with `==` and `!=`; `@errorName(err)` is
  the name, such as `"NotFound"`. `switch (err)` has arms
  `error.Name => { ... }`, and since error names are open it must have
  an `else` (E127); an error arm has no payload.

```egg
// expect: 0: Zero
// expect: -3: negative
// expect: 4 = 4
uses io

fn check(x: i64) !i64 {
    if (x == 0) {
        return error.Zero
    }
    if (x < 0) {
        return error.Neg
    }
    return x
}

fn explain(e: anyerror) str {
    switch (e) {
        error.Neg => { return "negative" }
        else => { return @errorName(e) }
    }
}

fn main(io: Io) void {
    const xs = [_]i64{ 0, -3, 4 }
    for (xs) |x| {
        const v = check(x) catch |e| {
            io.print(x, ": ", explain(e))
            continue
        }
        io.print(x, " = ", v)
    }
}
```

`?T` holds either a `T` or `null`, as in Zig. T may be any value type but
`!U` (E108). T may itself be optional or a pointer, which can already be
null: a `??U` or `?*U` has two levels, null or a value that may be null.
They come from generic code: a `?V` with `V = ?i64`, so `get` on a
`HashMap(i64, ?i64)` tells a missing key (null) from a null value.
`null` is the outer level; a plain value is wrapped in every level
(`const x: ??i64 = 7`); each `orelse` or capture unwraps one. An owned
`?U` is unwrapped where it is made, so it is never wrapped again
(`??Buf(u8)` is E133).

- A `T` or `null` fits where a `?T` is expected: `var best: ?i64 = null`,
  then `best = 7`. A function may return `!?T`, value or nothing or error:
  a `T`, `null` and `error.Name` all fit, and the caller writes
  `try f() orelse v` or `if (try f()) |v| { ... }`.
- `e orelse f` unwraps `e: ?T`, giving `f: T` when `e` is null (E118 if
  `e` is not an optional). The fallback may instead leave: `orelse return`
  (or `return v`), `orelse break`, `orelse continue`, or be a block that
  leaves on every path (`orelse { log(); return }`, E118); not inside a
  `defer` (E118).
- `if (e) |v| { ... }` runs the block with the value of `e: ?T`, and any
  `else` when `e` is null; `while (e) |v| { ... }` repeats until `e` is
  null, evaluating it each time (E118 if `e` is not an optional). `v` is a
  constant of type `T`, known only in that block. An owned value belongs
  to the block, which must free or move it (E135), so these work on an
  owned `?T`: `while (a.pop(&bufs)) |b| { ... }`. They are statements; an
  `if` with a value has no capture.
- `e == null` and `e != null` ask whether `e: ?T` holds a value, for any
  T, slices too (`null == e` as well). Otherwise a `?T` cannot be printed
  or compared: not with a `T` (`opt == 3` is E103; unwrap it first), nor
  with another `?T`. A `?T` result cannot be ignored (E113). An owned one
  (`?Buf(u8)`, `?Db`) must be unwrapped right away, like an owned `!T`
  (E133), so it cannot be compared with null either.

```egg
// expect: 4
// expect: -1
// expect: 9
// expect: true false
uses io

fn first(xs: []i64) ?i64 {
    if (@len(xs) == 0) {
        return null
    }
    return xs[0]
}

fn main(io: Io) void {
    io.print(first([2]i64{ 4, 5 }[0..]) orelse -1)
    var best: ?i64 = null
    io.print(best orelse -1)
    best = 9
    io.print(best orelse -1)
    io.print(best != null, " ", first([1]i64{ 3 }[1..]) != null)
}
```

```egg
// expect: 42
// expect: -1
// fails: Empty
uses io

fn parse_digit(c: u8) !i64 {
    if (c < 48 or c > 57) {
        return error.NotADigit
    }
    return @as(i64, c - 48)
}

fn parse(s: str) !i64 {
    if (@len(s) == 0) {
        return error.Empty
    }
    var n = 0
    for (s) |c| {
        n = n * 10 + try parse_digit(c)
    }
    return n
}

fn main(io: Io) !void {
    io.print(try parse("42"))
    io.print(parse("4x") catch -1)
    io.print(try parse(""))
}
```

## 14. Generics: comptime

A `comptime T: type` parameter takes a type, known at compile time. A
function with one is instantiated for each set of type arguments, and each
instance is type-checked on its own, as in Zig:

```
fn max(comptime T: type, a: T, b: T) T { ... }    // max(i64, 3, 9)
```

A **type function** returns `type` and its body is exactly
`return struct { ... }`. `Pair(i64)` then names a struct type; inside the
struct, `@This()` is that type.

A comptime argument must be a type (E125) for a `comptime T: type`, and
`type` values exist only at compile time: no variable or field can hold
one. A comptime parameter of another type takes a value (below).

```egg
// expect: 2
// expect: 9
// expect: Pair(bool)
uses io

fn Pair(comptime T: type) type {
    return struct {
        a: T
        b: T

        fn swap(self: @This()) @This() {
            return @This(){ .a = self.b, .b = self.a }
        }
    }
}

fn max(comptime T: type, a: T, b: T) T {
    if (a > b) {
        return a
    }
    return b
}

fn main(io: Io) void {
    const p = Pair(i64){ .a = 1, .b = 2 }
    io.print(p.swap().a)
    io.print(max(i64, 3, 9))
    io.print(@typeName(Pair(bool)))
}
```

**Comptime values.** `comptime n: i64` takes a value known when
compiling, of an integer type, `bool`, `str` or an enum (E125 for another
type: pass a type, or an enum, instead). Each value is an instance of its
own, as each type is: `repeat(3, ...)` and `repeat(4, ...)` are two
functions, and in each, n is that value written there, so it may be an
array's length (`[n]u8`, which takes a constant or integer arithmetic on
those too: `[SIZE * 2]u8`) and an argument of a type function. A type
function's parameter may be a value as well: `Vec(3)` is a type of its
own, named `Vec(3)` (text shows quoted: `Named("id", i64)`).

The argument is a literal, a constant, integer arithmetic on those, a
comptime parameter of the function making the call, or a value from
`@typeInfo` (`f.name`, the index of an `inline for`, `info.bits`), or
`comptime f(...)` and a constant that is one (`const N = comptime f()`),
whose value an instance needs while the program is checked: eggc works
it out then, checking and running just the code it calls (a C compile,
so it costs a moment). A program's check works each such value out once;
one needed again inside the code of another is worked out again there. A value known only
when the program runs is E125. An integer argument must fit the
parameter's type (E003).

An `if` whose condition compares a comptime value (`n > 4`,
`name == "id"`, `m == .fast`, or is a `bool` one: `if (loud)`) is decided
at compile time, as one comparing types is: only the branch it chooses is
checked and generated, so `@field(v, name)` stands in a branch only the
names of fields that have it reach.

```egg
// expect: hi
// expect: hi
// expect: 3
// expect: Vec(4)
// expect: safe
uses io

const Mode = enum { fast, safe }
const SIZE = 4

fn repeat(comptime n: i64, io: Io, s: str) void {
    var i: i64 = 0
    while (i < n) {
        io.print(s)
        i = i + 1
    }
}

fn Vec(comptime N: i64) type {
    return struct {
        data: [N]f64

        fn len(self: @This()) i64 {
            return N
        }
    }
}

fn label(comptime m: Mode) str {
    if (m == .fast) {
        return "fast"
    } else {
        return "safe"
    }
}

fn main(io: Io) void {
    repeat(2, io, "hi")
    const v = Vec(3){ .data = [3]f64{ 1.0, 2.0, 3.0 } }
    io.print(v.len())
    io.print(@typeName(Vec(SIZE)))
    io.print(label(.safe))
}
```

`examples/comptime_values.egg` has more: text and `bool` values, values
from `@typeInfo` passed on, and arrays of a comptime length.

**Choosing by type.** An `if` whose condition compares types (`K == str`,
`K != i64`, joined by `and`, `or` and `!`) is decided at compile time:
only the branch it chooses is checked and generated, so one generic
function can do different things per type, and an `else if` chain picks
the first branch whose types match. Types compare nowhere else (E103).
`@compileError("message")` reports E146 with that message where it is
checked, so it marks a branch no type should choose; such a branch needs
no `return`.

```egg
// expect: 3
// expect: 7
uses io

fn size(comptime T: type, x: T) i64 {
    if (T == str) {
        return @len(x)
    } else if (T == i64) {
        return x
    } else {
        @compileError("size takes a str or an i64")
    }
}

fn main(io: Io) void {
    io.print(size(str, "abc"))
    io.print(size(i64, 7))
}
```

**Choosing by what a type declares.** `@hasDecl(T, "name")` is true when
T has a method of that name and `@hasField(T, "name")` when it has a field
of that name (a union's member, an enum's value). They are conditions of
the same kind and join type comparisons with `and`, `or` and `!`, so code
calls a method only for the types that have it. Only types the program
declares, itself or through a type function, have methods and fields
here: for `i64`, `str`, `Buf(T)` and the other built-in types both are
false. The name is a string literal, and both are used nowhere else (E103).

```egg
// expect: 12
// expect: 5
// expect: 7
// expect: -1
uses io

const Point = struct {
    x: i64
    y: i64

    fn code(self: Point) i64 {
        return self.x * 10 + self.y
    }
}

const Size = struct {
    x: i64
}

fn code(comptime T: type, v: T) i64 {
    if (@hasDecl(T, "code")) {
        return v.code()
    } else if (@hasField(T, "x")) {
        return v.x
    } else if (T == i64) {
        return v
    } else {
        return -1
    }
}

fn main(io: Io) void {
    io.print(code(Point, Point{ .x = 1, .y = 2 }))
    io.print(code(Size, Size{ .x = 5 }))
    io.print(code(i64, 7))
    io.print(code(str, "abc"))
}
```

```egg
// error: E146
uses io

fn size(comptime T: type, x: T) i64 {
    if (T == str) {
        return @len(x)
    } else {
        @compileError("size takes a str")
    }
}

fn main(io: Io) void {
    io.print(size(bool, true))
}
```

**Reflection.** `@typeInfo(T)` describes the type T, as Zig's does: it is
a union known only when compiling, whose member says what kind of type T
is and whose payload has what that kind has:

| Member | Payload |
| --- | --- |
| `.int` | `bits` (`i64`), `signed` (`bool`); `usize` has 64 bits |
| `.float` | `bits` |
| `.array` | `len`, `child` (the element type) |
| `.slice`, `.optional`, `.pointer`, `.buf` | `child` |
| `.error_union` | `payload` (T of `!T`) |
| `.struct` | `fields`: each has `name` (a `str`) and `type` |
| `.union` | `fields`: its members, each with `name` and `type` (`void` for a member with no payload) |
| `.enum` | `fields`: its values, each with `name` |
| `.bool`, `.str`, `.void`, `.noreturn`, `.anyerror`, `.fn` | none |
| `.opaque` | none: every other built-in type (`Io`, `MultiArrayList(T)`, `Shared(T)`, ...), which, as for `@hasField`, has no fields here |

A distinct type is described as its base type. A union is read only by
`switch` (section 10), and so is this one: a switch on `@typeInfo(T)` is
decided when compiling, so only the arm it chooses is checked and
generated (an arm `|info|` captures the payload, and `else` takes any
member not listed, as in any switch). `@typeInfo(T) == .struct` is a
condition of a comptime `if`, like `T == str`. A `const` may hold the
union, a payload or a list of fields; nothing else may hold one, as no
value of it exists when the program runs (E161).

`inline for (info.fields) |f| { ... }`, or `|f, i|` with the index, is
the loop over such a list: it is unrolled when compiling, into one copy of
its body for each field, in which f is that field. `f.name` is then a
`str` and `f.type` a type, as if written there, so the body may call a
generic function with `f.type` or compare it (`if (f.type == i64)`). A
`break` or `continue` cannot leave an inline for (E161), and it walks
nothing else (E161). `@len(info.fields)` is the number of fields.

`@field(v, name)` is the field of v named by `name`, a `str` known when
compiling (a literal, or `f.name`): it is exactly `v.name` written out, so
it reads, assigns (`@field(p, f.name) = 0`) and borrows as that does, and
on a type it names a value of an enum (`@field(Color, f.name)` is
`Color.red` for the field `red`). With these a function can do
something for every field of any struct: write it as JSON, compare it,
copy it.

```egg
// expect: {"name":"Ada","age":36,"ok":true}
// expect: 3
uses io, alloc

const Color = enum { red, green }

const Person = struct {
    name: str
    age: u32
    ok: bool
}

fn write(comptime T: type, a: Allocator, inout out: Buf(u8), v: T) void {
    switch (@typeInfo(T)) {
        .int => {
            a.append_int(&out, v)
        }
        .bool => {
            a.append_str(&out, if (v) "true" else "false")
        }
        .str => {
            a.append_str(&out, "\"")
            a.append_str(&out, v)
            a.append_str(&out, "\"")
        }
        .struct => |info| {
            a.append_str(&out, "{")
            inline for (info.fields) |f, i| {
                if (i > 0) {
                    a.append_str(&out, ",")
                }
                a.append_str(&out, "\"")
                a.append_str(&out, f.name)
                a.append_str(&out, "\":")
                write(f.type, a, &out, @field(v, f.name))
            }
            a.append_str(&out, "}")
        }
        else => {
            @compileError("write takes numbers, bools, text and structs of them")
        }
    }
}

fn count(comptime T: type) i64 {
    const info = @typeInfo(T)
    switch (info) {
        .struct => |s| {
            return @len(s.fields)
        }
        else => {
            return 0
        }
    }
}

fn main(io: Io, a: Allocator) void {
    var out: Buf(u8) = .empty
    defer a.free(out)
    write(Person, a, &out, Person{ .name = "Ada", .age = 36, .ok = true })
    io.print(out)
    io.print(count(Person))
}
```

```egg
// error: E161
uses io

fn main(io: Io) void {
    var info = @typeInfo(i64)
    io.print(1)
}
```

`examples/reflection.egg` is a fuller JSON writer: enums, optionals,
arrays, nested structs and a `Buf(u8)` field.

**Values worked out when compiling.** `comptime e` is e computed when
the program is compiled: its value is written into the program, as if
it had been typed there. e is ordinary code, checked and run as code is
at run time (the compiler generates it as C, compiles it with `$CC` and
runs it), so it means exactly what it would mean then. It sees the top
level only (functions, types and constants; a local has no value yet, so
naming one is E101), and the only capability it has is an Allocator,
`@comptimeAllocator()`, which exists nowhere else (E158). `const NAME =
comptime f(...)` makes such a value a top-level constant of any type
comptime may give.

Its value must be one a program can hold as written: a number, `bool`,
`str`, an enum, a `Buf`, or a struct (an `owned struct` too), union,
array or optional of those (E159). Not a slice other than `str`, a
pointer, a function, a capability, an `extern struct`, a
`MultiArrayList`, an optional that owns memory (`?Buf(u8)`), or a
channel's end, `Shared`, `Atomic` or `ConcurrentMap`. If e
is a `!T`, its value is the T, and an error is a compile error (so
`comptime (try f())` is E118: write `comptime f()`). So are a panic, a
float that is not finite, comptime code that runs longer than 10
seconds, and code that reads the clock, random bytes or an address
(`@intFromPtr`) or calls an `extern fn`, which would make each build of
the program different, and code that uses pointers (the builtins of
`allow unsafe`, `p.*`): eggc runs comptime code whenever it checks a
program, in an editor too, so it must be safe Egg, which can compute,
allocate and panic but not reach the system (all E160). So is a comptime value
needed while the program is checked (above) whose code needs another
such value, and so on, more than 4 deep. A `comptime` constant may be an array's length
(`[N]u8`, `[N * 2]u8`), worked out when the type is read, as for a comptime argument
(section 14); its code cannot need N itself, as in calling a function
whose signature has `[N]u8` (E150).

**Static data.** A value that owns memory (a `Buf`, or a struct holding
one, such as a `HashMap` or a compiled regex) can only be a top-level
constant, `const NAME = comptime f(@comptimeAllocator())` (elsewhere
E159). The program holds it as static data, made once when it is
compiled: nothing allocates it when the program starts, and nothing
frees it. It is only borrowed: it can be read, indexed, looped over and
passed to plain parameters, and its plain methods called, but not
changed (E105), nor moved or freed, nor any part of it (E139: `a.free`,
a `sink` parameter or `sink self` method, `var b = NAME`, a return).
Comptime code may read one too, as the program does. Its
buffers' elements are read-only memory. A map made in comptime code hashes
under a key fixed for every build rather than one chosen when the
program runs, so the program finds its keys. The key is public, but no
key can be added to the map, so no one can make keys pile up in one
place (HashDoS); a lookup costs at most the longest run of occupied
slots in the table as it was built.

```egg
// expect: 832040
// expect: 4 9
// expect: 328350
uses alloc, io

const Square = struct {
    side: i64
    area: i64
}

fn fib(n: i64) i64 {
    if (n < 2) {
        return n
    }
    return fib(n - 1) + fib(n - 2)
}

fn square(side: i64) Square {
    return Square{ .side = side, .area = side * side }
}

fn sum_of_squares(a: Allocator, n: i64) i64 {
    var b: Buf(i64) = .empty
    defer a.free(b)
    var i = 0
    while (i < n) {
        a.push(&b, i * i)
        i = i + 1
    }
    var s = 0
    for (b) |x| {
        s = s + x
    }
    return s
}

const FIB30 = comptime fib(30)
const SUM = comptime sum_of_squares(@comptimeAllocator(), 100)

fn main(io: Io) void {
    io.print(FIB30)
    const sq = comptime square(3)
    io.print(sq.side + 1, " ", sq.area)
    io.print(SUM)
}
```

```egg
// error: E160
uses io

fn parse(s: str) !i64 {
    if (@len(s) == 0) {
        return error.Empty
    }
    return @len(s)
}

const N = comptime parse("")

fn main(io: Io) void {
    io.print(N)
}
```

```egg
// expect: 5 16 two
uses alloc, io

const map = @import("std/map")

fn squares(a: Allocator, n: i64) Buf(i64) {
    var b: Buf(i64) = .empty
    var i = 0
    while (i < n) {
        a.push(&b, i * i)
        i = i + 1
    }
    return b
}

fn names(a: Allocator) map.HashMap(i64, str) {
    var m = map.HashMap(i64, str).init()
    m.put(a, 1, "one")
    m.put(a, 2, "two")
    return m
}

const SQUARES = comptime squares(@comptimeAllocator(), 5)
const NAMES = comptime names(@comptimeAllocator())

fn main(io: Io) void {
    io.print(@len(SQUARES), " ", SQUARES[4], " ", NAMES.get(2) orelse "?")
}
```

```egg
// error: E139
uses alloc

fn bytes(a: Allocator) Buf(u8) {
    return a.concat("a", "b")
}

const B = comptime bytes(@comptimeAllocator())

fn main(a: Allocator) void {
    a.free(B)
}
```

`examples/comptime.egg` is the tested version of this, with floats,
optionals and unions; `examples/comptime_static.egg` has static data:
buffers, a tree, a map, an owned struct, and a constant comptime code
reads.

## 15. Builtins

Builtins start with `@`; any other name is E112.

| Builtin | Meaning |
| --- | --- |
| `@len(x)` | length of an array, a slice, a `Buf` or a `str`, as `i64` |
| `@sizeOf(T)` | size of a value of type T in bytes, as `i64` |
| `@typeName(T)` | the type's name, as a `str` |
| `@hasDecl(T, "m")` | whether the type T declares the method m; only in an `if` condition, which it decides at compile time (section 14) |
| `@typeInfo(T)` | what the type T is, as a union known only when compiling: switch on it, keep it in a `const`, walk its fields with `inline for` (section 14) |
| `@field(v, name)` | `v.name`, for a name known when compiling (a literal or `f.name` from `@typeInfo`); on an enum type, its value of that name (section 14) |
| `@hasField(T, "f")` | whether the type T has the field f (a union's member, an enum's value); only in an `if` condition, as `@hasDecl` (section 14) |
| `@errorName(e)` | the name of the error `e: anyerror`, without `error.`, as a `str` (section 13) |
| `@panic(msg)` | ends the program: prints `egg panic: msg` (msg is text) and aborts, as a runtime panic does; its type is `noreturn` (section 5) |
| `@compileError("msg")` | E146 with that message wherever it is checked: everywhere except in a comptime `if` branch that is not chosen (section 14); msg must be a string literal |
| `@comptimeAllocator()` | the Allocator of comptime code: only inside a `comptime` expression (E158; section 14) |
| `@splat(v)` | an array with every element `v`; the array type comes from context (E115) |
| `@replace(&p, v)` | puts v in the place p and returns what was there (section 21) |
| `@take(&p)` | `@replace(&p, Buf(T).empty)` for a buffer place p (section 21) |
| `@swap(&xs, i, j)` | exchanges elements i and j of a buffer, array or inout slice (section 21) |
| `@forget(v)` | ends the owned struct v without running anything; only in the file that declares its type (section 21) |
| `@secureZero(&x)`, `@secureZero(&x[lo..hi])` | sets every byte of a place, or of a writable slice, to zero with stores the C compiler must keep, even when nothing reads the place again (where it may drop a plain assignment): for keys and other secrets, usually as `defer @secureZero(&key)`; the place must own nothing (E103: free a `Buf`, after zeroing its bytes with `&b[0..]`) |
| `@mulWide(a, b)` | the whole product of two `u64`, which can need 128 bits, as `[2]u64{ low, high }`: `a * b` is `low + high * 2^64`; for bignum and field arithmetic, whose limbs are then 64 bits (`*` panics past 64 bits and `*%` drops the high half) |
| `@floatBits(x)` | the IEEE 754 bits of an `f32` or `f64`, as a `u32` or `u64`: a float as a map key (where `-0.0` and `0.0` are two keys, and a NaN is one), or written out bit for bit |
| `@This()` | inside a struct or union: its own type |
| `@import("m.egg")` | another file as a module; only as `const m = @import(...)` at the top level (section 16, E129) |
| `@as(T, x)` | the number x as number type T; to an integer type it panics `integer cast out of range` (from an integer) or `float cast out of range` (from a float) if it does not fit (section 7) |

Builtins for pointers, which need `allow unsafe` (section 18):

| Builtin | Meaning |
| --- | --- |
| `@ptrAdd(p, n)` | p moved by n elements (`n: i64`, may be negative) |
| `@ptrCast(*U, p)` | the same address as a `*U` |
| `@intFromPtr(p)` | the address as a `usize` |
| `@ptrFromInt(*T, n)` | the address `n: usize` as a `*T` |
| `@strPtr(t)` | a `*u8` to the bytes of the text t, a `str`, `[]u8` or `Buf(u8)` (not 0-terminated; do not write through it) |
| `@bufPtr(b)` | a `*T` to the elements of the buffer `b: Buf(T)`, which may be written up to `@len(b)` |
| `@sliceFromPtr(p, n)` | the `n: i64` elements at `p: *T` as a `[]T`: an argument or a local slice only (E116); a negative n panics |

`@errno()`, the C library's `errno` on this thread as an `i32` (why the
last C call that failed did, section 20), needs `allow unsafe` too.

```egg
// expect: 7
// expect: 0 0
// expect: 5 0 0 5
uses io, alloc

fn main(io: Io, a: Allocator) void {
    var key: [32]u8 = @splat(7)
    defer @secureZero(&key)          // zeroed when main returns
    io.print(key[0])
    var pair = [2]i64{ 3, 4 }
    @secureZero(&pair)
    io.print(pair[0], " ", pair[1])
    var b = a.alloc(8, @as(u8, 5))
    defer a.free(b)
    @secureZero(&b[2..6])
    io.print(b[1], " ", b[2], " ", b[5], " ", b[6])
}
```

```egg
// expect: 1 18446744073709551614
// expect: 6 0
uses io

fn main(io: Io) void {
    const m: u64 = 18446744073709551615            // 2^64 - 1
    const w = @mulWide(m, m)                       // 2^128 - 2^65 + 1
    io.print(w[0], " ", w[1])
    const small = @mulWide(2, 3)
    io.print(small[0], " ", small[1])
}
```

v1's `@print` is gone: printing is io, so it is `io.print(x)` with the io
capability (section 17). `@print` is E112.

## 16. Modules

```
const shapes = @import("lib/shapes.egg")
```

imports another file, as a path relative to the importing file ending in
`.egg` (a missing file is E129). A string without `.egg` names a
**module** instead: `@import("std/math")` is `math.egg` of the standard
library (`"std/a/b"` is `a/b.egg` in it, and `"std"` alone is `std.egg`),
which ships with the compiler in `lib/std` (the `EGG_STD`
environment variable points elsewhere). The other module names are
**packages**, given to eggc as `--pkg NAME=DIR` (the package manager,
`clutch`, passes one per dependency): `@import("json")` is `DIR/json.egg`
and `@import("json/util")` is `DIR/util.egg`, as for `std`. The
packages given hold for the whole program: a package imports the
packages it needs by name from the same list, so every package that any
file imports must be given. Any other name is E129. A file import may
not leave its module's root, the directory of the root file for a
program, the library's directory for `std` and a package's directory for
it (E129); a file under a package's directory belongs to that package,
the innermost one when one package's directory holds another's. A module is a
self-contained tree, and reaches others only by name. The name, here
`shapes`, is local to the importing file and reaches the top-level names
of the imported one:

| Written | Means |
| --- | --- |
| `shapes.perimeter(r)` | a function |
| `shapes.Rect`, `shapes.Box(i64)` | a type, a type function's type |
| `shapes.Rect{ .w = 1, .h = 2 }` | a struct literal |
| `shapes.Kind.rect`, `shapes.Rect.square(3)` | an enum member, a function of a type |
| `shapes.biggest(i64, xs[0..])` | a generic function |

A name not declared by the module is E102 (function), E108 (type) or E122;
an import name used as a value is E129. Imported names are not visible
unqualified, and every top-level name is visible to importers (there is
no `pub` yet).

Each file is loaded once, however many files import it, so all importers
see the same types. Imports may form cycles. Diagnostics name the file
an error is in, and call imported things by the file's base name
(`shapes.perimeter`), whatever the import is called.

```
// lib/shapes.egg: declares no capabilities
const Rect = struct {
    w: i64
    h: i64

    fn area(self: Rect) i64 {
        return self.w * self.h
    }
}

// main.egg
uses io

const shapes = @import("lib/shapes.egg")

fn main(io: Io) void {
    io.print(shapes.Rect{ .w = 2, .h = 3 }.area())   // 6
}
```

`examples/modules.egg` and its `examples/lib/` files are the tested
version of this section.

## 17. Capabilities

A capability is something the core does not have: the standard streams,
command-line arguments, files, the network, threads and heap allocation
so far. A file declares the capabilities it needs on a `uses` line:

```
uses alloc, io
```

Naming an unknown capability, or one twice, is E128. Each capability comes
with a value type that is the only way to use it:

| Capability | Value | Methods |
| --- | --- | --- |
| `io` | `Io` | `io.print(x, ...)`: prints one or more values (integers, floats, `bool`, text, enums, `Addr`) one after another, with nothing between them, and then a newline, to standard output: `io.print(w, ": ", n)`; `io.eprint(x, ...)`: the same, to standard error, after everything printed before it; `io.read_line(a, &line) !bool`: replaces the `Buf(u8)` `line` with the next line of standard input, without its `\n` or `\r\n`, and returns false at the end of the input, with `line` empty (an empty line returns true; a last line without a line ending is a line); `io.read_line_max(a, &line, max) !bool`: the same, but a line of more than max bytes, not counting its line ending, fails with `error.LineTooLong`, and a negative max panics; `io.read_all(a) !Buf(u8)`: the rest of standard input, byte for byte. All three show what was printed before them first, need `uses alloc` too, and fail with `error.IoFailed` |
| `args` | `Args` | `args.len() i64`: how many arguments there are, counting the program's name; `args.get(i) str`: argument i, where 0 is the program's name and the first argument given is 1; an index out of range panics; `args.env(name) ?str`: the environment variable called name (text), or null when it is not set or name is empty or holds `=` or a 0 byte, or, on Windows, is not UTF-8. The environment is, like the arguments, what the program was started with, so it is the same `args` capability. On Windows each call keeps a UTF-8 copy of the value for the rest of the program, so read a variable once rather than in a loop |
| `net` | `Net` | `net.tcp_connect(host, port) !TcpConn`, `net.tcp_listen(host, port) !TcpListener`, `net.udp_bind(host, port) !UdpSocket`, `net.resolve(host, port) !Addr`, `net.poller() !Poller`: see below |
| `thread` | `Threads` | `threads.spawn(f, x, ...) Thread`: runs `f(x, ...)` on a new thread; `threads.channel(T, n) Receiver(T)`: a channel of T that holds up to n values (with 0, a sender waits for the receiver); see below |
| `fs` | `Fs` | `fs.read(a, path) !Buf(u8)`: the whole file; `fs.write(path, data) !void`: the file holds exactly the text `data`, replacing what it held; `fs.open(path) !Reader`, `fs.create(path) !Writer` (a new or emptied file), `fs.append(path) !Writer`: open files; `fs.open_dir(path) !DirReader`, `fs.make_dir(path) !void`, `fs.remove_file(path) !void`, `fs.remove_dir(path) !void`, `fs.rename(from, to) !void`, `fs.stat(path) !Stat`, `fs.real_path(a, path) !Buf(u8)`: directories and names; see below |
| `alloc` | `Allocator` | `a.concat(s, t, ...) Buf(u8)`: two or more texts, one after another (section 8); `a.leak(t) str`: a copy of the text t (a `str`, a `[]u8` or a `Buf(u8)`) that is never freed; `a.append_str(&b, s)`, `a.append_int(&b, n)`, `a.append_float(&b, x)`: text at the end of a `Buf(u8)`, section 8; `a.int_str(n) Buf(u8)`: the integer n in decimal; `a.float_str(x) Buf(u8)`: the float x as `io.print` writes it; `a.cstr(s) *u8`, `a.str_from_c(p) Buf(u8)`: C strings, section 20; `a.leak(v) *T`: for a value v that is not text, a pointer to a copy of it, never freed either (v must be storable and own nothing, so not a `Buf` or a struct holding one); `a.alloc(n, v) Buf(T)`, `a.free(b)`, `a.resize(&b, n, v)`, `a.push(&b, v)`, `a.pop(&b) ?T`: buffers, section 21 |

`fs` is separate from `io` so that a file's `uses` line says what it can
reach: a program that only prints cannot touch a file.

The clock and random bytes are not capabilities: reading them changes
nothing outside the program and reaches nothing in it, so any code may.
`std/time` has `time.now() i64`, the time in nanoseconds since 1970-01-01
UTC, from the system's clock, which may be set back, and
`time.monotonic() i64`, nanoseconds since an unspecified start, never
decreasing, for measuring how long something took; failing to read a
clock panics `cannot read the clock`. `std/rand` has `rand.fill(&b[lo..hi])`,
which replaces every byte of a writable `[]u8` (section 12) with bytes from
the system's cryptographic random source (`getentropy`, or
`BCryptGenRandom` on Windows): `&b[0..]` for a whole `Buf(u8)`, or
`&key[0..]` for an array, so a key never passes through a `Buf`; failing to
read them panics `cannot read random bytes`. Code that declares no
capability gives the same results on the same input only when it reads
neither.

```egg
// expect: true true
uses io

const time = @import("std/time")
const rand = @import("std/rand")

fn main(io: Io) void {
    const t0 = time.monotonic()
    var key: [32]u8 = @splat(0)
    rand.fill(&key[0..])
    var any = false
    for (key[0..]) |x| {
        any = any or x != 0
    }
    io.print(any, " ", time.monotonic() >= t0)
}
```

```egg
// expect: 5
uses alloc, fs, io

fn main(io: Io, files: Fs, a: Allocator) !void {
    try files.write("egg_spec_fs.txt", "hello")
    const text = try files.read(a, "egg_spec_fs.txt")
    defer a.free(text)
    io.print(@len(text))
}
```

A path and `data` are text (section 8), and a file is bytes: `fs.read` makes
no assumption about its encoding, and the `Buf(u8)` belongs to the caller
(section 21). `fs.read` uses `alloc` too, so its file declares both.
`fs.write` does not create directories, and a write that fails may leave the
file incomplete. A failure is one of these errors:

| Error | Means |
| --- | --- |
| `error.NotFound` | no such file, or a directory on the path is missing |
| `error.PermissionDenied` | the system refused access |
| `error.IsDirectory` | the path names a directory |
| `error.InvalidPath` | the path holds a 0 byte, is too long, or is not a name the system accepts (on Windows, a path that is not UTF-8) |
| `error.IoFailed` | anything else, such as a full disk |
| `error.AlreadyExists` | `make_dir` of a name that is taken |
| `error.NotEmpty` | `remove_dir` of a directory that holds something |
| `error.NotDirectory` | `remove_dir` or `open_dir` of something that is not a directory |

```egg
// fails: NotFound
uses alloc, fs

fn main(files: Fs, a: Allocator) !void {
    const text = try files.read(a, "/nonexistent/egg/file")
    a.free(text)
}
```

**Open files.** For a file read or written bit by bit, `fs.open`,
`fs.create` and `fs.append` return an owned value. Reading and writing are
two types, so using the wrong one is a compile error:

| Type | Methods |
| --- | --- |
| `Reader` | `r.read_line(a, &line) !bool`, `r.read_line_max(a, &line, max) !bool` and `r.read_all(a) !Buf(u8)`, as on `Io`; `r.read(a, &buf, n) !i64`: up to n bytes in place of what `buf` held, how many, and 0 at the end; `r.seek(pos) !void`: the next read starts at byte pos of the file (a negative pos panics; past the end, reads find the end); `r.close()` |
| `Writer` | `w.print(x, ...) !void`: as `io.print`; `w.write(text) !void`: the bytes, nothing added; `w.flush() !void`: sends what is buffered to the system; `w.close()` |

A `Reader` or `Writer` is owned, like an `owned struct` with no deinit: one
that is not closed on every path is E135, and one used after `close` is
E136. It can be held by an `owned struct` that closes it in its deinit, but
only `fs` makes one (E142), and its methods need `uses fs`.

A file or directory a program opens is closed in a child process that C
code it calls may start, once the child runs another program: it is
close-on-exec on Unix from the moment it is opened, and not inheritable on
Windows. A child made by `fork` alone, which runs no other program, still
shares it. Standard input, output and error are inherited.

`close` cannot fail, so it fits a `defer`. Writing is buffered, so a failure
such as a full disk may appear only when the buffer is sent: finish with
`try w.flush()`, or a failure in what is left is lost when `close` runs.
Reading with `read_line`, `read_line_max`, `read_all` or `read` needs `uses alloc` too, and
reads and writes fail with `error.IoFailed`; `open`, `create` and `append`
fail as `fs.read` does.

```egg
// expect: hello
// expect: done
uses alloc, fs, io

fn save(files: Fs) !void {
    const w = try files.create("egg_spec_note.txt")
    defer w.close()
    try w.print("hello")
    try w.flush()
}

fn main(io: Io, files: Fs, a: Allocator) !void {
    try save(files)
    const r = try files.open("egg_spec_note.txt")
    defer r.close()
    var line: Buf(u8) = .empty
    defer a.free(line)
    while (try r.read_line(a, &line)) {
        io.print(line)
    }
    io.print("done")
}
```

**Directories and names.** `fs.make_dir(path)` makes one directory, whose
parent must exist. Removing names the kind of thing removed:
`fs.remove_file` removes a file (a directory is `error.IsDirectory`) and
`fs.remove_dir` an empty directory (`error.NotEmpty` otherwise), so a
mistyped path cannot remove the wrong thing. A symbolic link to a file is removed
with `remove_file`, and what it points at stays. `fs.rename(from, to)`
moves a file or directory to a new name, replacing a file already called
`to`; whether a directory can replace another one depends on the system,
so give a directory a name that is free.

`fs.stat(path) !Stat` tells what a path names, following symbolic links. A
`Stat` is a plain value with three fields: `kind`, a `FileKind` (`.file`,
`.dir` or `.other`, such as a device), `size`, the bytes of a file (0
for anything else), and `modified`, when it was last written, in
nanoseconds since 1970-01-01 UTC as `time.now()` counts them (as finely as
the file system keeps it; a time before 1677-09-21T00:12:43.145224192Z or
after 2262-04-11T23:47:16.854775807Z, which an `i64` of nanoseconds cannot
hold, is the smallest or largest `i64`). `fs.real_path(a, path) !Buf(u8)` is the absolute path
with every symbolic link, `.` and `..` resolved, for checking that a path
stays inside a directory; it fails with `error.NotFound` unless the path
exists. `Stat`, `FileKind` and `DirReader` are names of the language, as
`Reader` is.

`fs.open_dir(path) !DirReader` lists a directory. Like a `Reader`, a
`DirReader` is owned and closed with `d.close()`. `d.next(a, &name) !bool`
replaces the `Buf(u8)` `name` with the next entry's name, without the
directory in front, and returns false after the last one. `.` and `..` are
left out, and the order is the system's: sort the names to get one. A
name created or removed while the listing runs may or may not be seen.
`next` needs `uses alloc` too and fails with `error.IoFailed`.

```egg
// expect: 2 entries, 7 bytes
uses alloc, fs, io

fn sizes(io: Io, files: Fs, a: Allocator, dir: str) !void {
    const d = try files.open_dir(dir)
    defer d.close()
    var name: Buf(u8) = .empty
    defer a.free(name)
    var n: i64 = 0
    var bytes: i64 = 0
    while (try d.next(a, &name)) {
        const path = a.concat(dir, "/", name)
        defer a.free(path)
        const st = try files.stat(path)
        if (st.kind == .file) {
            n = n + 1
            bytes = bytes + st.size
        }
    }
    io.print(n, " entries, ", bytes, " bytes")
}

fn main(io: Io, files: Fs, a: Allocator) !void {
    try files.make_dir("egg_spec_dir")
    try files.write("egg_spec_dir/a", "abc")
    try files.write("egg_spec_dir/b", "defg")
    try sizes(io, files, a, "egg_spec_dir")
    try files.remove_file("egg_spec_dir/a")
    try files.remove_file("egg_spec_dir/b")
    try files.remove_dir("egg_spec_dir")
}
```

**The network.** `host` is a name or an IPv4 or IPv6 address, and `port`
is 0 to 65535 (a panic otherwise); port 0 asks the system for a free one.
Everything blocks, so a server handles one connection
at a time, unless it hands each to a thread.

| Type | Methods |
| --- | --- |
| `TcpConn` | `c.read_line(a, &line) !bool`, `c.read_line_max(a, &line, max) !bool`, `c.read_all(a) !Buf(u8)`: as on `Io`, up to when the other side closes; `c.read(a, &buf, n) !i64`: what has arrived, up to n bytes, in place of what `buf` held, and 0 at the end; `c.write(text) !void`: all of it, at once; `c.set_timeout(ms) !void`; `c.peer_ip(a) !Buf(u8)`: the numeric IP address of the peer, without a DNS lookup; `c.clone() !TcpConn`: another handle to the same connection; `c.close()` |
| `TcpListener` | `l.accept() !TcpConn`: waits for the next connection; `l.port() i64`; `l.close()` |
| `UdpSocket` | `u.recv_from(a, &buf, n) !Addr`: the next datagram, in place of what `buf` held, and who sent it; what does not fit in n bytes is lost; `u.send_to(addr, data) !void`; `u.set_timeout(ms) !void`; `u.port() i64`; `u.close()` |
| `Addr` | `addr.port() i64`; `io.print` shows it, as `127.0.0.1:80` or `[::1]:80` |

`TcpConn`, `TcpListener` and `UdpSocket` are owned, like a `Reader`, and
only `Net` makes them, or `c.clone()` another `TcpConn`. A clone lets one
thread read a connection while another writes it: it starts with nothing
buffered (what the original had read ahead stays with it), the timeout is
the connection's and applies to both, and the connection closes when every
handle is closed. Calling a method on a connection or file that is not in a
variable, such as `(try c.clone()).write(s)`, is an error (E133), since
nothing would close it; `close` is the exception. `Addr` is a plain value, copied freely. `read_line`,
`read_line_max`, `read`, `read_all`, `recv_from` and `peer_ip` need `uses alloc` too.

Nothing is buffered on the way out, so there is no flush, and `close` cannot
fail. `set_timeout` bounds each later read and write (0 means none; negative
panics), not connecting or accepting.

| Error | Meaning |
| --- | --- |
| `error.HostNotFound` | the name is unknown or has no address, or holds a 0 byte |
| `error.ConnectionRefused` | nothing listens at that port |
| `error.ConnectionReset` | the other side went away |
| `error.AddressInUse` | something already holds that port |
| `error.TimedOut` | `set_timeout`'s time passed |
| `error.PermissionDenied` | the system refused, as for a low port |
| `error.IoFailed` | any other failure, such as a name server that does not answer |
| `error.LineTooLong` | `read_line_max` met a longer line. Its first bytes are gone and reading would go on inside it, so treat the input as bad |
| `error.Closed` | a `Poller` has no socket by that token (any more), or not of that kind |

A line from the network can be any length, so `read_line` lets the other
side use all the memory: use `read_line_max` for anything you do not trust.

The other side closing normally is not an error: `read` returns 0 and
`read_line` returns false.

### Many sockets on one thread: Poller

Every method above waits. A `Poller` serves many sockets from one thread
instead: it waits until some are ready, and then reads, writes and accepts
on them without waiting.

| Type | Methods |
| --- | --- |
| `Poller` | `p.add(conn, interest) !i64`: takes the `TcpConn` and returns its token; `p.add_listener(l) !i64`: takes the `TcpListener`; `p.want(t, interest) !void`: what to wait for on a connection; `p.remove(t) !TcpConn`: hands the connection back; `p.wait(a, &events, ms) !i64`: waits until some sockets are ready or ms milliseconds pass (-1: no limit, 0: does not wait; below -1 panics), and puts in `events` (a `Buf(PollEvent)`, in place of what it held) one event for each, and how many; `p.accept(t) !?TcpConn`: a connection waiting at listener t, or null if none is; `p.read(t, a, &buf, n) !?i64`: what has arrived, up to n bytes, in place of what `buf` held, and how much, or null if nothing has; with n above 0, a 0 is the end (an n of 0 reads nothing and returns 0); `p.write(t, text) !i64`: how much of text went out now, maybe none; `p.waker() !Waker`; `p.close()`: closes the poller and every socket in it |
| `Waker` | `w.wake()`: makes the poller's `wait` return now, with an event of token -1; `w.close()` |
| `PollEvent` | a plain struct: `token: i64`, `readable: bool`, `writable: bool`, `hangup: bool` (the other side closed or the socket failed) |
| `Interest` | an enum: `.read`, `.write`, `.read_write` |

The poller owns what is added to it, so the variable given to `add` cannot
be used after (E136), and a `Poller` and a `Waker` must be closed (E135),
as a `TcpConn`. Tokens count up from 1 and are not used again, so an event
for a socket removed while handling the same batch finds `error.Closed`.
A connection handed back by `remove`, and one `accept` gives, waits again
on every method; one added waits on none.

Readiness is level-triggered: a socket with something to read is reported
by every `wait` until it is read, so handling part of an event is not
missing it; bytes a connection had read ahead before it was added count as
something to read. A `Waker` can go to another thread (it is owned, and
moves as a `Sender` does); waking a poller that is closed does nothing.
One poller is for one thread at a time; serve more cores with a poller
each. Underneath: epoll on Linux, kqueue on macOS and the BSDs, `WSAPoll`
on Windows, `poll` elsewhere.

```egg
// An echo server on one thread, and a client of it.
// expect: hello
uses alloc, io, net

fn main(io: Io, net: Net, a: Allocator) !void {
    const p = try net.poller()
    defer p.close()
    const listener = try net.tcp_listen("127.0.0.1", 0)
    const port = listener.port()
    const lt = try p.add_listener(listener)
    const client = try net.tcp_connect("127.0.0.1", port)
    defer client.close()
    try client.set_timeout(5000)
    try client.write("hello\n")

    var events: Buf(PollEvent) = .empty
    defer a.free(events)
    var buf: Buf(u8) = .empty
    defer a.free(buf)
    // What has come of the line so far: a read may return part of it.
    var line_in: Buf(u8) = .empty
    defer a.free(line_in)
    var echoed = false
    while (!echoed) {
        _ = try p.wait(a, &events, 5000)
        var i = 0
        while (i < @len(events)) {
            const e = events[i]
            i = i + 1
            if (e.token == lt) {
                while (try p.accept(lt)) |c| {
                    _ = try p.add(c, .read)
                }
            } else if (try p.read(e.token, a, &buf, 4096)) |n| {
                if (n == 0) {
                    const gone = try p.remove(e.token)
                    gone.close()
                } else {
                    a.append_str(&line_in, buf)
                    if (@len(line_in) > 4096) {
                        // No line is that long: a client could send
                        // bytes forever. Let it go.
                        const gone = try p.remove(e.token)
                        gone.close()
                        echoed = true
                    } else if (line_in[@len(line_in) - 1] == '\n') {
                        // A write may send part: the rest goes out
                        // waiting, the connection taken back for it.
                        const sent = try p.write(e.token, line_in)
                        if (sent < @len(line_in)) {
                            const c = try p.remove(e.token)
                            defer c.close()
                            try c.write(line_in[sent..])
                        }
                        echoed = true
                    }
                }
            }
        }
    }
    var line: Buf(u8) = .empty
    defer a.free(line)
    if (try client.read_line(a, &line)) {
        io.print(line)
    }
}
```

```egg
// expect: 5
uses alloc, io, net

fn main(io: Io, net: Net, a: Allocator) !void {
    const server = try net.tcp_listen("127.0.0.1", 0)
    defer server.close()
    const client = try net.tcp_connect("127.0.0.1", server.port())
    defer client.close()
    const peer = try server.accept()
    defer peer.close()
    try client.write("hello")
    var buf: Buf(u8) = .empty
    defer a.free(buf)
    io.print(try peer.read(a, &buf, 16))
}
```

**Threads.** `threads.spawn(f, x, ...)` runs `f(x, ...)` at once on a new
system thread, for `f` a function returning `void`. It returns an owned
`Thread`, which must end with `t.join()`, which waits for it, or
`t.detach()`, which lets it run on; one that does neither is E135. When
`main` returns, the program ends, detached threads with it. A panic on any
thread ends the program, and so does failing to start a thread.

Nothing is shared but what is made to be. The arguments must be things a
thread can own: `f` takes owned values by `sink`, so they move to the new
thread, and plain values by copy. A parameter that would lend something to
it, `inout`, a slice or a plain owned value, is E148, as is a function that
returns a value. So two threads never reach the same memory, without
locks, except through a `Shared(T)`, which no thread can change, or an
`Atomic` (below). Capability values
are plain values, and `str`s never change, so both may be passed. Raw pointers
in an `allow unsafe` file are the exception: what they point at is not
checked.

One `print` is one line: lines of different threads do not mix.

**Channels.** A channel carries values between threads: `threads.channel(T,
n)` returns its `Receiver(T)`. With n of 0, `send` returns only once the value
has been received, so the two threads meet; a negative n panics (`a channel's
capacity cannot be negative`), and a negative literal is E103. Each
sender comes from it. Both ends are owned, and only `Threads` makes them.

| Type | Methods |
| --- | --- |
| `Receiver(T)` | `rx.recv() ?T`: the next value, waiting for one; null when every sender has closed and nothing is left; `rx.recv_timeout(ms) ?T`: the same, but waiting at most ms milliseconds, and null when none came in time (ms is an `i64`; 0 does not wait; a negative ms panics: `negative timeout`); `rx.sender() Sender(T)`; `rx.clone() Receiver(T)`; `rx.close()` |
| `Sender(T)` | `tx.send(v)`: takes v, waiting while the channel is full (and for the receiver, with n of 0); `tx.try_send(v) TrySend(T)`: the same without waiting, see below; `tx.clone() Sender(T)`; `tx.close()` |

`tx.try_send(v)` never waits: v goes to a receiver already waiting or
into the channel's room, or it comes back. Its result is a `TrySend(T)`,
a union of `.sent` (v went), `.full` with v (no room now, and with n of 0
no receiver waiting) and `.closed` with v (every `Receiver` has closed,
where `send` panics). A switch on it handles all three, and gets v back
whenever it did not go: a queue that drops what it has no room for, such
as one of spans or log lines, frees it there.

```
switch (tx.try_send(line)) {
    .sent => {}
    .full, .closed => |back| { ... }   // E127: one member per capture
}
```

`examples/channel_try_send.egg` is the tested version, with plain and
owned values, a channel with no room and one whose receivers closed.

A value sent moves, so an owned one still has one owner. Values from one
sender arrive in order. Threads waiting in `send` take their turns in the order
they came, and so do threads waiting in `recv` or `recv_timeout`: none can be
passed over forever. A waiting `select` stands in the same lines, each arm in
the line of its channel. A channel with no sender yet gives null, so make
the senders before receiving, and a thread that keeps a sender it never
closes makes `recv` wait forever.

A channel can have several receivers: each thread of a pool takes its own
`rx.clone()`, and each value goes to one of them, whichever is free. Values
from one sender still leave in order, but what the receivers then do with
them may finish in any order. To add up results, send them to one thread on a
second channel; threads share nothing else.

Owned values cannot be lost: closing the last `Receiver` of a channel that
still holds owned values panics (`a channel closed with values left in it`),
and sending once all its `Receiver`s are closed panics for any type (`send on
a closed channel`). Plain values left in a closed channel are dropped. Receive
until `recv` gives null. A channel cannot carry a `?T` or `!T` of an owned T (E133).

```egg
// expect: 3
uses alloc, io, thread

fn work(io: Io, a: Allocator, sink data: Buf(i64)) void {
    defer a.free(data)
    io.print(@len(data))
}

fn main(io: Io, a: Allocator, threads: Threads) void {
    const t = threads.spawn(work, io, a, a.alloc(3, 0))
    t.join()
}
```

```egg
// expect: 49
uses alloc, io, thread

fn square(sink tx: Sender(i64), n: i64) void {
    defer tx.close()
    tx.send(n * n)
}

fn main(io: Io, threads: Threads) void {
    const rx = threads.channel(i64, 1)
    defer rx.close()
    const t = threads.spawn(square, rx.sender(), 7)
    while (rx.recv()) |v| {
        io.print(v)
    }
    t.join()
}
```

```egg
// expect: 30
uses io, thread

fn double(sink jobs: Receiver(i64), sink out: Sender(i64)) void {
    defer jobs.close()
    defer out.close()
    while (jobs.recv()) |n| {
        out.send(n * 2)
    }
}

fn main(io: Io, threads: Threads) void {
    const jobs = threads.channel(i64, 4)
    const queue = jobs.sender()
    const results = threads.channel(i64, 4)
    defer results.close()
    const a = threads.spawn(double, jobs.clone(), results.sender())
    const b = threads.spawn(double, jobs, results.sender())
    var n = 1
    while (n <= 5) {
        queue.send(n)
        n = n + 1
    }
    queue.close()
    var total = 0
    while (results.recv()) |r| {
        total = total + r
    }
    a.join()
    b.join()
    io.print(total)
}
```

**Select.** `select` waits on several channels at once, then runs one arm:

```
select {
    jobs => |j| { ... }       // received j from the Receiver jobs
    done.send(n) => { ... }   // n went out on the Sender done
    timeout(100) => { ... }   // nothing could go within 100 ms
    closed => { ... }         // every channel received from is closed
}
```

It runs once, like `switch`: a loop goes around it, and `break` and
`continue` in an arm act on that loop. First the head of every arm is
evaluated, in order (each channel, each value to send, the milliseconds),
then it waits until some arm can go: a receive when a value is there, a
send when there is room. With n of 0 a send needs a receiver waiting: to
another select waiting to receive, the value is handed over at once; to a
thread waiting in `recv`, the select goes on once it has taken the value, as
with `send`. When several arms can go, each is as likely as any other (they are
tried in a random order); once it waits, the first of its arms to be served
goes. A channel whose senders have all closed and that is empty is skipped;
once every channel it receives from is like that, the `closed` arm runs. A
select of only receiving arms must have one, so a loop around it ends; beside
a sending arm it could never run, since a send goes out or panics (`send on a closed channel`). Without
`timeout`, a select waits for as long as it takes; `timeout(ms)` follows the
rules of `recv_timeout` (0 does not wait; a negative ms panics).

A receiving arm whose values are owned must name the value (`=> |v|`) and give
it away in the arm. A sent value moves only if its arm runs: in the other arms
it is still yours, so an owned one is sent from a variable or a field, and the
other arms give it away themselves (E134 otherwise). A head cannot `try`
(E153). Inside `select`'s braces, `timeout(...)` and `closed` name these arms.

```egg
// expect: 7
// expect: kept 2
uses alloc, io, thread

fn give(sink tx: Sender(i64)) void {
    defer tx.close()
    tx.send(7)
}

fn offer(io: Io, a: Allocator, tx: Sender(Buf(u8)), sink b: Buf(u8)) void {
    select {
        tx.send(b) => {
        }
        timeout(0) => {
            io.print("kept ", @len(b))
            a.free(b)
        }
    }
}

fn main(io: Io, a: Allocator, threads: Threads) void {
    const nums = threads.channel(i64, 0)
    defer nums.close()
    const t = threads.spawn(give, nums.sender())
    while (true) {
        select {
            nums => |n| {
                io.print(n)
            }
            closed => {
                break
            }
        }
    }
    t.join()
    const full = threads.channel(Buf(u8), 0)
    defer full.close()
    const tx = full.sender()
    defer tx.close()
    offer(io, a, tx, a.alloc(2, 0))
}
```

**Shared values.** As in Erlang, memory threads share is either never
changed or reached only through operations that cannot race; there are no
locks. `threads.share(v)` moves v into a `Shared(T)`, which every thread
holding one reads at once, without copying: `s.get()` lends its `T` for
the expression it is in, as a plain parameter is lent (index it, slice it,
read its fields, pass it to a plain parameter; moving it, writing to it,
passing it as `inout` or keeping it in a local borrow is E139, E002, E105
or E121). `s.copy(a)` is a `T` of the caller's own, every buffer in it
copied, to change or keep. `s.clone()` is another holder of the same
value, to send to another thread or move into one; `s.close()` ends a
holder, and the last one frees the value. `Shared(T)` is owned (E135 if
not closed), and T is any value type without an owned struct, a channel's
end, a file or socket (copying could not duplicate them) or a pointer
(E155). Use `get`; `copy` is for the value that will be changed.

**Atomics.** `threads.atomic(n)` is an `Atomic`: an `i64` every thread
holding one reads and changes in single steps. `x.load()` reads it,
`x.store(v)` writes it, `x.add(d)` adds d and returns the new value (an
overflow panics `integer overflow`, as `+` does: the value has wrapped by
then, but the program is ending), `x.swap(v)` writes v and returns the old
value, and `x.compare_swap(expected, v)` writes v if the value is
expected, and returns the old value either way, so a loop that retries
has the value to retry with. All are sequentially consistent. `x.clone()`
and `x.close()` hold and end it, as for a `Shared(T)`.

**Handles in containers.** A `Shared(T)` or an `Atomic` may be an element
of a `Buf` or an array, or a field of a struct, like a buffer: `a.free`
ends each one it reaches as `close` does. That only drops a holder; the
value behind it is freed by the last holder to go, whoever made it, not
by the `a.free` that dropped this one.

```egg
// expect: general 2 2
// expect: rooms 2, visits 2
uses alloc, io, thread

const Room = struct {
    name: Buf(u8)
    members: Buf(Buf(u8))
}

const Seat = struct {
    room: Shared(Room)
    visits: Atomic
}

fn main(io: Io, a: Allocator, threads: Threads) void {
    var members: Buf(Buf(u8)) = .empty
    a.push(&members, a.concat("ann", ""))
    a.push(&members, a.concat("bob", ""))
    const room = threads.share(Room{ .name = a.concat("general", ""), .members = members })
    const visits = threads.atomic(0)
    var seats: Buf(Seat) = .empty
    defer a.free(seats)                  // closes every handle in it
    a.push(&seats, Seat{ .room = room.clone(), .visits = visits.clone() })
    a.push(&seats, Seat{ .room = room, .visits = visits })
    for (seats) |seat| {
        _ = seat.visits.add(1)
    }
    io.print(seats[0].room.get().name, " ", @len(seats[1].room.get().members), " ", seats[0].visits.load())
    var rooms: Buf(Shared(Room)) = .empty
    a.push(&rooms, seats[0].room.clone())
    a.push(&rooms, seats[1].room.clone())
    io.print("rooms ", @len(rooms), ", visits ", seats[1].visits.load())
    a.free(rooms)                        // two holders fewer; seats still hold the room
}
```

**Concurrent maps.** `threads.map(K, V)` is a `ConcurrentMap(K, V)`, a
hash map that every thread holding one reads and changes at once, like
Erlang's ETS or Go's `sync.Map`. K is any key with a canonical form, as
for a `HashMap` (below; E157 otherwise): text (`str` or `Buf(u8)`, looked
up by any text), an integer, or a struct, array or union of keys. The
map keeps its own copy of each key, its canonical bytes, and `entries`
gives keys of the caller's own read back from them. V is what a
`Shared(V)` may hold (E155). A V that owns
nothing is kept in place and read as a copy: `m.get(k)` is a `?V`. Any
other V is kept as a `Shared(V)`: `m.get(k)` is a `?Shared(V)`, another
holder of the value, read with `get` without copying and closed when
done. Changing a value is putting a new one: whoever still holds the old
one reads it as it was, and keeps it alive until it closes it.

| Method | Does |
| --- | --- |
| `m.get(k)` | the value, or null |
| `m.put(a, k, v)` | v in for k; the value it replaces, or null |
| `m.put_new(a, k, v)` | v in, if k has none; whether it went in (if not, v is freed) |
| `m.take(k)` | k's value taken out, or null |
| `m.remove(k)` | k's value taken out and ended; whether there was one |
| `m.contains(k)`, `m.count()` | whether k has a value; how many pairs there are |
| `m.add(a, k, d)` | for a `ConcurrentMap(K, i64)`: d added to k's value (0 if new) in place; the sum (an overflow panics) |
| `m.put_if(a, k, expected, v)` | v in, if k's value is still expected; whether it went in (if not, v is freed: a retry builds a new one) |
| `m.remove_if(k, expected)` | k's value taken out and ended, if it is still expected |
| `m.entries(a)` | a `Buf(MapEntry(K, V))`: every pair, in the order the keys went in (a key put again keeps its place; one taken out and put back goes last), `e.key` (of the caller's own: text as a `Buf(u8)`, any other key a copy) and `e.val` as `get` gives it |
| `m.clone()`, `m.close()` | another holder; one fewer, the last freeing every value |

`expected` is what `get` gave, and is checked against the value k has
when `put_if` runs, not against what happened since. A value kept in
place (a number, `bool`, enum or `str`; E103 for others) is compared
with `==`: if another thread changed it and changed it back, it matches.
A `Shared(V)` is compared by identity, and no other value can take its
place while the caller holds it, so a match means no other put came in
between. Either way, on false, read again, build a new value and retry. No code of the program
runs while the map is locked: a read only copies a value or holds a
handle once more. The map is in shards, each a table behind its own lock
(as many as four per CPU, rounded up to a power of two), so threads
working on different keys seldom wait for each other; `count` and
`entries` go shard by shard, each as it was at one moment.

**Hashing.** A `ConcurrentMap` and a `std/map` `HashMap` hash their keys
with SipHash-1-3 under a key of their own: the first map a program makes
reads one from the system's random source, and each map derives its own
from it, so no one can choose keys that all land in one bucket and slow
the map down (HashDoS). Nothing a program can see depends on it: a
`ConcurrentMap`'s `entries` are in the order the pairs went in, removals
or not; a `HashMap`'s are too until its first `remove`, which moves the
last pair into the gap. The environment
variable `EGG_HASH_SEED` (a number) replaces the random key, to make a
run's internal layout repeat while debugging.

A key hashes and compares by its canonical bytes, so a struct, an enum, a
union or an array is a key with nothing to write: an integer is its
type's width of bytes, least significant first; a `bool` 0 or 1; an enum
member, or a union's live member, its index in 4 bytes (then the
member); text is its bytes, after its length in 8 bytes when it is part
of a larger key (so `{a: "ab", b: "c"}` and `{a: "a", b: "bc"}` are two
keys); a struct's fields and an array's elements come in order, and no
padding is read. Text inside a key is a `Buf(u8)`, which a map can copy.
A float is not a key (NaN is not equal to itself); key by
`@floatBits(x)`. Nor are pointers, handles or optionals (E157).

```egg
// expect: ann
// expect: put_if true, then false
// expect: 2 rooms, 4000 hits from 4 threads
uses alloc, io, thread

const Room = struct {
    name: Buf(u8)
    members: Buf(Buf(u8))
}

fn room(a: Allocator, name: []u8, who: []u8) Room {
    var members: Buf(Buf(u8)) = .empty
    a.push(&members, a.concat(who, ""))
    return Room{ .name = a.concat(name, ""), .members = members }
}

fn visit(a: Allocator, sink hits: ConcurrentMap(str, i64), sink done: Sender(i64)) void {
    defer done.close()
    var i = 0
    while (i < 1000) {
        _ = hits.add(a, "general", 1)
        i = i + 1
    }
    hits.close()
    done.send(1)
}

fn main(io: Io, a: Allocator, threads: Threads) void {
    const rooms = threads.map(Buf(u8), Room)
    defer rooms.close()
    _ = rooms.put_new(a, "general", room(a, "general", "ann"))
    _ = rooms.put_new(a, "random", room(a, "random", "bob"))
    const g = rooms.get("general") orelse return
    defer g.close()
    io.print(g.get().members[0])         // read in place
    // A change made from what was read goes in only if the value is still
    // that one: the same handle, so no other put came in between.
    const first = rooms.put_if(a, "general", g, room(a, "general", "cy"))
    const second = rooms.put_if(a, "general", g, room(a, "general", "dan"))
    io.print("put_if ", first, ", then ", second)
    const hits = threads.map(str, i64)
    defer hits.close()
    const done = threads.channel(i64, 4)
    defer done.close()
    var i = 0
    while (i < 4) {
        threads.spawn(visit, a, hits.clone(), done.sender()).detach()
        i = i + 1
    }
    var finished = 0
    while (done.recv()) |n| {
        finished = finished + n
    }
    const all = rooms.entries(a)
    defer a.free(all)                    // the keys, and a holder of each room
    io.print(@len(all), " rooms, ", hits.get("general") orelse 0, " hits from ", finished, " threads")
}
```

```egg
// expect: 4 readers saw 11 bytes
// expect: hello world 2
// expect: copy hello world!
// expect: 10
uses alloc, io, thread

const Post = struct {
    id: i64
    body: Buf(u8)
}

fn read(sink post: Shared(Post), sink seen: Atomic, sink done: Sender(i64)) void {
    defer done.close()
    done.send(@len(post.get().body))
    post.close()
    _ = seen.add(1)
    seen.close()
}

fn show(io: Io, p: Post) void {
    io.print(p.body, " ", p.id)
}

fn main(io: Io, a: Allocator, threads: Threads) void {
    const post = threads.share(Post{ .id = 2, .body = a.concat("hello", " world") })
    const seen = threads.atomic(0)
    const results = threads.channel(i64, 4)
    var i = 0
    while (i < 4) {
        threads.spawn(read, post.clone(), seen.clone(), results.sender()).detach()
        i = i + 1
    }
    var bytes = 0
    while (results.recv()) |n| {
        bytes = n
    }
    results.close()
    io.print(seen.load(), " readers saw ", bytes, " bytes")
    show(io, post.get())                 // lent, not copied
    var mine = post.copy(a)              // a Post of its own
    defer a.free(mine)
    a.append_str(&mine.body, "!")
    io.print("copy ", mine.body)
    post.close()
    // Doubled in a loop that retries: compare_swap gives the value to retry with.
    var cur = seen.load()
    while (true) {
        const old = seen.compare_swap(cur, cur * 2 + 2)
        if (old == cur) {
            break
        }
        cur = old
    }
    io.print(seen.load())
    seen.close()
}
```

```egg
// error: E139
uses alloc, io, thread

const Post = struct { id: i64, body: Buf(u8) }

fn main(io: Io, a: Allocator, threads: Threads) void {
    const post = threads.share(Post{ .id = 1, .body = a.concat("a", "b") })
    const p = post.get()                 // would take the body from every holder
    io.print(p.id)
    post.close()
}
```

```egg
// panic: integer overflow
uses thread

fn main(threads: Threads) void {
    const x = threads.atomic(9223372036854775807)
    _ = x.add(1)
    x.close()
}
```

Capability values cannot be created or compared. `main` receives them
from the runtime, and other code gets them as arguments; they may be
stored in locals and struct fields like any value.

**The check (E130).** A function *uses* a capability when it calls a
method of its value, or calls a function that uses it. The compiler
follows the call graph, across files and through generic instances, and
rejects a function whose file does not declare every capability it uses.
So a file without `uses io` cannot print, even with an `Io` it was given,
and even inside a generic function instantiated with `Io`: it can only
pass the value on. The error is reported where the capability enters the
file: at the method call, or at the call into another file.

```egg
// error: E130
fn main(io: Io) void {
    io.print(1)       // no `uses io`
}
```

String literals and what `a.leak` copies (a `str`, or a `*T` for a value
that is not text) live as long as the program: they are never freed, so nothing can use them after being
freed. Memory that is freed comes as a `Buf(T)`, whose owner the compiler
checks (section 21).

```egg
// expect: total: 42
// expect: -7
uses alloc, io

const Log = struct {
    io: Io
    a: Allocator

    fn show(self: Log, label: str, n: i64) void {
        const text = self.a.int_str(n)
        defer self.a.free(text)
        self.io.print(label, text)
    }
}

fn main(io: Io, a: Allocator) void {
    const log = Log{ .io = io, .a = a }
    log.show("total: ", 42)
    const text = a.int_str(-7)
    defer a.free(text)
    io.print(text)
}
```

`eggc` lists the capabilities a function uses when the language server
shows it (hover).

## 18. Pointers and allow unsafe

`*T` is the address of a `T`, or `null`. Pointer types can be written,
stored, passed, returned and compared with `==` anywhere, and `a.leak(v)`
makes one for a value v that is not text (a copy of v that is never freed;
text gives a `str` instead, section 8); `null` takes its pointer type from
context (E115 otherwise). *Using* a pointer needs the line

```
allow unsafe
```

in the file (anything else after `allow` is E131). Then:

| Written | Means |
| --- | --- |
| `&place` | the address of a `var` or an `inout` parameter, or of its field or element (a `const` is E105), where a pointer is expected: `const p: *T = &x`, a `*T` argument (without the type, `const r = &x` is a borrow, section 12) |
| `p.*` | the `T` that p points to; also a place: `p.* = v`, `p.*.x = v` |
| `@ptrAdd`, `@ptrCast`, `@intFromPtr`, `@ptrFromInt`, `@strPtr`, `@bufPtr`, `@sliceFromPtr` | section 15 |
| `extern fn` | section 20 |
| `@errno()` | why the last C call that failed did (`errno`), section 20 |

Without `allow unsafe` these are E131 (and `&x` outside an inout argument
stays E121; a borrow is allowed everywhere). The compiler cannot check what pointers point to: a pointer
can outlive the variable it points into, and `@ptrAdd` can leave the
object. The one check is that `p.*` on `null` panics with
`null pointer dereference`. Nor can it see a pointer into a value passed
as `inout`: while the call runs, the inout parameter must be the only way
to that value, so reading or writing it through a pointer taken earlier
is undefined.

`allow unsafe` is local to its file: a file that imports an unsafe module
does not need it, so an unsafe module can offer a safe API. Unlike a
capability, it does not travel along the call graph. The language server
marks functions of an unsafe file in hover.

```egg
// expect: 6
// expect: 42
uses io, alloc
allow unsafe

const Node = struct {
    value: i64
    next: *Node
}

fn sum(list: *Node) i64 {
    var total = 0
    var p = list
    while (p != null) {
        total = total + p.*.value
        p = p.*.next
    }
    return total
}

fn bump(p: *i64) void {
    p.* = p.* + 1
}

fn main(io: Io, a: Allocator) void {
    var list: *Node = null
    list = a.leak(Node{ .value = 1, .next = list })
    list = a.leak(Node{ .value = 5, .next = list })
    io.print(sum(list))
    var x = 41
    bump(&x)
    io.print(x)
}
```

```egg
// error: E131
uses io, alloc

fn main(io: Io, a: Allocator) void {
    const p = a.leak(5)    // fine: making a pointer is safe
    io.print(p.*)           // reading through it is not
}
```

## 19. Function values

A function's name, used without calling it, is a value of type
`fn(T, U) R` (its parameter and result types). It can be stored, passed,
returned, compared with `==`, and called: `f(x)` for a local or parameter
`f`, `s.f(x)` for a field. A generic function is not a value (E103). A
closure is a function value that uses the locals around it (below).

A parameter's mode is part of the type: a function taking `inout b: Buf(u8)`
has type `fn(inout Buf(u8)) void`, and one taking `sink b: Buf(u8)` has type
`fn(sink Buf(u8)) void`. These are different types from `fn(Buf(u8)) void`,
so a function fits only where its modes are expected (E103). A call through
a function value follows the same rules as a direct call: `f(&b)` for inout,
and `f(b)` moves `b` into a `sink` parameter. The check takes such a call to
change everything it is given as inout. An `extern fn` cannot take a function
type with modes (E132), and `sink` on a type that owns nothing is E145, as
in a function (but for a function type, below).

```egg
// expect: 8
// expect: 15
uses io

const Op = struct {
    run: fn(i64, i64) i64
}

fn add(a: i64, b: i64) i64 {
    return a + b
}

fn mul(a: i64, b: i64) i64 {
    return a * b
}

fn twice(f: fn(i64, i64) i64, x: i64) i64 {
    return f(x, x)
}

fn main(io: Io) void {
    io.print(twice(add, 4))
    const op = Op{ .run = mul }
    io.print(op.run(3, 5))
}
```

A function a type declares is a value too, written with the type's name:
`Parser.at_two`, `Box(i64).get`. Its type is the function's as
declared, so a method's `self` is its first parameter, with its mode:
`fn at_two(inout self: Parser) bool` gives a `fn(inout Parser) bool`,
and `p.at_two()` is `Parser.at_two(&p)` written as a method call.
A function without `self` (`Point.origin`) is one like any other. As with
Zig's `T.f` and Rust's `T::f`, nothing is bound: the value takes the
receiver as an argument, so `p.at_two` without a call is not a value
(write a closure, `fn() bool { return p.at_two() }`). A member of an
enum or union is its member, not a function of that name.

```egg
// expect: true 1
// expect: 12 5
uses io

const Parser = struct {
    pos: i64

    fn next_token(inout self: Parser) i64 {
        self.pos = self.pos + 1
        return self.pos
    }

    fn at_two(inout self: Parser) bool {
        return self.next_token() == 2
    }

    fn plus(self: Parser, n: i64) i64 {
        return self.pos + n
    }

    // Runs callback, then puts the position back.
    fn look_ahead(inout self: Parser, callback: fn(inout Parser) bool) bool {
        const saved = self.pos
        const result = callback(&self)
        self.pos = saved
        return result
    }
}

fn apply(f: fn(Parser, i64) i64, p: Parser) i64 {
    return f(p, 10)
}

fn main(io: Io) void {
    var p = Parser{ .pos = 1 }
    io.print(p.look_ahead(Parser.at_two), " ", p.pos)
    const next = Parser.next_token
    _ = next(&p)
    io.print(apply(Parser.plus, p), " ", next(&p) + 2)
}
```

For the capability check, taking a function as a value counts as calling
it: the function that takes it uses what it uses. Whoever receives the
value may call it, as whoever receives an `Io` may print: a module without
`uses io` can call a printing function it was handed, but cannot make one.

### Closures

`fn(x: T) R { ... }` in an expression is a **closure**: a function written
where it is used, whose body uses the variables around it as places. It
reads them as they are when it runs and may assign them, as Go's function
literals do; `return` returns from the closure. It may take `inout` and
`sink` parameters, not `comptime` ones (E125), and does not return a
slice (E116).

A closure is second-class, as a slice is (E116): it is called, passed to a
function parameter, or named by a local `const`, and nothing else, so it
never outlives the variables it uses. A **function parameter borrows its
function**, which may be a closure: the function calls it or passes it on
to another function parameter, but cannot store or return it. A parameter
that keeps the function it is given is `sink f: fn(T) R`, and takes a named
function only. A named function goes anywhere a closure does.

The variables a closure uses are checked where it is used, made, called or
passed on: an owned one must still be owned there, and one it changes is
changed there, as by an inout argument, so the closure cannot grow a
buffer a `for` loop is iterating or a slice is viewing (E137, E149). One
that only writes plain elements may run inside a loop over them, as the
same write may, but not while a slice of them is used later (E149). No other argument of the same call may be a
variable it changes, nor one passed as inout be a variable it uses or that
a slice it uses views (E117). A closure that calls another uses what that
one uses. Inside the
closure an owned variable from outside is borrowed: it may be changed in
place (`a.push(&xs, v)`), not moved or freed (E139).

```egg
// expect: 2 15
// expect: 3 30 50
// expect: true 6
uses io, alloc

fn count_if(xs: []i64, f: fn(i64) bool) i64 {
    var n: i64 = 0
    for (xs) |x| {
        if (f(x)) {
            n = n + 1
        }
    }
    return n
}

fn each(xs: []i64, f: fn(i64) void) void {
    for (xs) |x| {
        f(x)
    }
}

fn some(comptime T: type, xs: []T, f: fn(T) bool) bool {
    for (xs) |x| {
        if (f(x)) {
            return true
        }
    }
    return false
}

fn main(io: Io, a: Allocator) void {
    const xs = [5]i64{ 1, 2, 3, 4, 5 }
    const limit: i64 = 3
    var total: i64 = 0
    each(xs[0..], fn(x: i64) void {
        total = total + x
    })
    io.print(count_if(xs[0..], fn(x: i64) bool {
        return x > limit
    }), " ", total)
    var odd: Buf(i64) = .empty
    defer a.free(odd)
    each(xs[0..], fn(x: i64) void {
        if (x % 2 == 1) {
            a.push(&odd, x * 10)
        }
    })
    io.print(@len(odd), " ", odd[1], " ", odd[2])
    const big = fn(x: i64) bool {
        return x > 5
    }
    io.print(some(i64, xs[0..], fn(x: i64) bool {
        return x == 4
    }), " ", count_if(xs[0..], big) + 6)
}
```

```egg
// error: E116
fn keep(f: fn(i64) bool) fn(i64) bool {
    return f
}

fn main() i64 {
    return 0
}
```

## 20. extern fn

In an `allow unsafe` file,

```
extern fn toupper(c: i32) i32
extern fn write(fd: i32, buf: *u8, n: usize) i64 uses io
```

declares a C function, called by its own name. It has no body. Its
parameters and result are C types: integers, floats, `bool`, pointers to C
types, function types taking and giving C types, and extern structs (the
result may also be `void`), so the C types are exact; anything else, an
`inout` parameter, a C keyword, `main` (the generated entry point), a
name the C headers the generated code includes already declare
(functions such as `puts` and `malloc`, macros such as `NULL` and
`INT8_MAX`, types such as `size_t` and `int8_t`), a name C reserves
(`_X`, `__x`), or a name starting with a prefix the generated code uses
(`egg_`, `fn_`, ...) is E132. So is declaring the same C function twice
with different types. Declaring it twice with the same types is fine;
each declaration's `uses` is checked against its own file.

C can do anything, so the declaration says which capabilities the
function uses after `uses`, and calling it uses them (E130 if its file
does not declare them). Whoever writes the declaration is responsible for
it being true.

```egg
// expect: 65
uses io
allow unsafe

extern fn toupper(c: i32) i32

fn main(io: Io) void {
    io.print(toupper(97))
}
```

C strings end in a 0 byte; a `str` has a length instead and no 0. Two
`Allocator` methods convert, copying:
`a.cstr(s) *u8` is s followed by a 0 (C sees s up to its first 0 byte), in
memory that is never freed,
and `a.str_from_c(p) Buf(u8)` is the bytes at p up to the first 0. Making a
pointer is safe, but `a.str_from_c` reads through one, so it needs
`allow unsafe` (E131); on `null` it panics `null pointer dereference`.
Where a C function takes a pointer and a length, `@strPtr(t)` and
`@len(t)` pass text without copying: a `str`, a `[]u8` or a `Buf(u8)`. For
a C string that is freed, end the text with a 0 yourself,
`a.concat(s, "\0")`, and pass `@strPtr` of that `Buf(u8)`. Where C fills
memory, give it `@bufPtr(b)` of a buffer made long enough first, as
`a.alloc(n, 0)`. Where C hands back a pointer and a length,
`@sliceFromPtr(p, n)` (n an `i64`) lets the rest of the function read them as a slice,
without copying: as an argument (`a.append_str(&out, @sliceFromPtr(p, n))`
copies them into a buffer) or as a local slice `const s =
@sliceFromPtr(p, n)`. Nothing checks how long C keeps the memory valid. `@strPtr` and `@bufPtr`
borrow a buffer as `@len` does: it must be a variable or part of one, not a
temporary (E133), and since C may write through `@bufPtr(b)`, no local slice
of b may be used after it (E149). The pointer itself is not tracked: freeing
or resizing the buffer while C still holds it is the unsafe file's
responsibility.

```egg
// expect: HELLO
uses io, alloc
allow unsafe

extern fn toupper(c: i32) i32

fn main(io: Io, a: Allocator) void {
    const p = a.cstr("hello")
    var i = 0
    while (@ptrAdd(p, i).* != 0) {
        const c = @ptrAdd(p, i)
        c.* = @as(u8, toupper(@as(i32, c.*)))
        i = i + 1
    }
    const up = a.str_from_c(p)
    defer a.free(up)
    io.print(up)
}
```

Most C functions say they failed by what they return (-1, `NULL`) and
why in `errno`, which `@errno()` reads, as an `i32`: `ENOENT` (2) for a
path that is not there, and so on, the numbers being the system's. Read
it right after the call that failed: any later C call, eggc's own
included, may change it, and a call that succeeds need not clear it. It
is per thread, as `errno` is.

```egg
// expect: -1 2
uses io, alloc
allow unsafe

extern fn chdir(path: *u8) i32

fn main(io: Io, a: Allocator) void {
    const r = chdir(a.cstr("/no/such/directory"))
    const e = @errno()
    io.print(r, " ", e)
}
```

A C function outside the C library is linked with `link`, also only in
an `allow unsafe` file:

```
allow unsafe
link "sqlite3"

extern fn sqlite3_libversion_number() i32
```

`eggc build` and `eggc run` pass `-lsqlite3` to the C compiler for every
`link` in every file the program loads, so a program that imports a
module wrapping a library links it without saying so. The name is what
follows `-l`: letters, digits and `_ . + -`, not starting with `.`, `+`
or `-` (E138). eggc's own `-l LIB` links one more library, and `-L DIR`
tells the C compiler where to look.

A struct C knows is declared `extern struct`:

```
allow unsafe

const Timespec = extern struct { sec: i64, nsec: i64 }

extern fn clock_gettime(clock: i32, ts: *Timespec) i32
```

Its fields are C types (integers, floats, `bool`, pointers to C types,
function types, arrays of C types and other extern structs; anything else
is E154), in the order written, so the C compiler lays it out as it lays
out the C library's struct with the same fields. An extern fn takes and
returns one by value, as C does, or by pointer. A plain struct does not
cross into C, by value or behind a pointer (E132): it may hold `str`,
slices or buffers, which C cannot read, and Egg keeps its layout to
itself. In Egg code an extern struct is a struct like any other, with
methods; only an argument larger than 16 bytes differs, going by value
where a plain struct would go by pointer, so a function C calls through a
function value receives it as C passes it.

```egg
// expect: 3
uses io

const Point = extern struct {
    x: i32,
    y: i32,

    fn sum(self: Point) i32 {
        return self.x + self.y
    }
}

fn main(io: Io) void {
    io.print(Point{ .x = 1, .y = 2 }.sum())
}
```

## 21. Buffers, ownership and defer

`Buf(T)` is a buffer of T on the heap, with a length fixed until it is
resized. `a.alloc(n, v)` makes one holding n copies of v (T is v's type,
or the element type the context expects); `a.free(b)` frees it (E103
for a value that owns nothing, except in a generic instance, where
freeing a storable value that owns nothing does nothing, so one generic container
serves owned and plain values alike);
`a.resize(&b, n, v)` changes its length to n, filling new elements with v.
A negative length panics with `negative buffer length`. `a.push(&b, v)`
moves v in at the end (a buffer has a capacity: a push onto a full one
raises it to 4 if it is below 2, and doubles it otherwise, so a push costs
amortized O(1)), and `a.pop(&b)` moves the last element out as a
`?T` (`null` when b is empty); a pushed value is not copied, so it may be
an owned one. A `Buf(?U)` pops a `??U`, unwrapped with two orelses, the
outer one for an empty buffer: `(a.pop(&b) orelse 0) orelse -1`. These
three work only on a `Buf` (E103).

A buffer is used like an array: `b[i]` (bounds-checked; `b[i] = v` needs
a `var` or an `inout` parameter), `@len(b)`, `for (b)`, and `b[lo..hi]`,
a slice of it. These **borrow** it, and so does passing it to a plain
parameter. Everything else **moves** it: assigning it, passing it to a
`sink` parameter, returning it, `a.free(b)` and `a.push(&bs, b)`.

**Borrowed and sink parameters.** A plain parameter of an owned type
borrows the caller's value for the call: the function may read it, index
it, slice it, loop over it, copy plain fields out of it and pass it on to
another plain parameter, but not move any of it (free it, return it,
assign it, pass it to `sink`, `@forget` it; E144), and it does not have to
give it away. Like a slice, a borrow cannot outlive the call. A `sink`
parameter takes the value over: the caller's variable is moved, and the
function must give it away on every path (E135). The call is written the
same either way, `f(b)`. One value may be borrowed by several arguments
of a call; it may not be both borrowed and passed as `inout` (E117), and
a value moved into a `sink` parameter may not appear in another argument.
A borrowed temporary would never be freed, so `count(a.alloc(2, 0))` is
E133 unless `count` takes it by `sink`; `.empty` may be borrowed. A
function value follows the modes in its type (section 19).

```egg
// expect: 3
// expect: 3
uses alloc, io

fn count(b: Buf(i64)) i64 {
    return @len(b)
}

fn eat(a: Allocator, sink b: Buf(i64)) void {
    a.free(b)
}

fn main(io: Io, a: Allocator) void {
    const b = a.alloc(3, 0)
    io.print(count(b))       // borrowed: b is still owned here
    io.print(count(b))
    eat(a, b)                 // moved
}
```

```egg
// error: E144
uses alloc

fn eat(a: Allocator, b: Buf(i64)) void {
    a.free(b)                 // b is only borrowed: declare it sink b
}

fn main(a: Allocator) void {
    const b = a.alloc(3, 0)
    eat(a, b)
    a.free(b)
}
```

**Each buffer has one owner.** A move hands it on, and the variable it
came from owns nothing until it is assigned a new buffer. The compiler
follows every path through each function and checks:

- a variable is not used after its buffer was moved (E136), so nothing is
  used after being freed and nothing is freed twice;
- every buffer is moved before its owner goes away: at the end of its
  block, at a return, break or continue, and where a `try` returns an
  error; and a variable that still owns one is not assigned another
  (E135). So nothing leaks. An `inout` buffer parameter belongs to the
  caller, so it must own a buffer whenever the function returns. A buffer
  moved into a struct or array literal, or into a `sink` argument, belongs
  to what is being made until it is made, so a later `try` in the same
  literal or call, or a `catch` or `orelse` there that leaves, would lose
  it (E135): in `V{ .a = try make(a), .b = try make(a) }`, compute the
  parts into locals first;
- paths that join agree on what was moved (after an `if`, a `switch`, a
  `catch`, the right side of `and`/`or`), and an iteration of a loop
  leaves each buffer from outside it as it found it (E134);
- while `for (b)` iterates over a buffer, the body may change its
  elements but not move, reassign or resize it (E137). It may pass `b`,
  or a struct holding it, as `inout` to a function that cannot move,
  reassign or resize `b` either: the compiler sums up, for each function,
  which parts of its `inout` parameters it may change, directly or
  through the functions it calls, so `s.bump()` inside `for (s.items)`
  is fine when `bump` only changes `s.hits`. An `Allocator` method is
  always taken to resize what it is given, so `a.push(&b, x)` in the
  loop stays E137.

An owned value moved into a call may not appear in another argument of it
(E117), so a slice of it cannot outlive it. Owned values cannot be compared
or printed, except a `Buf(u8)`, which is text (section 8).

**Owned structs and containers.** A struct with a `Buf` field, an array of
buffers and a buffer of buffers are owned too: they move like a buffer,
and `a.free(v)` frees everything they hold, the elements of an array or
buffer in order and a struct's fields last declared first (they may
depend on earlier ones). A `!T` or `?T` of one
must be unwrapped right away (`try`, `catch`, `orelse`), so it cannot be a
field or a union member; an owned value cannot be a pointer's target (E133). Borrowing from a temporary, as in
`@len(make(a))` or `make_list(a).len`, is E133 too: nothing could free it.

The fields of a struct variable are followed one by one. Moving `v.data`
(freeing it, passing it on) leaves `v` **partly moved**: its other fields
can still be used, but `v` as a whole cannot (E136) until `v.data = ...`
gives it a buffer again. When `v` goes away, every buffer field must have
been moved (E135). An `inout` struct parameter must own all its buffers
again when the function returns, so a method `fn push(inout self: List,
...)` may resize `self.data` in place.

Elements of arrays and buffers are not followed: `xs[i]` can be borrowed
(`xs[i][j]`, `@len(xs[i])`, `xs[i].len`, `&xs[i]`), but moving it out or
assigning over it is E139. Elements are swapped instead:

- `Buf(T).empty` (or `.empty` where the type is known) is a buffer with no
  elements, which owns no memory and costs nothing to free;
- `@swap(&xs, i, j)` exchanges two elements of a buffer, an array or an
  inout slice, so it needs no value to leave behind and works on any
  element type: this is how `std/sort` reorders elements that own buffers.
  Each index is checked (`index out of bounds`), and `i == j` changes
  nothing. The container must be writable, as for `xs[i] = v`.
- `@replace(&p, v)` puts `v` in the place `p` and returns what was there;
  `@take(&p)` is `@replace(&p, Buf(T).empty)` for a buffer place. The
  place is found first, then the value is computed. The value may not
  mention the place's variable at all, not even another field of it
  (E117): `@replace(&v.data, v.len)` is rejected, unlike the field-by-field
  rule for `inout` arguments.

`a.alloc`, `a.resize` and `@splat` copy their fill value, so for owned
elements it must be made of `.empty` buffers (E140): `a.alloc(n,
Buf(u8).empty)`, `List{ .data = .empty, .len = 0 }`. An array literal
moves each element in, as a struct literal moves its fields:
`[_]Buf(u8){ first, second }` takes both over, and
`[2]Buf(i64){ .empty, .empty }` owns nothing yet. Shrinking a buffer of
buffers with `a.resize` frees the elements cut off. While `for (xs) |x|`
iterates over owned elements, `x` only borrows each one (moving it is
E139), and the body may not swap elements of `xs` (E137).

**Owned unions.** A union with an owned member (a buffer, an owned
struct, or a value holding one) is owned too, and moves like a buffer.
Building one (`Msg{ .text = b }`) moves the payload in; a member without a
payload owns nothing (`.ping`, which may also fill `a.alloc`). `a.free(m)`
frees the payload of the member that is live. Only that member is live, so
the union is followed as one value: it is moved whole or not at all.

A `switch` over an owned union reads it from a place, or takes one a
call has just made (`switch (tx.try_send(v))`, `switch (@replace(&xs[i],
.ping))`) when each member whose payload is owned has an arm of its own
that captures it: that arm owns the capture and gives it away (E135).
An element is a place, not such a result: its buffer still owns the
payload, so a capture of it only borrows (E139 to move it). A payload an arm
leaves uncaptured (an `else`, `|_|`, or an arm for several members) would
stay in the temporary and never be freed: E133. Each capture borrows the payload, unless its arm moves the capture
or any part of it: then that arm **takes the payload out**, which moves
the union, and the capture is owned there and must be given away like any
local (E135). An arm for members that own nothing has nothing to free, so
it agrees with the others either way; arms whose payload is owned must
agree with each other (E134): all take it out, or none does. After the
switch the union is moved if the arms took it out, and owned (to free or
pass on) otherwise. A union that cannot be moved here, such as a plain
parameter or an element of a buffer, only lends its payload: moving the
capture is E139.

```egg
// expect: hello
// expect: 5
// expect: 3
uses alloc, io

const Msg = union(enum) {
    text: Buf(u8)
    nums: Buf(i64)
    ping

    fn show(self: Msg, io: Io) void {
        switch (self) {
            .text => |t| {
                io.print(t)                // borrowed
            }
            .nums => |n| {
                io.print(@len(n))
            }
            .ping => {
                io.print("ping")
            }
        }
    }
}

// Takes the payload out: m is moved by the arms that move their capture.
fn size(a: Allocator, sink m: Msg) i64 {
    switch (m) {
        .text => |t| {
            const n = @len(t)
            a.free(t)
            return n
        }
        .nums => |n| {
            const k = @len(n)
            a.free(n)
            return k
        }
        .ping => {
            return 0                       // nothing to free
        }
    }
}

fn main(io: Io, a: Allocator) void {
    const m = Msg{ .text = a.concat("hel", "lo") }
    m.show(io)
    io.print(size(a, m))
    var box: Buf(Msg) = .empty
    defer a.free(box)                      // frees each live payload
    a.push(&box, Msg{ .nums = a.alloc(3, 0) })
    a.push(&box, .ping)
    const first = size(a, a.pop(&box) orelse .ping)
    io.print(first + size(a, a.pop(&box) orelse .ping))
}
```

```egg
// error: E134
uses alloc, io

const Msg = union(enum) { text: Buf(u8), nums: Buf(i64), ping }

fn main(io: Io, a: Allocator) void {
    const m = Msg{ .text = a.concat("a", "b") }
    switch (m) {
        .text => |t| {
            a.free(t)                      // takes m's payload out
        }
        .nums => |n| {
            io.print(@len(n))              // but this arm keeps it
        }
        .ping => {}
    }
}
```

**Owned structs.** `const Db = owned struct { ... }` declares a struct
that is owned for itself, with or without buffers: a resource such as an
open file or a database handle, which must be released exactly once. It
moves like a buffer, so a copy cannot release it again (E136), and it
must be given away on every path (E135, E134). Only the file that
declares it may build one (`Db{ ... }`) or end one with `@forget(v)`, which
runs nothing (E142); everywhere else a value comes from that file's
functions and ends by being passed to one that takes it by `sink`, such
as `fn close(sink self: Db) void { ...; @forget(self) }`. Methods that only
read it take `self`, methods that change it `inout self`; only its file
may change its fields (assign them,
pass them as `inout`, `@replace` them; E142), though any file may read
them. `@forget` ends only the struct itself: buffers in its fields must
still be freed, and it needs a variable or a field of one, not a
temporary (E133).

An owned struct may have a **deinit**: `fn deinit(sink self: T) void`,
or `fn deinit(sink self: T, a: Allocator) void` (E143 for any other
shape). It is
what `a.free` calls to end one, so it must end everything the struct
holds, and a struct holding owned structs ends each by its deinit. Only
with a deinit may an owned struct, or something holding one, be freed
with `a.free` or be an element of an array or a `Buf` (E141). Neither
`a.alloc`, `a.resize` nor `@splat` can copy one into elements (E140):
fill a `Buf` with `a.push`. A deinit is never called on its own: a local
must still be ended explicitly (E135), with `x.deinit()` (`x.deinit(a)`
for the form that takes an allocator) or any other `sink self` method.

A struct holding an owned struct is owned, and is followed field by
field as above.

```egg
// expect: open 1
// expect: 101
// expect: closed 1
uses io

const File = owned struct {
    fd: i64

    fn write(inout self: File, io: Io, n: i64) void {
        io.print(100 * self.fd + n)
    }

    fn close(sink self: File, io: Io) void {
        io.print("closed 1")
        @forget(self)
    }
}

fn open(io: Io) File {
    io.print("open 1")
    return File{ .fd = 1 }
}

fn main(io: Io) void {
    var f = open(io)
    defer f.close(io)
    f.write(io, 1)
}
```

```egg
// error: E135
uses io

const File = owned struct {
    fd: i64

    fn close(sink self: File) void {
        @forget(self)
    }
}

fn main(io: Io) void {
    const f = File{ .fd = 1 }
    io.print(f.fd)          // f is never closed
}
```

```egg
// expect: 2
// expect: 1
// expect: 2
uses alloc, io

const Conn = owned struct {
    id: i64

    fn deinit(sink self: Conn) void {
        @forget(self)
    }
}

fn open(id: i64) Conn {
    return Conn{ .id = id }
}

fn main(io: Io, a: Allocator) void {
    var pool: Buf(Conn) = .empty
    defer a.free(pool)               // deinit on each one left
    a.push(&pool, open(1))
    a.push(&pool, open(2))
    io.print(@len(pool))
    const c = a.pop(&pool) orelse return
    io.print(@len(pool))
    io.print(c.id)
    c.deinit()
}
```

**defer.** `defer e` runs the void expression `e` when its block is left,
however that happens: at its end, at `return` (after the value is
computed), `break`, `continue`, or a `try` that returns an error. Several
run last first. `errdefer e`, only in a function returning `!T`, runs only
when the function returns an error. Neither may contain `try` (E118). The
ownership check counts what they do at every way out, so
`defer a.free(b)` right after making b frees it exactly once.

```egg
// expect: 10
// expect: 20
// expect: 5
uses alloc, io

fn sum(xs: []i64) i64 {
    var total = 0
    for (xs) |x| {
        total = total + x
    }
    return total
}

// Takes the buffer, frees it, and returns a new one.
fn doubled(a: Allocator, sink b: Buf(i64)) Buf(i64) {
    var out = a.alloc(@len(b), 0)
    for (b) |x, i| {
        out[i] = 2 * x
    }
    a.free(b)
    return out
}

fn range(a: Allocator, n: i64) !Buf(i64) {
    var b = a.alloc(n, 0)
    errdefer a.free(b)       // only if an error leaves the function
    var i = 0
    while (i < n) {
        if (i > 99) {
            return error.TooLong
        }
        b[i] = i + 1
        i = i + 1
    }
    return b
}

fn main(io: Io, a: Allocator) !void {
    var b = try range(a, 4)
    defer a.free(b)          // whatever b owns when main returns
    io.print(sum(b[0..]))
    b = doubled(a, b)        // moved in, and a new buffer back
    io.print(sum(b[0..]))
    a.resize(&b, 5, 0)
    io.print(@len(b))
}
```

```egg
// expect: 3
// expect: 33
// expect: 2
uses alloc, io

const List = struct {
    data: Buf(i64)
    len: i64

    fn push(inout self: List, a: Allocator, x: i64) void {
        if (self.len == @len(self.data)) {
            a.resize(&self.data, 2 * self.len + 1, 0)
        }
        self.data[self.len] = x
        self.len = self.len + 1
    }
}

fn main(io: Io, a: Allocator) void {
    var l = List{ .data = .empty, .len = 0 }
    l.push(a, 1)
    l.push(a, 2)
    l.push(a, 30)
    io.print(l.len)
    io.print(l.data[0] + l.data[1] + l.data[2])
    a.free(l)                // frees l.data

    var rows = a.alloc(2, Buf(u8).empty)
    defer a.free(rows)       // frees each row, then rows
    a.free(@replace(&rows[1], a.alloc(2, 7)))
    const row = @take(&rows[1])
    io.print(@len(row))
    a.free(row)
}
```

```egg
// error: E136
uses alloc, io

fn main(io: Io, a: Allocator) void {
    const b = a.alloc(3, 0)
    a.free(b)
    io.print(b[0])          // b was moved by a.free
}
```

```egg
// error: E135
uses alloc, io

fn main(io: Io, a: Allocator) void {
    const b = a.alloc(3, 0)
    io.print(@len(b))       // b is never freed
}
```

```egg
// error: E134
uses alloc, io

fn main(io: Io, a: Allocator) void {
    const b = a.alloc(3, 0)
    if (@len(b) > 2) {
        a.free(b)            // freed on one path only
    }
    io.print(1)
}
```

**Pools instead of an arena.** There is no arena allocator that frees
everything at once: nothing could stop a value allocated from it from
being used after the arena is gone. Data that is built together and
dropped together goes in a **pool** instead: a `Buf` of plain records
that refer to each other by index. The pool is one owned value, so one
`a.free` releases all of it. An index is a plain `i64`: one from another
pool, or one left over after a `pop`, reads the wrong record or panics
with `index out of bounds`, but never touches freed memory (a wrapper such
as `const NodeId = struct { i: i64 }` keeps indices of different pools
apart). A record that holds its own `Buf` is freed record by record; to
keep it at one `free` per pool, put variable-length parts in a shared pool
too and keep a start and a count, which suits data built once and then
read, such as a syntax tree:

```egg
// expect: 0 1 3 4 2 5
// expect: 20
uses alloc, io

const Op = enum { num, add, mul }

// A node's children are kids[first_kid .. first_kid + kid_count].
const Node = struct { op: Op, val: i64, first_kid: i64, kid_count: i64 }

const Tree = struct {
    nodes: Buf(Node)
    kids: Buf(i64)

    fn num(inout self: Tree, a: Allocator, v: i64) i64 {
        a.push(&self.nodes, Node{ .op = .num, .val = v, .first_kid = 0, .kid_count = 0 })
        return @len(self.nodes) - 1
    }

    // l and r are built first, so their ids go to the end of kids.
    fn bin(inout self: Tree, a: Allocator, op: Op, l: i64, r: i64) i64 {
        const first = @len(self.kids)
        a.push(&self.kids, l)
        a.push(&self.kids, r)
        a.push(&self.nodes, Node{ .op = op, .val = 0, .first_kid = first, .kid_count = 2 })
        return @len(self.nodes) - 1
    }

    fn eval(self: Tree, id: i64) i64 {
        const n = self.nodes[id]
        if (n.op == .num) {
            return n.val
        }
        var acc: i64 = 0
        if (n.op == .mul) {
            acc = 1
        }
        for (self.kids[n.first_kid..n.first_kid + n.kid_count]) |k| {
            if (n.op == .add) {
                acc = acc + self.eval(k)
            } else {
                acc = acc * self.eval(k)
            }
        }
        return acc
    }
}

fn main(io: Io, a: Allocator) void {
    var t = Tree{ .nodes = .empty, .kids = .empty }
    defer a.free(t)                  // the whole tree: two buffers
    // (2 + 3) * (4 * 1)
    const sum = t.bin(a, .add, t.num(a, 2), t.num(a, 3))
    const prod = t.bin(a, .mul, t.num(a, 4), t.num(a, 1))
    const root = t.bin(a, .mul, sum, prod)
    var ids: Buf(u8) = .empty
    defer a.free(ids)
    for (t.kids) |k| {
        a.append_int(&ids, k)
        a.append_str(&ids, " ")
    }
    io.print(ids[0..@len(ids) - 1])
    io.print(t.eval(root))
}
```

**Struct of arrays: MultiArrayList(T).** `MultiArrayList(T)`, for a
struct `T` with at least one field (E156), holds a list of `T` the way a
pool of records is often laid out for speed: one column per field, all in
one allocation, so a loop over one field reads only that field's memory
(as Zig's `MultiArrayList`, whose name it takes). A `MultiArrayList(T)`
is owned like a `Buf`: `MultiArrayList(T).empty` (or `.empty`) owns
nothing, it is moved, borrowed and freed by `a.free(s)` like a buffer, and
it may be a field, an element or a `Shared` value. Its methods:

| Method | Does |
|--------|------|
| `s.append(a, v)` | moves the `T` v in at the end (capacity doubles, as for `a.push`) |
| `s.len()` | how many elements, as `i64` |
| `s.get(i)` | element i, copied out as a `T` (`index out of bounds` unless `0 <= i < s.len()`) |
| `s.set(i, v)` | element i replaced by v, field by field |
| `s.replace(i, v)` | puts v in at i and returns the element that was there |
| `s.pop()` | the last element as a `?T`, removed; `null` when empty |
| `s.swap_remove(i)` | removes element i and returns it, moving the last element into its place |
| `s.items(.f)` | the column of field f, a `[]F` viewing s |

`append`, `set`, `replace`, `pop` and `swap_remove` change s, which must
be a `var` or an `inout` parameter (E105); the others borrow it. Each
column is a place of its own, as each field of a struct is:
`s.items(.x)` borrows `s.x`, not all of `s`, so the rules for local
slices (section 12) let `inout xs = &s.items(.x)` write one column while
another is read or written, and `&s.items(.x)` may be passed to an
`inout` slice parameter beside `s.items(.vx)` in the same call (E117 only
for the same column). `get`, `set`, `replace` and everything that changes
s's length touch every column; `len` touches none, so it may be read
while a column is written.

`T`'s fields may own memory, as a `Buf`'s elements may (an owned struct
needs a deinit, E141). Such an element exists only as its columns, so
nothing copies it out or drops it: `get` and `set` are E139 for it.
A field of one is borrowed from its column, `s.items(.name)[i]`, and
swapped through a writable column with `@replace` or `@take`; whole
elements go in with `append` and `replace` (moved, as into a `sink`
parameter) and come out with `replace`, `pop` and `swap_remove`, which
hand them to the caller to free or pass on. `a.free(s)` frees every
element's fields.

```egg
// expect: 10 30 50
uses alloc, io

const Particle = struct { x: i64, vx: i64 }

fn step(inout xs: []i64, vs: []i64) void {
    for (vs) |v, i| {
        xs[i] = xs[i] + v
    }
}

fn main(io: Io, a: Allocator) void {
    var ps: MultiArrayList(Particle) = .empty
    defer a.free(ps)
    var i: i64 = 0
    while (i < 3) {
        ps.append(a, Particle{ .x = 10 * i, .vx = i + 1 })
        i = i + 1
    }
    inout xs = &ps.items(.x)             // one column written ...
    const vs = ps.items(.vx)             // ... while another is read
    for (vs) |v, j| {
        xs[j] = xs[j] + 9 * v
    }
    step(&ps.items(.x), ps.items(.vx))
    io.print(ps.get(0).x, " ", ps.get(1).x, " ", ps.get(2).x)
}
```

```egg
// error: E149
uses alloc, io

const Particle = struct { x: i64, vx: i64 }

fn main(io: Io, a: Allocator) void {
    var ps: MultiArrayList(Particle) = .empty
    defer a.free(ps)
    ps.append(a, Particle{ .x = 1, .vx = 2 })
    const xs = ps.items(.x)
    ps.append(a, Particle{ .x = 3, .vx = 4 })   // may move the column xs views
    io.print(xs[0])
}
```

## 22. Not yet

Closures that outlive the function they are written in, `x.?`, optional owned fields (`?Db` in a struct), many-item
pointers, reflection beyond
`@sizeOf`/`@typeName`, private (non-`pub`) names, distinct types made from
anything but a number type, bool or str, and capabilities other
than `io`, `args`, `fs`, `net`, `thread` and `alloc`. See the design document's roadmap for when each
arrives.

## 23. A complete program

```egg
// expect: 21
// expect: 6765
// expect: true
uses io

fn gcd(a: i64, b: i64) i64 {
    var x = a
    var y = b
    while (y != 0) {
        const t = x % y
        x = y
        y = t
    }
    return x
}

fn fib(n: i64) i64 {
    var a = 0
    var b = 1
    var k = 0
    while (k < n) {
        const next = a + b
        a = b
        b = next
        k = k + 1
    }
    return a
}

fn main(io: Io) void {
    io.print(gcd(1071, 462))
    io.print(fib(20))
    io.print(gcd(10, 4) == 2 and fib(10) == 55)
}
```
