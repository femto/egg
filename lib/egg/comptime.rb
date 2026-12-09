# comptime: the values of a program's `comptime` expressions, worked out
# when compiling. The checker has made each one the body of a function of
# no parameters (a ComptimeExpr's info[:sig]); here those functions are
# generated as C by the ordinary code generator, with a main that prints
# what each gives, compiled with $CC (default cc), and run. Each value read
# back becomes a literal of its type (info[:lit]), which the program's
# code is then generated with. So comptime code means exactly what it
# would at run time: the same checks, the same arithmetic.
#
# Comptime code has only the Allocator @comptimeAllocator() gives: no
# capability reaches it, and code that would read the clock, random
# bytes or an address (@intFromPtr), or call C (an extern fn), is
# refused, so that a build gives the same program each time; maps hash
# under a fixed key (EGG_HASH_SEED) for the same reason. It must be safe
# Egg, too: no pointers (the builtins of `allow unsafe`, p.*), since eggc
# runs it whenever it checks a program (`eggc check`, an editor), and
# safe Egg can only compute, allocate and panic, not reach the system. A panic, an
# error from a !T, a float that is not finite, a C compiler that fails
# or cannot be run, and a program that runs longer than TIMEOUT seconds
# are compile errors at the comptime expression.

require "tmpdir"
require "open3"

