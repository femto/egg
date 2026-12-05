# Language server for editors: `eggc lsp` speaks LSP over stdin/stdout.
#
# Supports go to definition, hover, document symbols (outline) and live
# diagnostics. Everything comes from the real lexer, parser and checker,
# so the editor sees exactly what the compiler sees. Definition and hover
# reach into imported files, std and packages: `json.parse` opens the
# package's source at parse.
#
# A file in a clutch package (a clutch.toml in its directory or above) is
# checked with the packages clutch gives the compiler: `clutch flags`, or
# for a file under test/ `clutch flags --test`, as `clutch test` builds it.
# The server reads no manifest itself.
#
# This file is a tool, not part of the compiler: it uses the json and uri stdlib
# and is loaded only by `eggc lsp`, so the compiler stays in the Spinel
# subset.

require "json"
require "open3"
require "rbconfig"
require "shellwords"
require "uri"

module Egg
  module LSP
    # A declared name. kind: :fn, :method, :struct, :enum, :union, :alias, :distinct,
    # :const, :param, :local or :module (an import: the top of its file).
    # path: the file it is in, nil for the open one.
    Decl = Struct.new(:kind, :name, :line, :col, :detail, :end_line, :end_col, :path)
    # A use (or the declaration itself) of a name at line:col. decl is a
    # Decl, or a Remote for a name in another file.
    Ref = Struct.new(:line, :col, :length, :decl)
    # The top-level name (or Type.method) key of the module with prefix
    # prefix, whose file is path: looked up when asked for, by reading it.
    Remote = Struct.new(:path, :prefix, :key)

    # Everything the server knows about one version of one file.
    # Lines and columns are 1-based, as in the compiler.
    # path: the file on disk, so its imports can be found (nil if unknown).
    class Index
      attr_reader :diagnostics, :funcs

      # pkgs: package name -> directory, as eggc's --pkg; pkg_error: why
      # clutch could not give them (a diagnostic), or nil.
      def initialize(src, path = nil, pkgs = {}, pkg_error = nil)
        @refs = []
        @funcs = []
        @tokens = nil
        @caps = nil
        @modules = {}  # prefix -> ModuleInfo, once the imports load
        @aliases = {}  # import name -> prefix
        @remote = {}   # path -> the top-level declarations of that file
        @tokens = Lexer.new(src).tokenize
        program = Parser.new(@tokens).parse_program
        begin
          result = Egg.check(src, path, program, pkgs)
          @modules = result.program.modules
          @aliases = @modules[""].aliases
          # Shown even with errors (E130 is when they matter most); after
          # a type error no function has any.
          @caps = result.caps
          @diagnostics = in_this_file(result.diagnostics)
        rescue CompileError => e
          # A missing import or a syntax error in an imported file.
          @diagnostics = in_this_file([e.diagnostic])
        end
        @diagnostics.unshift(Diagnostic.new("clutch", pkg_error, 1, 1)) if pkg_error
        build(program)
        @parsed = true
      rescue CompileError => e
        @diagnostics = [e.diagnostic]
        @diagnostics.unshift(Diagnostic.new("clutch", pkg_error, 1, 1)) if pkg_error
        @parsed = false
      end

      # The top-level declarations of an imported file, without walking its
      # function bodies. prefix: its module's; caps: the capability check of
      # the program importing it, or nil.
      def self.declarations(src, prefix, caps)
        index = allocate
        index.send(:declare_only, src, prefix, caps)
        index
      end

      # False when lexing or parsing failed; there is then nothing to index.
      def parsed?
        @parsed
      end

      # The declaration of the name at line:col, or nil. One in another file
      # has its path.
      def decl_at(line, col)
        ref = @refs.find { |r| r.line == line && col >= r.col && col < r.col + r.length }
        # The cursor may sit just past the end of a name.
        ref ||= @refs.find { |r| r.line == line && col == r.col + r.length }
        decl = ref&.decl
        decl.is_a?(Remote) ? resolve(decl) : decl
      end

      # The top-level name (or Type.method) key of this file, or nil.
      def top_level(key)
        @types[key] || @globals[key] || @methods[key] || @consts[key]
      end

      # Length of the token starting at line:col, for diagnostic ranges.
      def token_length(line, col)
        return 1 if @tokens.nil?
        t = @tokens.find { |tok| tok.line == line && tok.col == col && tok.kind != :nl && tok.kind != :eof }
        return 1 if t.nil?
        return t.len unless t.len.nil?
        t.kind == :builtin ? t.text.length + 1 : [t.text.length, 1].max
      end

      private

      # An error in an imported file is shown at the top of this one,
      # prefixed with where it is.
      def in_this_file(diags)
        diags.map do |d|
          next d if d.file.nil?
          Diagnostic.new(d.code, "#{d.file}:#{d.line}:#{d.col}: #{d.message}", 1, 1)
        end
      end

      def declare_only(src, prefix, caps)
        @refs = []
        @funcs = []
        @caps = caps
        @prefix = prefix
        @tokens = Lexer.new(src).tokenize
        declare_top(Parser.new(@tokens).parse_program)
      end

      # The Decl a Remote names, read from its file (once per file for this
      # version of the open one), or nil.
      def resolve(remote)
        unless @remote.key?(remote.path)
          @remote[remote.path] = begin
            Index.declarations(File.read(remote.path), remote.prefix, @caps)
          rescue SystemCallError, CompileError
            nil
          end
        end
        decl = @remote[remote.path]&.top_level(remote.key)
        return nil if decl.nil?
        decl = decl.dup
        decl.path = remote.path
        decl
      end

      def build(program)
        @imports = {}
        program.imports.each { |imp| @imports[imp.name] = imp }
        declare_top(program).each do |f, decl, first|
          ref(decl.line, decl.col, decl) if first
          @scopes = [{}]
          f.params.each do |p|
            mode = p.mode.nil? ? "" : "#{p.mode} "
            declare(Decl.new(:param, p.name, p.line, p.col, "#{mode}#{p.name}: #{Egg.type_src(p.type)}  (parameter)", nil, nil))
          end
          walk_block(f.body) unless f.body.nil? # extern fn
        end
        ref_imports(program)
        ref_type_names
      end

      # The file's top-level types, functions, methods and constants; returns
      # the functions whose bodies to walk.
      def declare_top(program)
        @unsafe = (program.allows || []).any? { |u| u.name == "unsafe" }
        @by_pos = {}
        @tokens.each_with_index { |t, i| @by_pos["#{t.line}:#{t.col}"] = i }
        globals = {}
        @types = {}
        @methods = {}
        @type_fns = {}
        @consts = {}
        program.funcs.each { |f| @type_fns[f.name] = true unless type_fn_struct(f).nil? }
        bodies = []
        # Types: `const Name = struct/enum {`; the decl sits on its name.
        (program.types || []).each do |td|
          i = @by_pos["#{td.line}:#{td.col}"]
          name_tok = @tokens[i - 2]
          # A distinct type without methods ends with its line, as an alias.
          one_line = td.kind == :alias || (td.kind == :distinct && td.fns.empty?)
          alias_toks = one_line ? alias_tokens(i) : nil
          close = alias_toks.nil? ? closing_brace(i) : alias_toks.last
          what = if !alias_toks.nil? then alias_text(alias_toks)
                 elsif td.kind == :distinct then "distinct #{Egg.type_src(td.members)}"
                 else "#{td.owned ? 'owned ' : td.ext ? 'extern ' : ''}#{td.kind}"
                 end
          decl = Decl.new(td.kind, td.name, name_tok.line, name_tok.col,
                          "const #{td.name} = #{what}", close.line, close.col + close.text.length)
          @funcs << [decl, name_tok.line, name_tok.col]
          @types[td.name] ||= decl
          ref(decl.line, decl.col, decl)
          td.fns.each { |m| add_method(td.name, m, bodies) }
        end
        program.funcs.each do |f|
          decl = func_decl(f, f.name)
          @funcs << [decl, f.line, f.col]
          first = !globals.key?(f.name) # E106; the first definition wins
          globals[f.name] = decl if first
          bodies << [f, decl, first]
          # A type function's methods, under the generic name: Pair.swap.
          st = type_fn_struct(f)
          st.fns.each { |m| add_method(f.name, m, bodies) } unless st.nil?
        end
        (program.consts || []).each do |c|
          i = @by_pos["#{c.line}:#{c.col}"]
          i += 1 until @tokens[i].kind == :op && @tokens[i].text == "="
          type = c.type.nil? ? "" : ": #{Egg.type_src(c.type)}"
          decl = Decl.new(:const, c.name, c.line, c.col, "const #{c.name}#{type} = #{alias_text(alias_tokens(i + 1))}", nil, nil)
          @consts[c.name] ||= decl
          ref(c.line, c.col, decl)
        end
        @funcs.sort_by! { |_, l, c| [l, c] }
        @globals = globals
        bodies
      end

      # An import's name, and its path, go to the file it names.
      def ref_imports(program)
        program.imports.each do |imp|
          decl = module_decl(imp.name)
          next if decl.nil?
          ref(imp.line, imp.col, decl)
          i = @by_pos["#{imp.line}:#{imp.col}"]
          path = @tokens[i + 4]
          ref(path.line, path.col, decl, path.text.length + 2) if path&.kind == :string
        end
      end

      # The module an import name stands for, as a Decl at the top of its
      # file, or nil.
      def module_decl(name)
        mod = @modules[@aliases[name]]
        return nil if mod.nil? || mod.path.nil? || !@imports.key?(name)
        Decl.new(:module, name, 1, 1, "const #{name} = @import(#{@imports[name].path.inspect})", nil, nil, mod.path)
      end

      # The name key of the module with prefix prefix, or nil when that is
      # this file or unknown.
      def remote(prefix, key)
        mod = prefix.nil? || prefix.empty? ? nil : @modules[prefix]
        mod.nil? || mod.path.nil? ? nil : Remote.new(mod.path, prefix, key)
      end

      # A method of a type of another module ("m.Point", or an instance
      # "m.Box(i64)", whose methods are Box's), or nil.
      def remote_method(owner, name)
        return nil unless owner.is_a?(String)
        owner = owner.sub(/\(.*\z/m, "")
        dot = owner.index(".")
        dot.nil? ? nil : remote(owner[0...dot], "#{owner[(dot + 1)..]}.#{name}")
      end

      def add_method(owner, m, bodies)
        mdecl = func_decl(m, "#{owner}.#{m.name}")
        mdecl.kind = :method
        @funcs << [mdecl, m.line, m.col]
        @methods["#{owner}.#{m.name}"] ||= mdecl
        bodies << [m, mdecl, true]
      end

      # The `struct { ... }` a type function returns, or nil.
      def type_fn_struct(f)
        return nil if f.body.nil?
        stmts = f.body.stmts
        st = stmts.length == 1 && stmts[0].is_a?(Return) ? stmts[0].value : nil
        st.is_a?(StructTypeExpr) ? st : nil
      end

      # Type names written in annotations (parameters, results, fields,
      # typed locals, generic arguments) carry no positions in the AST, so
      # find them as tokens: a declared type, or a type function before '('.
      # Type names are capitalised, so no local can share one.
      def ref_type_names
        seen = {}
        @refs.each { |r| seen["#{r.line}:#{r.col}"] = true }
        @tokens.each_with_index do |t, i|
          next unless t.kind == :ident && !seen["#{t.line}:#{t.col}"]
          prev = i.zero? ? nil : @tokens[i - 1]
          next if !prev.nil? && prev.kind == :op && prev.text == "."
          next if ref_qualified(i)
          decl = @types[t.text]
          if decl.nil?
            fn = @globals[t.text]
            nxt = @tokens[i + 1]
            decl = fn if !fn.nil? && @type_fns[t.text] && nxt.kind == :op && nxt.text == "("
          end
          ref(t.line, t.col, decl, t.text.length) unless decl.nil?
        end
      end

      # m.name and m.Type.name, with m an import (which no local may
      # shadow), wherever they are written: calls, types, literals,
      # constants. True if token i is such an m.
      def ref_qualified(i)
        t = @tokens[i]
        decl = module_decl(t.text)
        return false if decl.nil?
        ref(t.line, t.col, decl)
        name = qualified_part(i + 1)
        return true if name.nil?
        ref(name.line, name.col, remote(@aliases[t.text], name.text), name.text.length)
        member = qualified_part(i + 3)
        unless member.nil? || seen?(member)
          ref(member.line, member.col, remote(@aliases[t.text], "#{name.text}.#{member.text}"), member.text.length)
        end
        true
      end

      # The name after the '.' at token i, or nil.
      def qualified_part(i)
        dot = @tokens[i]
        name = @tokens[i + 1]
        return nil unless dot&.kind == :op && dot.text == "." && name&.kind == :ident
        name
      end

      def seen?(tok)
        @refs.any? { |r| r.line == tok.line && r.col == tok.col }
      end

      def func_decl(f, label)
        i = @by_pos["#{f.line}:#{f.col}"]
        name_tok = @tokens[i + 1]
        close = f.body.nil? ? extern_end(i) : closing_brace(i)
        params = f.params.map { |p| "#{p.mode.nil? ? '' : "#{p.mode} "}#{p.name}: #{Egg.type_src(p.type)}" }.join(", ")
        head = "fn #{f.name}(#{params}) #{Egg.type_src(f.ret)}"
        head += " from #{f.from.map(&:first).join(', ')}" unless f.from.nil?
        unless f.ext.nil?
          head = "extern #{head}"
          head += " uses #{f.ext.map(&:name).join(', ')}" unless f.ext.empty?
        end
        # The capabilities it uses, from the capability check (rule 3), and
        # whether its file may use pointers.
        notes = []
        caps = @caps&.caps_named(@prefix.nil? ? label : "#{@prefix}.#{label}")
        notes << "uses #{caps.join(', ')}" unless caps.nil? || caps.empty? || !f.ext.nil?
        notes << "allow unsafe" if @unsafe
        detail = notes.empty? ? head : "#{head}  // #{notes.join('; ')}"
        Decl.new(:fn, label, name_tok.line, name_tok.col, detail, close.line, close.col + close.text.length)
      end

      # The last token of the extern fn whose 'fn' is token i: its
      # parameters may span lines, and it ends with the line their ')' is on.
      def extern_end(i)
        i += 1 until @tokens[i].kind == :op && @tokens[i].text == "("
        depth = 0
        loop do
          t = @tokens[i]
          depth += 1 if t.kind == :op && t.text == "("
          depth -= 1 if t.kind == :op && t.text == ")"
          break if depth.zero? || t.kind == :eof
          i += 1
        end
        i += 1 while @tokens[i + 1].kind != :nl && @tokens[i + 1].kind != :eof
        @tokens[i]
      end

      # The tokens of an alias's type, from its first token to the end of
      # the statement.
      def alias_tokens(i)
        toks = []
        depth = 0
        loop do
          t = @tokens[i]
          break if t.kind == :eof || (t.kind == :nl && depth.zero?)
          depth += 1 if t.kind == :op && (t.text == "(" || t.text == "[")
          depth -= 1 if t.kind == :op && (t.text == ")" || t.text == "]")
          toks << t unless t.kind == :nl
          i += 1
        end
        toks
      end

      def alias_text(toks)
        s = +""
        toks.each_with_index do |t, i|
          prev = i.zero? ? nil : toks[i - 1]
          # After ")" a space starts a function type's result.
          s << " " if !prev.nil? && (prev.text == "," || (prev.text == ")" && ![")", ",", "]"].include?(t.text)))
          s << (t.kind == :builtin ? "@#{t.text}" : t.text)
        end
        s
      end

      # The '}' that closes the body of the function whose 'fn' is token i.
      def closing_brace(i)
        i += 1 until @tokens[i].kind == :op && @tokens[i].text == "{"
        depth = 0
        loop do
          t = @tokens[i]
          if t.kind == :op && t.text == "{"
            depth += 1
          elsif t.kind == :op && t.text == "}"
            depth -= 1
            return t if depth.zero?
          end
          i += 1
        end
      end

      def walk_block(block)
        @scopes << {}
        block.stmts.each { |s| walk_stmt(s) }
        @scopes.pop
      end

      def walk_stmt(stmt)
        case stmt
        in VarDecl[name:, mutable:, value:, line:, col:, ty:, inout:]
          walk_expr(value) # the value cannot see the name being declared
          kw = inout ? "inout" : mutable ? "var" : "const"
          declare(Decl.new(:local, name, line, col, "#{kw} #{name}: #{ty}", nil, nil))
        in Assign[name:, value:, line:, col:, target:]
          if target.nil?
            use(name, line, col)
          else
            walk_expr(target)
          end
          walk_expr(value)
        in For[iter:, var:, index_var:, body:, line:, col:]
          walk_expr(iter)
          @scopes << {}
          item_tok, index_tok = binding_tokens(line, col)
          declare(Decl.new(:local, var, item_tok.line, item_tok.col, "#{var}  (loop item)", nil, nil)) unless var == "_"
          unless index_var.nil? || index_var == "_"
            declare(Decl.new(:local, index_var, index_tok.line, index_tok.col, "#{index_var}: i64  (loop index)", nil, nil))
          end
          walk_block(body)
          @scopes.pop
        in Break | Continue then nil
        in Switch[subject:, arms:]
          walk_expr(subject)
          arms.each do |arm|
            arm.values.each do |lo, hi|
              walk_expr(lo)
              walk_expr(hi) unless hi.nil?
            end
            @scopes << {}
            unless arm.capture.nil? || arm.capture == "_"
              tok = binding_tokens(arm.line, arm.col)[0]
              declare(Decl.new(:local, arm.capture, tok.line, tok.col, "#{arm.capture}  (payload)", nil, nil))
            end
            walk_block(arm.body)
            @scopes.pop
          end
        in Select[arms:]
          arms.each { |arm| [arm.chan, arm.call, arm.value].compact.each { |h| walk_expr(h) } }
          arms.each do |arm|
            @scopes << {}
            unless arm.capture.nil?
              tok = binding_tokens(arm.line, arm.col)[0]
              declare(Decl.new(:local, arm.capture, tok.line, tok.col, "#{arm.capture}  (received)", nil, nil))
            end
            walk_block(arm.body)
            @scopes.pop
          end
        in If[cond:, then_body:, else_body:, capture:, line:, col:]
          walk_expr(cond)
          @scopes << {}
          unless capture.nil?
            tok, = binding_tokens(line, col)
            declare(Decl.new(:local, capture, tok.line, tok.col, "#{capture}  (the value)", nil, nil))
          end
          walk_block(then_body)
          @scopes.pop
          case else_body
          in nil then nil
          in Block then walk_block(else_body)
          in If then walk_stmt(else_body)
          end
        in While[cond:, body:]
          walk_expr(cond)
          walk_block(body)
        in Return[value:]
          walk_expr(value) unless value.nil?
        in ExprStmt[expr:]
          walk_expr(expr)
        in Defer[expr:]
          walk_expr(expr)
        else
          raise "lsp: unhandled statement #{stmt.class}"
        end
      end

      def walk_expr(expr)
        case expr
        in IntLit | FloatLit | BoolLit | StrLit | EnumLit | ErrorLit | TypeExpr | StructTypeExpr | NullLit | CtVal then nil
        in ComptimeExpr[expr: inner] then walk_expr(inner)
        in Var[name:, line:, col:]
          decl = @types[name] || @consts[name]
          if !decl.nil? && lookup_local(name).nil?
            ref(line, col, decl, name.length)
          else
            use(name, line, col)
          end
        in Field[obj:]
          walk_expr(obj)
        in Egg::Index[obj:, index:]
          walk_expr(obj)
          walk_expr(index)
        in SliceExpr[obj:, lo:, hi:]
          walk_expr(obj)
          walk_expr(lo)
          walk_expr(hi) unless hi.nil?
        in MethodCall[obj:, name:, args:, line:, col:]
          walk_expr(obj)
          # m.f(...) is found among the tokens (ref_type_names).
          owner = obj.info.nil? || obj.ty == "module" ? nil : (obj.info[:type] || obj.ty)
          # An instance such as Pair(i64) finds its methods under Pair.
          owner = owner.sub(/\(.*\z/m, "") if owner.is_a?(String)
          decl = owner.nil? ? nil : (@methods["#{owner}.#{name}"] || remote_method(owner, name))
          ref(line, col, decl, name.length) unless decl.nil?
          args.each { |a| walk_expr(a) }
        in StructLit[type:, fields:, line:, col:]
          # The literal sits on its '{'; the type name is the token before,
          # or for Pair(i64){ ... } the token before the matching '('.
          name = type.is_a?(String) ? type : (type.is_a?(GenericType) ? type.name : nil)
          decl = name.nil? ? nil : (@types[name] || (@type_fns[name] ? @globals[name] : nil))
          i = @by_pos["#{line}:#{col}"]
          name_tok = decl.nil? || i.nil? ? nil : @tokens[literal_head(i)]
          ref(name_tok.line, name_tok.col, decl, name.length) if !name_tok.nil? && name_tok.text == name
          fields.each { |f| walk_expr(f[1]) }
        in ArrayLit[items:]
          items.each { |i| walk_expr(i) }
        in Deref[expr: inner]
          walk_expr(inner)
        in AddrOf[expr: inner]
          walk_expr(inner)
        in Try[expr: inner]
          walk_expr(inner)
        in Catch[expr: inner, fallback:, capture:]
          walk_expr(inner)
          # |e| is in scope only in the fallback.
          @scopes << {}
          unless capture.nil? || capture[0] == "_"
            name, l, c = capture
            declare(Decl.new(:local, name, l, c, "#{name}: anyerror  (error)", nil, nil))
          end
          case fallback
          in Return[value:] then walk_expr(value) unless value.nil?
          in Break | Continue then nil
          in Block then walk_block(fallback)
          else walk_expr(fallback)
          end
          @scopes.pop
        in Orelse[expr: inner, fallback:]
          walk_expr(inner)
          case fallback
          in Return[value:] then walk_expr(value) unless value.nil?
          in Break | Continue then nil
          in Block then walk_block(fallback)
          else walk_expr(fallback)
          end
        in IfExpr[cond:, then_expr:, else_expr:]
          [cond, then_expr, else_expr].each { |x| walk_expr(x) }
        in FnLit[params:, body:]
          # A closure: its parameters, then its body, which sees the
          # locals around it.
          @scopes << {}
          params.each do |p|
            mode = p.mode.nil? ? "" : "#{p.mode} "
            declare(Decl.new(:param, p.name, p.line, p.col, "#{mode}#{p.name}: #{Egg.type_src(p.type)}  (parameter)", nil, nil))
          end
          walk_block(body)
          @scopes.pop
        in Unary[operand:]
          walk_expr(operand)
        in Binary[lhs:, rhs:]
          walk_expr(lhs)
          walk_expr(rhs)
        in Call[name:, args:, line:, col:]
          decl = lookup_local(name) || @globals[name]
          ref(line, col, decl, name.length) unless decl.nil?
          args.each { |a| walk_expr(a) }
        in Builtin[args:]
          args.each { |a| walk_expr(a) }
        else
          raise "lsp: unhandled expression #{expr.class}"
        end
      end

      # The names between the first pair of '|' after line:col: the item (or
      # payload) and the optional index of `for (xs) |x, i|` / `=> |p|`.
      def binding_tokens(line, col)
        i = @by_pos["#{line}:#{col}"]
        i += 1 until @tokens[i].kind == :op && @tokens[i].text == "|"
        first = @tokens[i + 1]
        comma = @tokens[i + 2]
        second = comma.kind == :op && comma.text == "," ? @tokens[i + 3] : nil
        [first, second]
      end

      # Index of the type name before the '{' at token i, skipping back over
      # a parenthesised argument list.
      def literal_head(i)
        j = i - 1
        t = @tokens[j]
        return j unless t.kind == :op && t.text == ")"
        depth = 0
        while j > 0
          t = @tokens[j]
          depth += 1 if t.kind == :op && t.text == ")"
          depth -= 1 if t.kind == :op && t.text == "("
          return j - 1 if depth.zero?
          j -= 1
        end
        j
      end

      def declare(decl)
        @scopes.last[decl.name] = decl
        ref(decl.line, decl.col, decl)
      end

      def lookup_local(name)
        i = @scopes.length - 1
        while i >= 0
          d = @scopes[i][name]
          return d unless d.nil?
          i -= 1
        end
        nil
      end

      def use(name, line, col)
        decl = nil
        i = @scopes.length - 1
        while i >= 0 && decl.nil?
          decl = @scopes[i][name]
          i -= 1
        end
        ref(line, col, decl, name.length) unless decl.nil?
      end

      def ref(line, col, decl, length = decl.name.length)
        @refs << Ref.new(line, col, length, decl)
      end
    end

    # JSON-RPC over stdio, one file at a time (v0 programs are one file).
    # The packages of each clutch package, from `clutch flags`, kept until
    # its clutch.toml or clutch.lock, or the clutch.toml of one of the
    # packages it got, changes.
    class Packages
      def initialize
        @cache = {}   # [package dir, test?] -> [stamp, pkgs, error]
      end

      # [name -> dir, error or nil] for the file at path (nil: none).
      def for(path)
        return [{}, nil] if path.nil?
        dir = package_dir(File.dirname(File.expand_path(path)))
        return [{}, nil] if dir.nil?
        rel = File.expand_path(path).delete_prefix(dir + File::SEPARATOR)
        test = rel.start_with?("test/", "test#{File::SEPARATOR}")
        key = [dir, test]
        hit = @cache[key]
        return hit[1, 2] if hit && hit[0] == stamp(dir, hit[1])
        pkgs, error = ask(dir, test)
        # After asking: clutch may have written the lock just now.
        @cache[key] = [stamp(dir, pkgs), pkgs, error]
        [pkgs, error]
      end

      private

      # The times of the files the answer for dir depends on: its manifest
      # and lock, and each package's manifest (beside its src/; a path
      # package's may change, and its own dependencies with it).
      def stamp(dir, pkgs)
        files = [File.join(dir, "clutch.toml"), File.join(dir, "clutch.lock")]
        files += pkgs.values.map { |src| File.join(File.dirname(src), "clutch.toml") }
        files.map { |f| File.mtime(f) rescue nil }
      end

      def package_dir(d)
        loop do
          return d if File.file?(File.join(d, "clutch.toml"))
          up = File.dirname(d)
          return nil if up == d
          d = up
        end
      end

      def ask(dir, test)
        out, err, st = Open3.capture3(*clutch, "flags", *(test ? ["--test"] : []), chdir: dir)
        unless st.success?
          why = err.lines.map(&:strip).reject { |l| l.empty? || l.start_with?("usage:") }.first || "failed"
          return [{}, "#{why} (so packages are unknown here)"]
        end
        words = Shellwords.split(out)
        pkgs = {}
        words.each_slice(2) do |flag, arg|
          next unless flag == "--pkg" && arg&.include?("=")
          name, d = arg.split("=", 2)
          pkgs[name] = d
        end
        [pkgs, nil]
      rescue SystemCallError, ArgumentError => e
        [{}, "cannot run clutch (#{ENV["EGG_CLUTCH"].to_s.empty? ? "bin/clutch" : ENV["EGG_CLUTCH"]}): #{e.message} (so packages are unknown here)"]
      end

      # EGG_CLUTCH, or the clutch beside this eggc (installed beside a
      # native one, bin/clutch on Ruby).
      def clutch
        return Shellwords.split(ENV["EGG_CLUTCH"]) unless ENV["EGG_CLUTCH"].to_s.empty?
        native = Egg.sibling("clutch")
        return [native] unless native.nil?
        [RbConfig.ruby, File.expand_path("../../bin/clutch", __dir__)]
      end
    end

    class Server
      # LSP SymbolKind values.
      SYMBOL_KINDS = { fn: 12, method: 6, struct: 23, union: 23, enum: 10, alias: 11, distinct: 11 }.freeze

      def initialize(input = $stdin, output = $stdout)
        # Content-Length counts bytes, and Windows would change the newlines.
        @in = input.binmode
        @out = output.binmode
        @in.binmode
        @out.binmode
        @docs = {}   # uri -> latest Index
        @good = {}   # uri -> latest Index that parsed, for navigation
        @packages = Packages.new
        @shutdown = false
      end

      def run
        while (msg = read_message)
          handle(msg)
        end
        @shutdown ? 0 : 1
      end

      private

      def read_message
        length = nil
        while (line = @in.gets)
          line = line.chomp
          break if line.empty?
          length = line.split(":", 2)[1].strip.to_i if line.downcase.start_with?("content-length:")
        end
        return nil if line.nil? || length.nil?
        JSON.parse(@in.read(length).force_encoding("UTF-8"))
      end

      def send_message(obj)
        body = JSON.generate(obj)
        @out.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
        @out.flush
      end

      def handle(msg)
        id = msg["id"]
        params = msg["params"] || {}
        case msg["method"]
        when "initialize"
          reply(id, {
            "capabilities" => {
              "textDocumentSync" => 1, # full text on every change
              "definitionProvider" => true,
              "hoverProvider" => true,
              "documentSymbolProvider" => true
            },
            "serverInfo" => { "name" => "eggc", "version" => Egg::VERSION }
          })
        when "shutdown"
          @shutdown = true
          reply(id, nil)
        when "exit"
          exit(@shutdown ? 0 : 1)
        when "textDocument/didOpen"
          doc = params["textDocument"]
          update(doc["uri"], doc["text"])
        when "textDocument/didChange"
          changes = params["contentChanges"]
          update(params["textDocument"]["uri"], changes.last["text"]) unless changes.empty?
        when "textDocument/didClose"
          uri = params["textDocument"]["uri"]
          @docs.delete(uri)
          @good.delete(uri)
          notify("textDocument/publishDiagnostics", { "uri" => uri, "diagnostics" => [] })
        when "textDocument/definition"
          decl = decl_for(params)
          uri = decl&.path.nil? ? params["textDocument"]["uri"] : uri_of(decl.path)
          reply(id, decl.nil? ? nil : { "uri" => uri, "range" => name_range(decl) })
        when "textDocument/hover"
          decl = decl_for(params)
          reply(id, decl.nil? ? nil : {
            "contents" => { "kind" => "markdown", "value" => "```egg\n#{decl.detail}\n```" }
          })
        when "textDocument/documentSymbol"
          index = @good[params["textDocument"]["uri"]]
          reply(id, index.nil? ? [] : index.funcs.map { |decl, line, col| symbol(decl, line, col) })
        else
          # Unknown requests get an error; unknown notifications are ignored.
          send_message({ "jsonrpc" => "2.0", "id" => id,
                         "error" => { "code" => -32601, "message" => "method not found: #{msg['method']}" } }) unless id.nil?
        end
      end

      def update(uri, text)
        path = path_of(uri)
        index = Index.new(text, path, *@packages.for(path))
        @docs[uri] = index
        @good[uri] = index if index.parsed?
        diags = index.diagnostics.map do |d|
          {
            "range" => range(d.line, d.col, d.line, d.col + index.token_length(d.line, d.col)),
            "severity" => 1,
            "code" => d.code,
            "source" => "eggc",
            "message" => d.message
          }
        end
        notify("textDocument/publishDiagnostics", { "uri" => uri, "diagnostics" => diags })
      end

      # file:///a/b%20c.egg -> /a/b c.egg, and on Windows file:///C:/a.egg
      # -> C:/a.egg (elsewhere /C:/a.egg is a path as it is); nil for other
      # schemes.
      def path_of(uri)
        u = URI.parse(uri)
        return nil unless u.scheme == "file"
        path = URI.decode_www_form_component(u.path.gsub("+", "%2B"))
        Gem.win_platform? && path.match?(%r{\A/[A-Za-z]:[/\\]}) ? path[1..] : path
      rescue URI::Error
        nil
      end

      # /a/b c.egg -> file:///a/b%20c.egg, C:\\a.egg -> file:///C:/a.egg.
      def uri_of(path)
        parts = path.tr("\\", "/").split("/", -1).map { |p| URI.encode_www_form_component(p).gsub("+", "%20").sub("%3A", ":") }
        rest = parts.join("/")
        "file://#{rest.start_with?('/') ? '' : '/'}#{rest}"
      end

      # While a file has a syntax error, navigation uses its last version
      # that parsed.
      def decl_for(params)
        index = @good[params["textDocument"]["uri"]]
        return nil if index.nil?
        pos = params["position"]
        index.decl_at(pos["line"] + 1, pos["character"] + 1)
      end

      def symbol(decl, line, col)
        {
          "name" => decl.name,
          "detail" => decl.detail,
          "kind" => SYMBOL_KINDS.fetch(decl.kind, 12),
          "range" => range(line, col, decl.end_line, decl.end_col),
          "selectionRange" => name_range(decl)
        }
      end

      # The name as written: area for the method Rect.area; an import goes
      # to the start of its file.
      def name_range(decl)
        return range(1, 1, 1, 1) if decl.kind == :module
        name = decl.name.split(".").last
        range(decl.line, decl.col, decl.line, decl.col + name.length)
      end

      # 1-based compiler positions -> 0-based LSP positions.
      def range(line, col, end_line, end_col)
        {
          "start" => { "line" => line - 1, "character" => col - 1 },
          "end" => { "line" => end_line - 1, "character" => end_col - 1 }
        }
      end

      def reply(id, result)
        send_message({ "jsonrpc" => "2.0", "id" => id, "result" => result })
      end

      def notify(method, params)
        send_message({ "jsonrpc" => "2.0", "method" => method, "params" => params })
      end
    end
  end
end
