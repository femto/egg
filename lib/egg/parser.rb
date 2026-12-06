# Recursive-descent parser: tokens -> AST.
#
# Grammar is in spec/grammar.ebnf. Statements end at a newline or '}'.
# A newline is allowed after a binary operator, after '(' '[' '{' and ',',
# before ')' ']' '}', and before 'else'; nowhere else inside an expression.
#
# Loops are written `while true` rather than `loop do` so a CompileError
# raised inside keeps its diagnostic under older Spinel builds.

module Egg
  class Parser
    # The largest literal is a u64's (Egg::U64_MAX_TEXT); the checker
    # checks it against its type.

    def initialize(tokens)
      @tokens = tokens
      @pos = 0
    end

    def parse_program
      funcs = []
      types = []
      uses = []
      imports = []
      allows = []
      links = []
      consts = []
      skip_nl
      until at?(:eof)
        if kw?("const")
          d = parse_type_decl
          if d.is_a?(ImportDecl)
            imports << d
          elsif d.is_a?(ConstDecl)
            consts << d
          else
            types << d
          end
        elsif kw?("uses")
          parse_uses(uses)
        elsif kw?("allow")
          advance
          parse_names(allows, "what to allow (unsafe)")
          end_stmt
        elsif kw?("link")
          advance
          lib = expect(:string, "a C library name in quotes, as in link \"m\"")
          links << UsesItem.new(lib.text, lib.line, lib.col)
          end_stmt
        elsif kw?("extern")
          funcs << parse_extern
        else
          funcs << parse_func(nil)
        end
        skip_nl
      end
      Program.new(funcs, types, uses, imports, nil, allows, links, consts)
    end

    # uses alloc, io
    def parse_uses(into)
      expect_kw("uses")
      parse_names(into, "capability name")
      end_stmt
    end

    # name, name, ...
    def parse_names(into, what)
      while true
        n = expect(:ident, what)
        into << UsesItem.new(n.text, n.line, n.col)
        break unless op?(",")
        advance
      end
    end

    # extern fn name(params) R [uses alloc, io]: a C function, no body.
    def parse_extern
      expect_kw("extern")
      fn_tok = expect_kw("fn")
      name = expect(:ident, "function name")
      params = parse_params
      ret = parse_type
      ext = []
      if kw?("uses")
        advance
        parse_names(ext, "capability name")
      end
      end_stmt
      Func.new(name.text, params, ret, nil, fn_tok.line, fn_tok.col, nil, nil, ext)
    end

    private

    # ---- declarations -------------------------------------------------

    def parse_func(owner)
      fn_tok = expect_kw("fn")
      name = expect(:ident, "function name")
      params = parse_params
      ret = parse_type
      from = parse_from
      body = parse_block
      Func.new(name.text, params, ret, body, fn_tok.line, fn_tok.col, owner, nil, nil, from)
    end

    # `from p, q` after a result type: the parameters a slice result
    # borrows. `from` is a word only here, so it stays a usable name.
    def parse_from
      return nil unless at?(:ident) && cur.text == "from"
      advance
      names = []
      while true
        t = expect(:ident, "parameter name")
        names << [t.text, t.line, t.col]
        break unless op?(",")
        advance
      end
      names
    end

    def parse_params
      expect_op("(")
      params = []
      skip_nl
      unless op?(")")
        while true
          skip_nl
          mode = nil
          if kw?("inout") || kw?("sink") || kw?("comptime")
            mode = advance.text
          end
          pname = expect(:ident, "parameter name")
          expect_op(":")
          ptype = parse_type
          params << Param.new(pname.text, ptype, pname.line, pname.col, mode)
          skip_nl
          break unless op?(",")
          advance
          skip_nl
          break if op?(")") # trailing comma
        end
      end
      expect_op(")")
      params
    end

    # T | m.T | Name(T, ...) | [N]T | [_]T | []T | !T | ?T | *T | fn(T, ...) R | @This()
    def parse_type
      if op?("!")
        advance
        return ErrType.new(parse_type)
      end
      if op?("?")
        advance
        return OptType.new(parse_type)
      end
      if op?("*")
        advance
        return PtrType.new(parse_type)
      end
      if kw?("fn")
        advance
        expect_op("(")
        modes = []
        params = parse_comma_list(")") do
          mode = nil
          if kw?("inout") || kw?("sink")
            mode = cur.text
            advance
          end
          modes << mode
          parse_type
        end
        return FnType.new(params, parse_type, modes)
      end
      if op?("[")
        advance
        skip_nl
        if op?("]")
          advance
          return SliceType.new(parse_type)
        end
        len = nil
        if at?(:int) && @tokens[@pos + 1].kind == :op && @tokens[@pos + 1].text == "]"
          len_tok = advance
          unless fits_i64?(len_tok.text)
            raise CompileError.new(Diagnostic.new("E003", "array length #{len_tok.text} does not fit in i64", len_tok.line, len_tok.col))
          end
          len = len_tok.text.to_i
        elsif at?(:ident) && cur.text == "_"
          advance
        elsif at?(:int) || at?(:ident) || op?("(")
          # [N]T, [SIZE * 2]T: a length known when compiling (a constant or
          # a comptime parameter), worked out by the checker.
          len = parse_expr
        else
          error_here("expected an array length or '_', found #{describe(cur)}")
        end
        expect_op("]")
        return ArrayType.new(len, parse_type)
      end
      if at?(:builtin) && cur.text == "This"
        t = advance
        expect_op("(")
        expect_op(")")
        return ThisType.new(t.line, t.col)
      end
      name = expect(:ident, "type").text
      # m.Point: a type of an imported module
      if op?(".")
        advance
        name = "#{name}.#{expect(:ident, "type name after '.'").text}"
      end
      if op?("(")
        advance
        args = parse_comma_list(")") { parse_type_arg }
        return GenericType.new(name, args)
      end
      name
    end

    # const Name = struct { field: T, fn method(...) R { ... } }
    # const Name = owned struct { ... }
    # const Name = extern struct { ... }: laid out as C lays it out
    # const Name = enum { a, b, c }
    # const Name = distinct T, distinct T { fn method(...) R { ... } }
    # const name = @import("file.egg")
    # const Name = T, another name for the type T
    # const NAME = 8192, const NAME: i32 = 0, const NAME = comptime f(): a
    # value (ConstDecl)
    def parse_type_decl
      expect_kw("const")
      name = expect(:ident, "type name")
      if op?(":")
        advance
        type = parse_type
        expect_op("=")
        value = parse_expr
        end_stmt
        return ConstDecl.new(name.text, type, value, name.line, name.col)
      end
      expect_op("=")
      if at?(:int) || at?(:float) || at?(:string) || kw?("true") || kw?("false") || kw?("comptime") || op?("-") || op?("~") || op?("(") || op?(".") || const_arithmetic? || const_call?
        value = parse_expr
        end_stmt
        return ConstDecl.new(name.text, nil, value, name.line, name.col)
      end
      if at?(:builtin) && cur.text == "import"
        advance
        expect_op("(")
        path = expect(:string, "a file path such as \"util.egg\"")
        expect_op(")")
        end_stmt
        ImportDecl.new(name.text, path.text, name.line, name.col)
      elsif kw?("struct") || kw?("owned") || kw?("extern")
        t = advance
        owned = t.text == "owned"
        ext = t.text == "extern"
        expect_kw("struct") if owned || ext
        members, methods = parse_struct_body(name.text)
        TypeDecl.new(name.text, :struct, members, methods, t.line, t.col, nil, owned, ext)
      elsif kw?("union")
        t = advance
        expect_op("(")
        expect_kw("enum")
        expect_op(")")
        expect_op("{")
        members = []
        methods = []
        skip_nl
        until op?("}")
          if kw?("fn")
            methods << parse_func(name.text)
          else
            m = expect(:ident, "union member")
            mtype = nil
            if op?(":")
              advance
              mtype = parse_type
            end
            members << FieldDecl.new(m.text, mtype, m.line, m.col)
            advance if op?(",")
          end
          skip_nl
        end
        expect_op("}")
        error_here("a union needs at least one member") if members.empty?
        TypeDecl.new(name.text, :union, members, methods, t.line, t.col)
      elsif kw?("enum")
        t = advance
        expect_op("{")
        members = []
        skip_nl
        until op?("}")
          m = expect(:ident, "enum member")
          members << FieldDecl.new(m.text, nil, m.line, m.col)
          advance if op?(",")
          skip_nl
        end
        expect_op("}")
        error_here("an enum needs at least one member") if members.empty?
        TypeDecl.new(name.text, :enum, members, [], t.line, t.col)
      elsif kw?("distinct")
        t = advance
        base = parse_type
        methods = []
        if op?("{")
          advance
          skip_nl
          until op?("}")
            error_here("a distinct type has methods only, not #{describe(cur)}") unless kw?("fn")
            methods << parse_func(name.text)
            skip_nl
          end
          expect_op("}")
        else
          end_stmt
        end
        TypeDecl.new(name.text, :distinct, base, methods, t.line, t.col)
      elsif at?(:ident) || kw?("fn") || op?("!") || op?("?") || op?("*") || op?("[") || (at?(:builtin) && cur.text == "This")
        t = cur
        target = parse_type
        end_stmt
        TypeDecl.new(name.text, :alias, target, [], t.line, t.col)
      else
        error_here("expected a type, 'struct', 'enum', 'union(enum)' or '@import' (a top-level const declares a type, a module or a value)")
      end
    end

    # `A * 2`, `m.KB << 10` after `const NAME =`: a name followed by an
    # operator is arithmetic on constants, not a type.
    def const_arithmetic?
      i = @pos
      return false unless @tokens[i].kind == :ident
      i += 1
      while @tokens[i].kind == :op && @tokens[i].text == "." && @tokens[i + 1]&.kind == :ident
        i += 2
      end
      t = @tokens[i]
      t.kind == :op && %w[+ - * / % +% -% *% << >> & | ^].include?(t.text)
    end

    # `f(1)` after `const NAME =`: a call with a value, which no type
    # function takes, so the checker can call it no constant (E150).
    def const_call?
      t = @tokens[@pos + 2]
      @tokens[@pos].kind == :ident && @tokens[@pos + 1].kind == :op && @tokens[@pos + 1].text == "(" &&
        (%i[int float string].include?(t.kind) || (t.kind == :kw && %w[true false].include?(t.text)))
    end

    # { field: T, ... fn m(...) R { } ... }  -> [fields, methods]
    def parse_struct_body(owner)
      expect_op("{")
      members = []
      methods = []
      skip_nl
      until op?("}")
        if kw?("fn")
          methods << parse_func(owner)
        else
          m = expect(:ident, "field name")
          expect_op(":")
          members << FieldDecl.new(m.text, parse_type, m.line, m.col)
          advance if op?(",")
        end
        skip_nl
      end
      expect_op("}")
      [members, methods]
    end

    def parse_block
      expect_op("{")
      stmts = []
      skip_nl
      until op?("}")
        if at?(:eof)
          error_here("unexpected end of file, expected '}'")
        end
        stmts << parse_stmt
        end_stmt
        skip_nl
      end
      expect_op("}")
      Block.new(stmts)
    end

    # A statement must be followed by a newline or the closing '}'.
    def end_stmt
      return if at?(:nl) || op?("}")
      error_here("expected a newline after the statement, found '#{cur.text}'")
    end

    # ---- statements ---------------------------------------------------

    def parse_stmt
      t = cur
      if kw?("var") || kw?("const") || kw?("inout")
        parse_var_decl
      elsif kw?("return")
        advance
        value = (at?(:nl) || op?("}")) ? nil : parse_expr
        Return.new(value, t.line, t.col)
      elsif kw?("if")
        parse_if
      elsif kw?("while")
        advance
        expect_op("(")
        cond = parse_expr
        expect_op(")")
        name = parse_capture
        body = parse_block
        # while (e) |v| { ... } is while (true) { const v = e orelse break; ... }
        unless name.nil?
          unwrap = Orelse.new(cond, Break.new(name.line, name.col), name.line, name.col, nil, nil, true)
          body.stmts.unshift(VarDecl.new(name.text, false, nil, unwrap, name.line, name.col, nil))
          cond = BoolLit.new(true, t.line, t.col)
        end
        While.new(cond, body, t.line, t.col)
      elsif kw?("for")
        parse_for
      elsif kw?("inline")
        advance
        error_here("expected 'for' after 'inline'") unless kw?("for")
        f = parse_for
        f.inline = true
        f.line = t.line
        f.col = t.col
        f
      elsif kw?("switch")
        parse_switch
      elsif kw?("select")
        parse_select
      elsif kw?("break")
        advance
        Break.new(t.line, t.col)
      elsif kw?("continue")
        advance
        Continue.new(t.line, t.col)
      elsif kw?("defer") || kw?("errdefer")
        advance
        Defer.new(parse_expr, t.text == "errdefer", t.line, t.col)
      else
        e = parse_expr
        if op?("=")
          advance
          skip_nl
          value = parse_expr
          # `_ = e` evaluates e and drops its value.
          return ExprStmt.new(value, t.line, t.col, true) if e.is_a?(Var) && e.name == "_"
          root = assign_root(e)
          error_at(t, "only a variable, a field or an element can be assigned to") if root.nil?
          target = e.is_a?(Var) ? nil : e
          Assign.new(root, value, t.line, t.col, target)
        else
          ExprStmt.new(e, t.line, t.col)
        end
      end
    end

    # The variable at the root of an assignable expression, or nil.
    # ("*" for a place behind a pointer: p.* = v, p.*.x = v)
    def assign_root(e)
      case e
      in Var[name:] then name
      in Field[obj:] then assign_root(obj)
      in Index[obj:] then assign_root(obj)
      in Builtin[name: "field", args: [obj, _]] then assign_root(obj)
      in Deref then "*"
      else nil
      end
    end

    def parse_var_decl
      t = advance
      mutable = t.text == "var"
      name = expect(:ident, "variable name")
      type = nil
      if op?(":")
        advance
        type = parse_type
      end
      expect_op("=")
      skip_nl
      value = parse_expr
      VarDecl.new(name.text, mutable, type, value, name.line, name.col, nil, t.text == "inout")
    end

    def parse_if
      t = expect_kw("if")
      expect_op("(")
      cond = parse_expr
      expect_op(")")
      name = parse_capture
      then_body = parse_block
      else_body = nil
      # Allow `}` newline `else`: look past newlines for an else.
      save = @pos
      skip_nl
      if kw?("else")
        advance
        else_body = kw?("if") ? parse_if : parse_block
      else
        @pos = save
      end
      If.new(cond, then_body, else_body, t.line, t.col, name&.text)
    end

    # The |v| after the condition of an if or a while over an optional.
    def parse_capture
      return nil unless op?("|")
      advance
      name = expect(:ident, "name for the value")
      error_at(name, "a capture needs a name, to use the value") if name.text == "_"
      expect_op("|")
      name
    end

    # for (xs) |x| { }   for (xs) |x, i| { }
    def parse_for
      t = expect_kw("for")
      expect_op("(")
      iter = parse_expr
      expect_op(")")
      expect_op("|")
      var = expect(:ident, "loop variable")
      index_var = nil
      if op?(",")
        advance
        index_var = expect(:ident, "index variable").text
      end
      expect_op("|")
      For.new(iter, var.text, index_var, parse_block, t.line, t.col)
    end

    # switch (x) {
    #     .a, .b => { ... }
    #     .c => |payload| { ... }
    #     else => { ... }
    # }
    #
    # On an integer, arms are constants and inclusive ranges:
    #     'a', '0'...'9' => { ... }
    def parse_switch
      t = expect_kw("switch")
      expect_op("(")
      subject = parse_expr
      expect_op(")")
      expect_op("{")
      arms = []
      skip_nl
      until op?("}")
        at = cur
        names = nil
        values = []
        if kw?("else")
          advance
        else
          names = []
          while true
            if !op?(".") && !kw?("error")
              lo = parse_expr
              hi = nil
              if op?("...")
                advance
                hi = parse_expr
              end
              values << [lo, hi]
            elsif kw?("error")
              # error.Name, in a switch on an error
              advance
              expect_op(".")
              names << "error.#{expect(:ident, "error name").text}"
            else
              expect_op(".")
              names << expect_name("member name").text
            end
            break unless op?(",")
            advance
            skip_nl
          end
        end
        expect_op("=>")
        capture = nil
        if op?("|")
          advance
          capture = expect(:ident, "payload name").text
          expect_op("|")
        end
        arms << SwitchArm.new(names, capture, parse_block, at.line, at.col, values)
        advance if op?(",")
        skip_nl
      end
      expect_op("}")
      Switch.new(subject, arms, t.line, t.col)
    end

    # select {
    #     rx => |v| { ... }
    #     tx.send(v) => { ... }
    #     timeout(ms) => { ... }
    #     closed => { ... }
    # }
    # In an arm's place, `closed` and `timeout(...)` name those arms.
    def parse_select
      t = expect_kw("select")
      expect_op("{")
      arms = []
      skip_nl
      until op?("}")
        at = cur
        arm = SelectArm.new(:recv, nil, nil, nil, nil, nil, at.line, at.col)
        if cur.kind == :ident && cur.text == "closed" && @tokens[@pos + 1]&.text == "=>"
          advance
          arm.kind = :closed
        elsif cur.kind == :ident && cur.text == "timeout" && @tokens[@pos + 1]&.text == "("
          advance
          expect_op("(")
          arm.kind = :timeout
          arm.value = parse_expr
          expect_op(")")
        else
          e = parse_expr
          if e.is_a?(MethodCall) && e.name == "send"
            arm.kind = :send
            arm.call = e
          else
            arm.chan = e
          end
        end
        expect_op("=>")
        if op?("|")
          advance
          name = expect(:ident, "name for the value")
          error_at(name, "only a receiving arm has a value to capture") unless arm.kind == :recv
          error_at(name, "a capture needs a name, to use the value; leave it out to drop a plain value") if name.text == "_"
          arm.capture = name.text
          expect_op("|")
        end
        arm.body = parse_block
        arms << arm
        advance if op?(",")
        skip_nl
      end
      expect_op("}")
      Select.new(arms, t.line, t.col)
    end

    # ---- expressions --------------------------------------------------

    def parse_expr
      lhs = parse_or
      while kw?("catch") || kw?("orelse")
        t = advance
        skip_nl
        if t.text == "catch"
          capture = nil
          if op?("|")
            advance
            c = expect(:ident, "error name")
            expect_op("|")
            skip_nl
            capture = [c.text, c.line, c.col]
          end
          lhs = Catch.new(lhs, parse_orelse_fallback, t.line, t.col, nil, nil, capture)
        else
          lhs = Orelse.new(lhs, parse_orelse_fallback, t.line, t.col)
        end
      end
      lhs
    end

    # After orelse or catch: a value, `return [e]`, `break`, `continue`, or a
    # block.
    def parse_orelse_fallback
      t = cur
      return parse_block if op?("{")
      if kw?("return")
        advance
        value = (at?(:nl) || op?("}") || op?(")") || op?("]") || op?(",") || op?("..")) ? nil : parse_or
        Return.new(value, t.line, t.col)
      elsif kw?("break")
        advance
        Break.new(t.line, t.col)
      elsif kw?("continue")
        advance
        Continue.new(t.line, t.col)
      else
        parse_or
      end
    end

    def parse_or
      lhs = parse_and
      while kw?("or")
        t = advance
        skip_nl
        lhs = Binary.new("or", lhs, parse_and, t.line, t.col)
      end
      lhs
    end

    def parse_and
      lhs = parse_cmp
      while kw?("and")
        t = advance
        skip_nl
        lhs = Binary.new("and", lhs, parse_cmp, t.line, t.col)
      end
      lhs
    end

    CMP_OPS = %w[== != < <= > >=].freeze

    def parse_cmp
      lhs = parse_bits
      if at?(:op) && CMP_OPS.include?(cur.text)
        t = advance
        skip_nl
        lhs = Binary.new(t.text, lhs, parse_bits, t.line, t.col)
        if at?(:op) && CMP_OPS.include?(cur.text)
          error_here("comparison operators cannot be chained; use 'and'")
        end
      end
      lhs
    end

    BIT_OPS = %w[& ^ |].freeze

    # a & b, a | b, a ^ b: one of them per level of parentheses, so
    # a | b & c must say which runs first.
    def parse_bits
      lhs = parse_shift
      first = nil
      while at?(:op) && BIT_OPS.include?(cur.text)
        if !first.nil? && cur.text != first
          error_here("'#{first}' and '#{cur.text}' cannot be mixed without parentheses: write a #{first} (b #{cur.text} c) or (a #{first} b) #{cur.text} c")
        end
        t = advance
        first = t.text
        # && and || from other languages: say which word Egg uses (a && b
        # would otherwise read as a & (&b)).
        if t.text != "^" && op?(t.text) && cur.line == t.line && cur.col == t.col + 1
          error_at(t, "Egg has no '#{t.text * 2}'; write '#{t.text == '&' ? 'and' : 'or'}'")
        end
        skip_nl
        lhs = Binary.new(t.text, lhs, parse_shift, t.line, t.col)
      end
      lhs
    end

    def parse_shift
      lhs = parse_add
      while op?("<<") || op?(">>")
        t = advance
        skip_nl
        lhs = Binary.new(t.text, lhs, parse_add, t.line, t.col)
      end
      lhs
    end

    def parse_add
      lhs = parse_mul
      while op?("+") || op?("-") || op?("+%") || op?("-%")
        t = advance
        skip_nl
        lhs = Binary.new(t.text, lhs, parse_mul, t.line, t.col)
      end
      lhs
    end

    def parse_mul
      lhs = parse_unary
      while op?("*") || op?("/") || op?("%") || op?("*%")
        t = advance
        skip_nl
        lhs = Binary.new(t.text, lhs, parse_unary, t.line, t.col)
      end
      lhs
    end

    def parse_unary
      if op?("-") || op?("!") || op?("~")
        t = advance
        return Unary.new(t.text, parse_unary, t.line, t.col)
      end
      if kw?("try")
        t = advance
        return Try.new(parse_unary, t.line, t.col)
      end
      if kw?("comptime")
        t = advance
        return ComptimeExpr.new(parse_unary, t.line, t.col)
      end
      if op?("&")
        t = advance
        return AddrOf.new(parse_unary, t.line, t.col)
      end
      parse_postfix(parse_primary)
    end

    # a.b   a.b(...)   a.*   a[i]   a[lo..hi]   Type{ .f = v }
    def parse_postfix(e)
      while true
        if op?(".")
          dot = advance
          if op?("*")
            advance
            e = Deref.new(e, dot.line, dot.col)
            next
          end
          name = expect_name("field or method name")
          if op?("(")
            e = MethodCall.new(e, name.text, parse_args, name.line, name.col)
          else
            e = Field.new(e, name.text, name.line, name.col)
          end
        elsif op?("[")
          t = advance
          skip_nl
          lo = op?("..") ? nil : parse_expr
          skip_nl
          if op?("..")
            advance
            skip_nl
            hi = op?("]") ? nil : parse_expr
            skip_nl
            expect_op("]")
            error_at(t, "a slice needs a start index: write a[0..n]") if lo.nil?
            e = SliceExpr.new(e, lo, hi, t.line, t.col)
          else
            expect_op("]")
            e = Index.new(e, lo, t.line, t.col)
          end
        elsif op?("{") && struct_type_head?(e)
          t = cur
          e = StructLit.new(type_of_head(e), parse_struct_fields, t.line, t.col)
        else
          return e
        end
      end
    end

    # An argument of a type function: a type, or a value known when
    # compiling for a comptime value parameter (Vec(3), Named("id"),
    # Grid(.wide)); a plain name may be either, which the checker decides.
    def parse_type_arg
      if at?(:int) || at?(:string) || kw?("true") || kw?("false") || op?("-") || op?(".") || op?("(") || value_arg_name?
        parse_expr
      else
        parse_type
      end
    end

    # A name, or m.NAME, with arithmetic after it: Vec(SIZE * 2) (a plain
    # name stays a type argument, Vec(SIZE) is decided by the checker).
    def value_arg_name?
      return false unless at?(:ident)
      i = @pos + 1
      i += 2 if @tokens[i]&.kind == :op && @tokens[i].text == "." && @tokens[i + 1]&.kind == :ident
      t = @tokens[i]
      !t.nil? && t.kind == :op && %w[+ - * / % << >> & | ^].include?(t.text)
    end

    # Struct literal syntax needs a capitalised type name (Point{ ... },
    # Pair(i64){ ... }, m.Point{ ... }, @This(){ ... }), so that
    # `if (ok) {` stays a block.
    def struct_type_head?(e)
      case e
      in Var[name:] then upper?(name)
      in Call[name:] then upper?(name)
      in Field[obj: Var, name:] then upper?(name)
      in MethodCall[obj: Var, name:] then upper?(name)
      in TypeExpr[type: ThisType] then true
      else false
      end
    end

    def type_of_head(e)
      type_of_expr(e)
    end

    # A type written in a value position (an argument of Pair(...)).
    def type_of_expr(e)
      case e
      in Var[name:] then name
      in Call[name:, args:] then GenericType.new(name, args.map { |a| type_of_expr(a) })
      in Field[obj: Var[name: m], name:] then "#{m}.#{name}"
      in MethodCall[obj: Var[name: m], name:, args:] then GenericType.new("#{m}.#{name}", args.map { |a| type_of_expr(a) })
      in TypeExpr[type:] then type
      # A value for a comptime value parameter: Vec(3), Named("id").
      in IntLit | StrLit | BoolLit | EnumLit | Unary | Binary then e
      else error_at(e, "expected a type")
      end
    end

    def upper?(name)
      c = name[0]
      c >= "A" && c <= "Z"
    end

    # fn(x: T) R { ... } is a closure; fn(T) R alone is a function type
    # (a type argument). A closure names its parameters, or has none and
    # a block after its result type.
    def closure_literal?
      return false unless @tokens[@pos + 1]&.kind == :op && @tokens[@pos + 1].text == "("
      j = @pos + 2
      j += 1 while @tokens[j]&.kind == :nl
      j += 1 if @tokens[j]&.kind == :kw && %w[inout sink comptime].include?(@tokens[j].text)
      a = @tokens[j]
      b = @tokens[j + 1]
      return true if a.kind == :ident && b&.kind == :op && b.text == ":"
      return false unless a.kind == :op && a.text == ")"
      save = @pos
      begin
        advance
        parse_params
        parse_type
        brace = op?("{")
      ensure
        @pos = save
      end
      brace
    end

    def parse_primary
      t = cur
      if at?(:int)
        advance
        # Range-check the digits as text: integers are 64 bits under Spinel.
        unless Egg.digits_le?(t.text, U64_MAX_TEXT)
          raise CompileError.new(Diagnostic.new("E003", "integer literal #{t.text} does not fit in any integer type (the largest is u64)", t.line, t.col))
        end
        IntLit.new(Egg.int_value(t.text), t.line, t.col)
      elsif at?(:float)
        advance
        FloatLit.new(t.text, t.line, t.col)
      elsif kw?("true") || kw?("false")
        advance
        BoolLit.new(t.text == "true", t.line, t.col)
      elsif kw?("null")
        advance
        NullLit.new(t.line, t.col)
      elsif kw?("fn") && closure_literal?
        advance
        params = parse_params
        ret = parse_type
        FnLit.new(params, ret, parse_block, t.line, t.col)
      elsif op?("*") || op?("?") || kw?("fn")
        # *T, ?T, fn(T) R as a value: a type argument such as
        # @ptrCast(*u8, p) or HashMap(i64, ?i64)
        TypeExpr.new(parse_type, t.line, t.col)
      elsif at?(:string)
        advance
        StrLit.new(t.text, t.line, t.col)
      elsif at?(:ident)
        advance
        if op?("(")
          Call.new(t.text, parse_args, t.line, t.col)
        else
          Var.new(t.text, t.line, t.col)
        end
      elsif at?(:builtin)
        if t.text == "This"
          return TypeExpr.new(parse_type, t.line, t.col)
        end
        advance
        Builtin.new(t.text, parse_args, t.line, t.col)
      elsif op?(".")
        advance
        name = expect_name("enum member after '.'")
        EnumLit.new(name.text, t.line, t.col)
      elsif kw?("error")
        advance
        expect_op(".")
        name = expect(:ident, "error name after 'error.'")
        ErrorLit.new(name.text, t.line, t.col)
      elsif kw?("if")
        parse_if_expr
      elsif kw?("struct")
        advance
        members, methods = parse_struct_body(nil)
        StructTypeExpr.new(members, methods, t.line, t.col)
      elsif op?("[")
        type = parse_type
        if op?("{")
          error_at(t, "an array literal needs an array type such as [3]i64") unless type.is_a?(ArrayType)
          ArrayLit.new(type, parse_list_items, t.line, t.col)
        else
          TypeExpr.new(type, t.line, t.col)
        end
      elsif op?("(")
        advance
        skip_nl
        e = parse_expr
        skip_nl
        expect_op(")")
        e
      else
        error_here("expected an expression, found #{describe(t)}")
      end
    end

    # if (c) a else b: a value, so both branches are expressions (no braces)
    # and the else is required; `else if` chains. The else branch reaches
    # as far as an expression goes, as in Zig.
    def parse_if_expr
      t = expect_kw("if")
      expect_op("(")
      skip_nl
      cond = parse_expr
      skip_nl
      expect_op(")")
      skip_nl
      if op?("{")
        error_here("an if with a value takes expressions, not blocks: if (c) a else b (an if statement starts a line)")
      end
      then_expr = parse_expr
      skip_nl
      error_here("an if with a value needs an else: if (c) a else b") unless kw?("else")
      advance
      skip_nl
      error_here("an if with a value takes expressions, not blocks: if (c) a else b (an if statement starts a line)") if op?("{")
      IfExpr.new(cond, then_expr, parse_expr, t.line, t.col)
    end

    # { .a = e, .b = e }  (commas and/or newlines between fields)
    def parse_struct_fields
      expect_op("{")
      fields = []
      skip_nl
      until op?("}")
        expect_op(".")
        name = expect_name("field name")
        expect_op("=")
        skip_nl
        fields << [name.text, parse_expr, name.line, name.col]
        advance if op?(",")
        skip_nl
      end
      expect_op("}")
      fields
    end

    # { e, e, e }
    def parse_list_items
      expect_op("{")
      parse_comma_list("}") { parse_expr }
    end

    # Items separated by commas, with an optional trailing comma, up to and
    # including `close`; the opening token is already consumed. Newlines
    # may follow the opening token and each comma, and precede `close`.
    def parse_comma_list(close)
      items = []
      skip_nl
      until op?(close)
        items << yield
        skip_nl
        break unless op?(",")
        advance
        skip_nl
      end
      expect_op(close)
      items
    end

    def parse_args
      expect_op("(")
      args = []
      skip_nl
      unless op?(")")
        while true
          skip_nl
          args << parse_expr
          skip_nl
          break unless op?(",")
          advance
          skip_nl
          break if op?(")")
        end
      end
      expect_op(")")
      args
    end

    # ---- token helpers ------------------------------------------------

    def cur
      @tokens[@pos]
    end

    def advance
      t = @tokens[@pos]
      @pos += 1 unless t.kind == :eof
      t
    end

    def at?(kind)
      cur.kind == kind
    end

    def op?(text)
      cur.kind == :op && cur.text == text
    end

    def kw?(text)
      cur.kind == :kw && cur.text == text
    end

    def skip_nl
      advance while at?(:nl)
    end

    def expect(kind, what)
      return advance if at?(kind)
      error_here("expected #{what}, found #{describe(cur)}")
    end

    # A name after '.': a keyword is one too there (.struct, an arm of a
    # switch on @typeInfo(T)), since nothing else can follow the dot.
    def expect_name(what)
      return advance if at?(:kw) && cur.text.match?(/\A[a-z]+\z/)
      expect(:ident, what)
    end

    def expect_op(text)
      return advance if op?(text)
      error_here("expected '#{text}', found #{describe(cur)}")
    end

    def expect_kw(text)
      return advance if kw?(text)
      error_here("expected '#{text}', found #{describe(cur)}")
    end

    def describe(t)
      case t.kind
      when :nl then "a newline"
      when :eof then "end of file"
      when :string then "a string"
      else "'#{t.text}'"
      end
    end

    def fits_i64?(digits)
      Egg.digits_le?(digits, I64_MAX_TEXT)
    end

    def error_here(msg)
      raise CompileError.new(Diagnostic.new("E002", msg, cur.line, cur.col))
    end

    def error_at(node, msg)
      raise CompileError.new(Diagnostic.new("E002", msg, node.line, node.col))
    end
  end
end
