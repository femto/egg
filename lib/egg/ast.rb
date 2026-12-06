# AST node definitions.
#
# Plain Structs, consumed with `case ... in` pattern matching (no visitors,
# no `send`), so the compiler stays inside the Spinel-compilable subset and
# maps one-to-one onto Egg tagged unions when the compiler is self-hosted.
#
# Expression nodes end with two fields the type checker fills in for the
# code generator: `ty` (the expression's type, as a canonical type string,
# see types.rb) and `info` (a Hash of resolution facts, e.g. which C
# function a call targets). Generic code is deep-copied per instantiation,
# so each copy carries its own annotations.

module Egg
  # funcs: top-level functions (including generic and type-returning ones)
  # types: TypeDecl for `const Name = struct/enum { ... }`
  # uses: UsesItem list from `uses alloc, io`; imports: ImportDecl list
  # allows: UsesItem list from `allow unsafe`
  # links: UsesItem list from `link "name"` (name: the C library)
  # modules: filled by the Loader for the merged program (prefix -> ModuleInfo)
  # consts: ConstDecl for `const NAME = 8192`
  Program  = Struct.new(:funcs, :types, :uses, :imports, :modules, :allows, :links, :consts)
  # const NAME = value / const NAME: T = value at the top level: a value
  # known when compiling. type: the written type or nil; ty: the checked
  # type; lit: the value as one literal, for codegen.
  ConstDecl = Struct.new(:name, :type, :value, :line, :col, :mod, :ty, :lit)
  # owner: the struct a method belongs to (nil for free functions)
  # mod: prefix of the module it is declared in ("" for the root file)
  # ext: for `extern fn` (no body), the UsesItem list after `uses`; else nil
  # from: [Param-like [name, line, col]] after `from` (what a slice result borrows), or nil
  Func     = Struct.new(:name, :params, :ret, :body, :line, :col, :owner, :mod, :ext, :from)
  # mode: nil (by value), "inout", or "comptime"
  Param    = Struct.new(:name, :type, :line, :col, :mode)
  Block    = Struct.new(:stmts)

  # ---- types as written in the source ----------------------------------
  # A plain type is a String ("i64", "Point", "T"). Composite types:
  ArrayType   = Struct.new(:len, :elem)          # [N]T; len nil for [_]T in literals
  SliceType   = Struct.new(:elem)                # []T
  ErrType     = Struct.new(:inner)               # !T
  OptType     = Struct.new(:inner)               # ?T
  GenericType = Struct.new(:name, :args)         # Pair(i64): args are types
  ThisType    = Struct.new(:line, :col)          # @This() inside a struct body
  PtrType     = Struct.new(:inner)               # *T
  FnType      = Struct.new(:params, :ret, :modes) # fn(T, inout U) R; modes: nil, "inout" or "sink" per parameter

  # const Name = struct { ... } / enum { ... } / union(enum) { ... }
  # members: FieldDecl list (a union member with no payload has type nil);
  # fns: Func list, the methods (struct and union); owned: an `owned
  # struct`; ext: an `extern struct`, laid out as C lays it out
  TypeDecl  = Struct.new(:name, :kind, :members, :fns, :line, :col, :mod, :owned, :ext)
  FieldDecl = Struct.new(:name, :type, :line, :col)
  # uses alloc, io: one entry per capability named
  UsesItem   = Struct.new(:name, :line, :col)
  # const name = @import("path.egg")
  ImportDecl = Struct.new(:name, :path, :line, :col)

  # `struct { ... }` as an expression: the body of a type-returning function
  StructTypeExpr = Struct.new(:members, :fns, :line, :col, :ty, :info)

  # ---- statements --------------------------------------------------------
  VarDecl  = Struct.new(:name, :mutable, :type, :value, :line, :col, :ty, :inout) # :ty filled by the checker; inout: a writable local slice
  # name: the variable assigned, or the root variable of target
  # target: nil for `x = v`; a Field/Index expression for `p.x = v`, `a[i] = v`
  Assign   = Struct.new(:name, :value, :line, :col, :target)
  If       = Struct.new(:cond, :then_body, :else_body, :line, :col, :capture) # else_body: Block, If or nil; capture: |v| name
  While    = Struct.new(:cond, :body, :line, :col)
  # for (xs) |x| / |x, i|; inline: `inline for` over a list known when
  # compiling, which the checker unrolls (one copy of body per item)
  For      = Struct.new(:iter, :var, :index_var, :body, :line, :col, :inline)
  # switch (x) { .a, .b => { } .c => |payload| { } else => { } }
  Switch    = Struct.new(:subject, :arms, :line, :col)
  # names: member names, nil for `else`; capture: payload name or nil;
  # values: in a switch on an integer, [lo, hi] for each value or range
  # (hi nil for one value, as in `'a', '0'...'9' =>`), names then []
  SwitchArm = Struct.new(:names, :capture, :body, :line, :col, :values)
  # select { rx => |v| { } tx.send(v) => { } timeout(ms) => { } closed => { } }
  Select    = Struct.new(:arms, :line, :col)
  # kind: :recv (chan: the Receiver), :send (call: the tx.send(v) MethodCall),
  # :timeout (value: the milliseconds) or :closed; capture: |v| of a :recv
  SelectArm = Struct.new(:kind, :chan, :call, :value, :capture, :body, :line, :col)
  Break    = Struct.new(:line, :col)
  Continue = Struct.new(:line, :col)
  Return   = Struct.new(:value, :line, :col)                              # value may be nil
  ExprStmt = Struct.new(:expr, :line, :col, :discard)                     # discard: `_ = e`
  # defer e / errdefer e (err: true): e runs when its block is left
  # (errdefer: only when the function returns an error)
  Defer    = Struct.new(:expr, :err, :line, :col)

  # ---- expressions -------------------------------------------------------
  IntLit     = Struct.new(:value, :line, :col, :ty, :info)
  # text: the literal as written, without underscores (1.5, 2e10)
  FloatLit   = Struct.new(:text, :line, :col, :ty, :info)
  BoolLit    = Struct.new(:value, :line, :col, :ty, :info)
  StrLit     = Struct.new(:value, :line, :col, :ty, :info)
  Var        = Struct.new(:name, :line, :col, :ty, :info)
  Unary      = Struct.new(:op, :operand, :line, :col, :ty, :info)
  Binary     = Struct.new(:op, :lhs, :rhs, :line, :col, :ty, :info)
  Call       = Struct.new(:name, :args, :line, :col, :ty, :info)
  Builtin    = Struct.new(:name, :args, :line, :col, :ty, :info)
  Field      = Struct.new(:obj, :name, :line, :col, :ty, :info)          # a.b
  Index      = Struct.new(:obj, :index, :line, :col, :ty, :info)         # a[i]
  SliceExpr  = Struct.new(:obj, :lo, :hi, :line, :col, :ty, :info)       # a[lo..hi], a[lo..]
  MethodCall = Struct.new(:obj, :name, :args, :line, :col, :ty, :info)   # a.m(...) / Type.f(...)
  StructLit  = Struct.new(:type, :fields, :line, :col, :ty, :info)       # P{ .x = 1 }; fields: [[name, expr, line, col]]
  ArrayLit   = Struct.new(:type, :items, :line, :col, :ty, :info)        # [3]i64{ 1, 2, 3 }
  BufLit     = Struct.new(:items, :line, :col, :ty, :info)               # a Buf's elements, read back by comptime.rb (never parsed)
  EnumLit    = Struct.new(:name, :line, :col, :ty, :info)                # .red
  ErrorLit   = Struct.new(:name, :line, :col, :ty, :info)                # error.NotFound
  AddrOf     = Struct.new(:expr, :line, :col, :ty, :info)                # &x, for inout arguments
  Try        = Struct.new(:expr, :line, :col, :ty, :info)                # try e
  Catch      = Struct.new(:expr, :fallback, :line, :col, :ty, :info, :capture) # e catch f, e catch |err| f; capture: [name, line, col]
  # e orelse f; f is an expression, or a Return, Break or Continue
  Orelse     = Struct.new(:expr, :fallback, :line, :col, :ty, :info, :capture)
  IfExpr     = Struct.new(:cond, :then_expr, :else_expr, :line, :col, :ty, :info) # if (c) a else b
  TypeExpr   = Struct.new(:type, :line, :col, :ty, :info)                # a type in value position: []i64
  Deref      = Struct.new(:expr, :line, :col, :ty, :info)                # p.*
  NullLit    = Struct.new(:line, :col, :ty, :info)                       # null
  # comptime e: e worked out when compiling. The checker makes e the body
  # of a function of no parameters (info[:sig]), the comptime program runs
  # it, and info[:lit] is the value it gave, as a literal of type ty.
  ComptimeExpr = Struct.new(:expr, :line, :col, :ty, :info)
  # A value known only when compiling, from @typeInfo(T): val is
  # [:info, T] (the union @typeInfo gives), [:payload, T] (what a switch
  # arm on it captures), [:fields, T], [:field, T, i] or [:error] (already
  # reported). The checker replaces names bound to one with it, then
  # reduces f.name to a StrLit, f.type to a TypeExpr; any left is E161.
  CtVal      = Struct.new(:val, :line, :col, :ty, :info)
  # fn(x: T) R { ... }: a closure, which may use the locals around it
  FnLit      = Struct.new(:params, :ret, :body, :line, :col, :ty, :info)

  # A source type as text: "i64", "[3]i64", "[]str", "!i64", "Pair(i64)".
  def self.type_src(t)
    case t
    when String then t
    when ArrayType then "[#{t.len.nil? ? '_' : (t.len.is_a?(Integer) ? t.len : len_src(t.len))}]#{type_src(t.elem)}"
    when SliceType then "[]#{type_src(t.elem)}"
    when ErrType then "!#{type_src(t.inner)}"
    when OptType then "?#{type_src(t.inner)}"
    when GenericType then "#{t.name}(#{t.args.map { |a| type_src(a) }.join(', ')})"
    when ThisType then "@This()"
    when PtrType then "*#{type_src(t.inner)}"
    when FnType then "fn(#{t.params.each_with_index.map { |a, i| [t.modes[i], type_src(a)].compact.join(' ') }.join(', ')}) #{type_src(t.ret)}"
    else t.to_s
    end
  end

  # An array length written as a name or arithmetic ([N * 2]u8), as text.
  def self.len_src(e)
    case e
    when Var then e.name
    when IntLit then e.value.to_s
    when Field then "#{len_src(e.obj)}.#{e.name}"
    when Unary then "#{e.op}#{len_src(e.operand)}"
    when Binary then "#{len_src(e.lhs)} #{e.op} #{len_src(e.rhs)}"
    else "..."
    end
  end

  def self.deep_copy(node)
    Marshal.load(Marshal.dump(node))
  end
end