module Egg
  class Comptime
    TIMEOUT = 10

    # Builtins whose values differ from one run to the next.
    OUTSIDE = { "clockNow" => "reads the clock", "clockMonotonic" => "reads the clock",
                "randomFill" => "reads random bytes", "intFromPtr" => "reads an address (@intFromPtr)",
                "errno" => "reads errno (@errno)" }.freeze

    def initialize(program, checker)
      @program = program
      @checker = checker
      @types = checker.types
    end

    # Fills in info[:lit] of every comptime expression; the diagnostics
    # of those that could not be worked out.
    def evaluate
      exprs = @checker.comptimes
      return [] if exprs.empty?
      sigs = exprs.map { |e| e.info[:sig] }
      gen = CodegenC.new(@program, @checker)
      c = gen.generate_comptime(sigs)
      outside = OUTSIDE.keys.find { |b| gen.builtin_used?(b) }
      what = outside.nil? ? nil : OUTSIDE[outside]
      what = "calls C (#{gen.externs_called.first}, an extern fn)" if what.nil? && !gen.externs_called.empty?
      unsafe = (TypeChecker::UNSAFE_BUILTINS + %w[deref str_from_c]).find { |b| gen.builtin_used?(b) }
      if what.nil? && !unsafe.nil?
        shown = { "deref" => "p.*", "str_from_c" => "a.str_from_c" }[unsafe] || "@#{unsafe}"
        return [diag(exprs[0], "comptime code uses pointers (#{shown}), which it may not: eggc runs it whenever it checks the program, so it must be safe Egg")]
      end
      return [diag(exprs[0], "comptime code #{what}, which would make each build different")] unless what.nil?
      out, failure = run(c, Egg.links(@program, gen.uses_net?, gen.uses_threads?, gen.uses_random?))
      unless failure.nil?
        # Each expression's value is a line, flushed: one that failed as it
        # ran is the first without one (out is nil if it never ran).
        done = out.nil? ? 0 : out.count("\n")
        return [diag(exprs[done] || exprs[0], failure)]
      end
      # An empty struct prints nothing: its line is empty, and kept.
      lines = out.split("\n", -1)
      diags = []
      exprs.each_with_index do |e, i|
        line = lines[i]
        if line.nil?
          diags << diag(e, "the comptime program stopped before this expression gave a value")
          break
        end
        tokens = line.split(" ")
        t = e.info[:sig].ret
        if t.start_with?("!")
          id = tokens.shift.to_i
          if id != 0
            diags << diag(e, "comptime code returned error.#{@checker.error_names[id - 1]}")
            next
          end
          t = @types[t].inner
        end
        bad = nonfinite(tokens.join(" "), t)
        if bad
          diags << diag(e, "comptime code gave a float that is not finite (#{bad}), which a program cannot be written with")
          next
        end
        e.info[:lit] = literal(tokens, t, e.line, e.col)
      end
      diags
    end

    private

    # The first token of a value that is an infinity or NaN, or nil (only
    # floats print those, as C's %a does).
    def nonfinite(text, _t)
      text.split(" ").find { |tok| tok =~ /\A-?(inf|nan)/i }
    end

    def diag(e, message)
      Diagnostic.new("E160", message, e.line, e.col, file_of(e))
    end

    # The file the expression is in, as the checker names it.
    def file_of(e)
      @checker.modules[e.info[:sig].func.mod || ""]&.file
    end

    # Compiles and runs the C program c: its output, or why it gave none.
    def run(c, links)
      cc = ENV["CC"] || "cc"
      Dir.mktmpdir("egg-comptime", Egg.temp_dir) do |dir|
        src = File.join(dir, "comptime.c")
        exe = File.join(dir, Gem.win_platform? ? "comptime.exe" : "comptime")
        File.write(src, c)
        begin
          _, err, st = Open3.capture3(cc, "-std=c99", "-w", "-o", exe, src, *links.map { |l| "-l#{l}" })
        rescue SystemCallError => e
          return [nil, "the C compiler ('#{cc}') could not be run for the comptime program: #{e.message}"]
        end
        return [nil, "the C compiler ('#{cc}') failed on the comptime program: #{err.lines.first(3).join.strip}"] unless st.success?
        # The output goes to files, and the program is killed if it runs
        # too long (Timeout alone would leave it running).
        out_path = File.join(dir, "out")
        err_path = File.join(dir, "err")
        begin
          pid = Process.spawn({ "EGG_HASH_SEED" => "1" }, exe, out: out_path, err: err_path)
        rescue SystemCallError => e
          return [nil, "the comptime program could not be run: #{e.message}"]
        end
        deadline = Time.now + TIMEOUT
        status = nil
        while status.nil?
          _, status = Process.wait2(pid, Process::WNOHANG)
          next unless status.nil?
          if Time.now > deadline
            Process.kill("KILL", pid)
            Process.wait2(pid)
            return [File.read(out_path), "comptime code ran longer than #{TIMEOUT} seconds"]
          end
          sleep 0.01
        end
        out = File.read(out_path)
        errs = File.read(err_path)
        unless status.success?
          # To the end of its line, without a \r: on Windows the program
          # writes \r\n, which a native eggc reads as it is (Ruby on
          # Windows drops the \r).
          panic = errs[/egg panic: ([^\r\n]*)/, 1]
          return [out, panic.nil? ? "comptime code failed (#{status})" : "comptime code panicked: #{panic}"]
        end
        [out, nil]
      end
    end

    # The value of type t that tokens start with, as a literal the code
    # generator writes (typed and with the info the checker would give).
    def literal(tokens, t, line, col)
      info = @types[t]
      node = if %w[i8 i16 i32 i64 u8 u16 u32 u64 usize].include?(t)
               n = Integer(tokens.shift)
               n < 0 ? neg(n, t, line, col) : IntLit.new(n, line, col)
             elsif %w[f32 f64].include?(t)
               FloatLit.new(Float(tokens.shift).to_s, line, col)
             elsif t == "bool"
               BoolLit.new(tokens.shift == "1", line, col)
             elsif t == "str"
               len, hex = tokens.shift.split(":", 2)
               bytes = [hex.to_s].pack("H*")
               raise "comptime: str of #{len} bytes read as #{bytes.bytesize}" unless bytes.bytesize == len.to_i
               StrLit.new(bytes.force_encoding(Encoding::BINARY), line, col)
             else
               case info.kind
               when :enum
                 index = Integer(tokens.shift)
                 lit = EnumLit.new(info.members[index], line, col)
                 lit.info = { enum_index: index }
                 lit
               when :struct
                 fields = info.fields.map { |f, ft, _| [f, literal(tokens, ft, line, col), line, col] }
                 StructLit.new(nil, fields, line, col)
               when :array
                 items = Array.new(info.len) { literal(tokens, info.elem, line, col) }
                 ArrayLit.new(nil, items, line, col)
               when :buf
                 n = Integer(tokens.shift)
                 BufLit.new(Array.new(n) { literal(tokens, info.elem, line, col) }, line, col)
               when :opt
                 if tokens.shift == "1"
                   # The value itself: the generator wraps it (coerce).
                   inner = literal(tokens, info.inner, line, col)
                   return inner
                 end
                 NullLit.new(line, col)
               when :union
                 tag = Integer(tokens.shift)
                 member, ft, = info.fields[tag]
                 if ft == "void"
                   lit = EnumLit.new(member, line, col)
                   lit.info = { union_tag: tag }
                   lit
                 else
                   lit = StructLit.new(nil, [[member, literal(tokens, ft, line, col), line, col]], line, col)
                   lit.info = { union_tag: tag, member: member }
                   lit
                 end
               else raise "comptime: no literal of type #{t}"
               end
             end
      node.ty = t
      node.info ||= {}
      node
    end

    # -n, as the checker writes a negative constant: i64's minimum has no
    # positive i64, so its digits stand for it (ints.rb).
    def neg(n, t, line, col)
      digits = n == I64_MIN ? I64_MIN_DIGITS : -n
      operand = IntLit.new(digits, line, col)
      operand.ty = t
      operand.info = {}
      u = Unary.new("-", operand, line, col)
      u.info = { neg_lit: true }
      u
    end
  end
end
