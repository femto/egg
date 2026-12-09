# Type checker.
#
# Types are canonical strings: "i64", "bool", "str", "void", "Point",
# "Pair(i64)", "[3]i64", "[]i64", "!i64". `@types` maps each one to a TInfo
# with its structure. Two pseudo types: "type" (a type used as a value,
# compile time only) and "anyerror" (an error: an `error.X` literal, or e
# in `catch |e|`; it fits any `!T` and may be stored and passed). "error" marks an expression that already produced a diagnostic,
# so one mistake does not cascade into many.
#
# Every expression node gets `ty` (its type) and `info` (facts for the code
# generator). Generic functions and type functions are instantiated per
# set of comptime arguments by deep-copying their AST, so each instance
# is checked and annotated on its own (as Zig does).
#
# Like Zig, the checker rejects ambiguity rather than guessing:
#   - unused local variables            (E110)
#   - `var` that is never reassigned     (E111)
#   - a non-void result that is ignored  (E113)
#   - shadowing an outer name            (E106)
# Slices are second-class (E116): they exist only as parameters, local
# consts and function results, so a borrowed view can never outlive what it
# points into. A function result may be a slice of its read-only
# parameters; which ones its signature says (`from`, or the rule in
# slice_borrows), and its body is checked against that (E151), so a caller
# never looks into the body.
#
# Modules: the Loader has renamed every imported top-level name to
# "m.name"; `@mod` is the module whose code is being checked, and
# `qualify` turns a name as written there ("Point", "m.Point") into the
# global one. The checker also records, per function, the capabilities it
# uses directly and the functions it calls, for the capability check
# (caps.rb).
#
# Pointer operations and `extern fn` need `allow unsafe` in their own file
# (E131); unlike capabilities, this is not carried along calls.
#
# Buf(T) is an owned heap buffer. A struct or array holding one is owned
# too, and so is a union with an owned member. Owned values live in locals,
# parameters, results, struct fields, union members, arrays and buffers,
# but not behind pointers (E133); who
# owns each one at each point is checked afterwards, along every path
# through each function (own.rb).
#
# An `owned struct` (a resource, such as a database handle) is owned even
# without buffers. Only its own file may build one (Db{ ... }) or end one
# (@forget(v)), so elsewhere it ends only through its API. Without a
# `deinit` a.free cannot end it, so it lives in locals, parameters, results
# and struct fields, not in arrays or buffers (E141); with one, a.free
# calls it, and those are allowed.
#
# ?T is a T or null, unwrapped with `orelse`; an owned ?T, like an owned
# !T, must be unwrapped right away.

module Egg
  # sink: a sink parameter; sources: for a local slice (or a loop or if
  # capture), the variables it views, through other slices
  # borrow: :shared for `const r = &place`, :mut for `inout r = &place`
  VarInfo = Struct.new(:type, :mutable, :used, :mutated, :line, :col, :param, :inout, :sink, :sources, :borrow)
  # A comptime value parameter's value: type, an integer type, bool, str or
  # an enum; val, an Integer (or the digits of a u64 above i64), true or
  # false, the text, or the enum member's name. What is done with one is
  # in one place (cv_show, cv_mangle, cv_literal, cv_value), so another
  # kind of value adds a branch to each.
  CompVal = Struct.new(:type, :val)
  # params: [[type, mode]] (comptime parameters removed); ret: type
  # direct: capability -> [line, col, what] for its first direct use
  # calls: [[Sig, line, col]] for every call in the body
  # unused: names of parameters the body never reads (Egg allows them; C
  # warns, so codegen marks them used)
  # borrows: for a slice result ([]T, ?[]T, ![]T, !?[]T), the indexes of the
  # parameters it may view, from the signature alone (see slice_borrows)
  # checked_from: false when its `from` names a parameter wrongly (E152)
  Sig = Struct.new(:name, :params, :ret, :func, :c_name, :tenv, :this, :owner, :checked, :direct, :calls, :unused, :borrows, :checked_from)
  # fields: [[name, type, line]]; members (enum): names; member_lines: their lines
  # mod: prefix of the module that declares the type (for #line marks)
  # resource: an `owned struct`; deinit: its deinit method's Sig, if any
  # ext: an `extern struct`, whose fields are all C types
  TInfo = Struct.new(:canon, :kind, :fields, :members, :elem, :len, :inner, :c_name, :line, :col, :member_lines, :fn_line, :return_line, :mod, :resource, :deinit, :modes, :ext)

  # Raised while a comptime constant is worked out (comptime_now) where a
  # type or signature needs that same constant ([N]u8 with N the one).
  class NeedsConst < StandardError
    attr_reader :const
    def initialize(const)
      super(const)
      @const = const
    end
  end

  class TypeChecker
    # Io and Allocator are capability values: opaque, and only `main`
    # receives them (from the runtime); everything else is passed them.
    INT_TYPES = %w[i8 i16 i32 i64 u8 u16 u32 u64 usize].freeze
    # Literal ranges; usize is checked as u64 here, and a usize literal
    # above 32 bits against the target's real width (SIZE_MAX) at run time.
    # A u64's maximum is no Integer here (ints.rb): nil, and any value a
    # literal can have that is not negative fits.
    INT_RANGE = {
      "i8" => [-128, 127], "i16" => [-32_768, 32_767],
      "i32" => [-2_147_483_648, 2_147_483_647],
      "i64" => [I64_MIN, I64_MAX],
      "u8" => [0, 255], "u16" => [0, 65_535], "u32" => [0, 4_294_967_295],
      "u64" => [0, nil], "usize" => [0, nil]
    }.freeze
    FLOAT_TYPES = %w[f32 f64].freeze
    # The largest finite f32, and half its smallest subnormal (below it a
    # literal rounds to zero), for checking literals.
    F32_MAX = 3.4028234663852886e38
    F32_TINY = 7.006492321624085e-46
    PRIMS = (INT_TYPES + FLOAT_TYPES + %w[bool str void noreturn Io Allocator Fs Net Args Reader Writer DirReader TcpConn TcpListener UdpSocket Poller Waker Addr Threads Thread Atomic]).freeze
    CAP_TYPES = { "Io" => "io", "Allocator" => "alloc", "Fs" => "fs", "Net" => "net", "Threads" => "thread", "Args" => "args" }.freeze
    CAPABILITIES = %w[alloc args fs io net thread].freeze
    # Open files and sockets: owned values, made by an Fs or a Net and only
    # by one. They work like capability values, but main cannot receive them.
    FILE_TYPES = { "Reader" => "fs", "Writer" => "fs", "DirReader" => "fs", "TcpConn" => "net", "TcpListener" => "net", "UdpSocket" => "net", "Poller" => "net", "Waker" => "net", "Thread" => "thread", "Atomic" => "thread" }.freeze
    NET_ERRORS = %w[HostNotFound ConnectionRefused ConnectionReset AddressInUse TimedOut PermissionDenied IoFailed LineTooLong Closed].freeze
    # The errors of Fs methods, in the order the runtime numbers them from 1.
    FS_ERRORS = %w[NotFound PermissionDenied IsDirectory InvalidPath IoFailed AlreadyExists NotEmpty NotDirectory].freeze
    # What fs.stat returns: plain values, made into types when first named.
    FS_VALUE_TYPES = %w[Stat FileKind].freeze
    # What a Poller reports and is asked for: plain values, likewise.
    NET_VALUE_TYPES = %w[PollEvent Interest].freeze
    # Methods of capability values: name -> [parameter types, result]
    # ("printable" accepts numbers, bool, text and enums; "text" a str, a
    # []u8 or a Buf(u8), borrowed; "integer" any
    # integer type, "float" f32 or f64, "cstring" a *u8 to 0-terminated
    # bytes, read in an `allow unsafe` file).
    CAP_METHODS = {
      "Io" => { "print" => [["printable"], "void"], "eprint" => [["printable"], "void"],
                "read_line" => [%w[Allocator inout_buffer], "!bool"], "read_line_max" => [%w[Allocator inout_buffer i64], "!bool"],
                "read_all" => [["Allocator"], "!Buf(u8)"] },
      "Args" => { "len" => [[], "i64"], "get" => [["i64"], "str"], "env" => [["text"], "?str"] },
      "Net" => { "tcp_connect" => [%w[text i64], "!TcpConn"], "tcp_listen" => [%w[text i64], "!TcpListener"],
                 "udp_bind" => [%w[text i64], "!UdpSocket"], "resolve" => [%w[text i64], "!Addr"],
                 "poller" => [[], "!Poller"] },
      # A Poller owns the sockets added to it (add takes them) and answers
      # for each by its token; nothing it does blocks but wait.
      "Poller" => { "add" => [%w[TcpConn Interest], "!i64"], "add_listener" => [["TcpListener"], "!i64"],
                    "want" => [%w[i64 Interest], "!void"], "remove" => [["i64"], "!TcpConn"],
                    "wait" => [%w[Allocator inout_buffer i64], "!i64"], "accept" => [["i64"], "!?TcpConn"],
                    "read" => [%w[i64 Allocator inout_buffer i64], "!?i64"], "write" => [%w[i64 text], "!i64"],
                    "waker" => [[], "!Waker"], "close" => [[], "void"] },
      "Waker" => { "wake" => [[], "void"], "close" => [[], "void"] },
      "TcpConn" => { "read_line" => [%w[Allocator inout_buffer], "!bool"], "read_line_max" => [%w[Allocator inout_buffer i64], "!bool"],
                     "read_all" => [["Allocator"], "!Buf(u8)"],
                     "read" => [%w[Allocator inout_buffer i64], "!i64"], "write" => [["text"], "!void"],
                     "set_timeout" => [["i64"], "!void"], "peer_ip" => [["Allocator"], "!Buf(u8)"], "clone" => [[], "!TcpConn"], "close" => [[], "void"] },
      "TcpListener" => { "accept" => [[], "!TcpConn"], "port" => [[], "i64"], "close" => [[], "void"] },
      "UdpSocket" => { "recv_from" => [%w[Allocator inout_buffer i64], "!Addr"], "send_to" => [%w[Addr text], "!void"],
                       "set_timeout" => [["i64"], "!void"], "port" => [[], "i64"], "close" => [[], "void"] },
      "Addr" => { "port" => [[], "i64"] },
      "Threads" => { "spawn" => [[], "Thread"], "channel" => [[], "Receiver"], "share" => [[], "Shared"], "atomic" => [["i64"], "Atomic"], "map" => [[], "ConcurrentMap"] },
      # An i64 every thread holding a clone reaches; add returns the new
      # value and panics on overflow, as + does; swap and compare_swap
      # return the old one (compare_swap stored new if it was expected).
      "Atomic" => { "load" => [[], "i64"], "store" => [["i64"], "void"], "add" => [["i64"], "i64"], "swap" => [["i64"], "i64"],
                    "compare_swap" => [%w[i64 i64], "i64"], "clone" => [[], "Atomic"], "close" => [[], "void"] },
      "Thread" => { "join" => [[], "void"], "detach" => [[], "void"] },
      "Reader" => { "read_line" => [%w[Allocator inout_buffer], "!bool"], "read_line_max" => [%w[Allocator inout_buffer i64], "!bool"],
                    "read_all" => [["Allocator"], "!Buf(u8)"],
                    "read" => [%w[Allocator inout_buffer i64], "!i64"], "seek" => [["i64"], "!void"], "close" => [[], "void"] },
      "Writer" => { "print" => [["printable"], "!void"], "write" => [["text"], "!void"], "flush" => [[], "!void"], "close" => [[], "void"] },
      "DirReader" => { "next" => [%w[Allocator inout_buffer], "!bool"], "close" => [[], "void"] },
      "Fs" => { "read" => [%w[Allocator text], "!Buf(u8)"], "write" => [%w[text text], "!void"],
                "open" => [["text"], "!Reader"], "create" => [["text"], "!Writer"], "append" => [["text"], "!Writer"],
                "remove_file" => [["text"], "!void"], "remove_dir" => [["text"], "!void"], "rename" => [%w[text text], "!void"],
                "make_dir" => [["text"], "!void"], "open_dir" => [["text"], "!DirReader"], "stat" => [["text"], "!Stat"],
                "real_path" => [%w[Allocator text], "!Buf(u8)"] },
      "Allocator" => { "concat" => [%w[text text], "Buf(u8)"], "leak" => [["text_or_value"], "str"], "int_str" => [["integer"], "Buf(u8)"],
                       "float_str" => [["float"], "Buf(u8)"],
                       "append_str" => [%w[inout_buffer text], "void"], "append_int" => [%w[inout_buffer integer], "void"],
                       "append_float" => [%w[inout_buffer float], "void"],
                       "cstr" => [["str"], "*u8"], "str_from_c" => [["cstring"], "Buf(u8)"],
                       "alloc" => [%w[i64 element], "Buf(T)"], "free" => [["buffer"], "void"],
                       "resize" => [%w[inout_buffer i64 element], "void"],
                       "push" => [%w[inout_buffer element], "void"], "pop" => [["inout_buffer"], "?T"] }
    }.freeze
    # Type names the language defines; no declaration may take them.
    RESERVED_TYPES = (PRIMS + FS_VALUE_TYPES + NET_VALUE_TYPES + %w[Buf Sender Receiver TrySend Shared MultiArrayList ConcurrentMap MapEntry]).freeze
    ARITH_OPS = %w[+ - * / %].freeze
    ORDER_OPS = %w[< <= > >=].freeze
    # Integers only, both sides of one type.
    # +% -% *% wrap: the result modulo 2^bits of the type, never a panic.
    WRAP_OPS = %w[+% -% *%].freeze
    INT_OPS = (%w[% & | ^] + WRAP_OPS).freeze
    SHIFT_OPS = %w[<< >>].freeze
    # Builtins and how many arguments each takes.
    BUILTIN_ARITY = { "len" => 1, "sizeOf" => 1, "typeName" => 1, "splat" => 1, "as" => 2,
                      "replace" => 2, "take" => 1, "swap" => 3, "forget" => 1, "errorName" => 1, "compileError" => 1, "panic" => 1,
                      "ptrAdd" => 2, "ptrCast" => 2, "intFromPtr" => 1, "ptrFromInt" => 2, "strPtr" => 1,
                      "bufPtr" => 1, "sliceFromPtr" => 2, "parseF64" => 1, "secureZero" => 1,
                      "mulWide" => 2, "hashSeed" => 0, "hash" => 2, "eql" => 2, "keyBytes" => 2, "checkKey" => 1,
                      "floatBits" => 1, "hasDecl" => 2, "hasField" => 2, "typeInfo" => 1, "field" => 2, "clockNow" => 0, "clockMonotonic" => 0, "randomFill" => 1,
                      "comptimeAllocator" => 0, "errno" => 0 }.freeze
    # Builtins only the standard library may call: std/text's parse_float
    # is @parseF64, which the C library's strtod rounds; std/map hashes a
    # key with @hash under a seed of its own from @hashSeed; std/time's now
    # and monotonic are @clockNow and @clockMonotonic, and std/rand's fill
    # is @randomFill. @eql compares two keys as @hash sees them; @keyBytes
    # writes a key's canonical bytes, the definition both follow (for
    # std's own tests).
    STD_BUILTINS = %w[parseF64 hashSeed hash eql keyBytes checkKey clockNow clockMonotonic randomFill].freeze
    # Builtins that need `allow unsafe`.
    # @errno reads why a C call failed, so it goes with them.
    UNSAFE_BUILTINS = %w[ptrAdd ptrCast intFromPtr ptrFromInt strPtr bufPtr sliceFromPtr errno].freeze
    BUILTINS = BUILTIN_ARITY.keys.freeze

    # Names an extern fn may not take: C keywords, and the functions of the
    # C headers the generated code includes (redeclaring one with Egg's
    # types would not compile).
    C_RESERVED = %w[
      auto break case char const continue default do double else enum extern float for goto if inline int long
      register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while
      _Bool _Complex _Imaginary bool true false main
      remove rename tmpfile tmpnam fclose fflush fopen freopen setbuf setvbuf fprintf fscanf printf scanf snprintf
      sprintf sscanf vfprintf vfscanf vprintf vscanf vsnprintf vsprintf vsscanf fgetc fgets fputc fputs getc getchar
      gets putc putchar puts ungetc fread fwrite fgetpos fseek fsetpos ftell rewind clearerr feof ferror perror
      stdin stdout stderr
      atof atoi atol atoll strtod strtof strtold strtol strtoll strtoul strtoull rand srand calloc free malloc realloc
      abort atexit exit _Exit getenv system bsearch qsort abs labs llabs div ldiv lldiv mblen mbtowc wctomb mbstowcs
      wcstombs
      memcpy memmove strcpy strncpy strcat strncat memcmp strcmp strcoll strncmp strxfrm memchr strchr strcspn strpbrk
      strrchr strspn strstr strtok memset strerror strlen
      imaxabs imaxdiv strtoimax strtoumax wcstoimax wcstoumax
      NULL EOF BUFSIZ FILENAME_MAX FOPEN_MAX L_tmpnam SEEK_CUR SEEK_END SEEK_SET TMP_MAX _IOFBF _IOLBF _IONBF
      EXIT_FAILURE EXIT_SUCCESS RAND_MAX MB_CUR_MAX SIZE_MAX PTRDIFF_MIN PTRDIFF_MAX SIG_ATOMIC_MIN SIG_ATOMIC_MAX
      WCHAR_MIN WCHAR_MAX WINT_MIN WINT_MAX FILE fpos_t size_t div_t ldiv_t lldiv_t imaxdiv_t wchar_t
      __bool_true_false_are_defined
    ].freeze
    # Families of names those headers also define: int8_t, INT8_MAX,
    # INT64_C, PRId64, ...; and C's reserved _X and __x names.
    C_RESERVED_PATTERNS = [
      /\Au?int(_least|_fast)?\d+_t\z/, /\Au?int(ptr|max)_t\z/,
      /\AU?INT(_LEAST|_FAST)?\d+_(MIN|MAX|C)\z/, /\AU?INT(PTR|MAX)_(MIN|MAX|C)\z/,
      /\A(PRI|SCN)[a-zA-Z0-9_]+\z/, /\A_[A-Z_]/
    ].freeze
    # Prefixes of generated C names.
    C_PREFIXES = %w[egg_ fn_ ty_ v_ f_ m_ _t].freeze

    attr_accessor :reload, :ct_depth, :ct_pending
    attr_reader :ct_arms, :diagnostics, :types, :type_order, :concrete, :error_names, :main_sig, :modules, :externs, :comptimes, :closures

    def initialize(program)
      @program = program
      @diagnostics = []
      @types = {}          # canon -> TInfo
      @type_order = []     # canons in registration order
      @decls = {}          # name -> TypeDecl
      @consts = {}         # name -> ConstDecl
      @const_path = []     # consts being evaluated, to catch A = B, B = A
      @alias_types = {}    # alias name -> canon, once resolved
      @alias_path = []     # aliases being resolved, to catch A = B, B = A
      @type_fns = {}       # name -> Func returning `type`
      @generic_fns = {}    # name -> Func with comptime parameters
      @sigs = {}           # key -> Sig ("f", "Point.len", "max(i64)", "Pair(i64).sum")
      @concrete = []       # Sigs whose bodies are checked, in order: code to emit
      @comptimes = []      # ComptimeExprs, for the comptime program (comptime.rb)
      @in_comptime = 0     # how many comptime expressions are being checked
      @queue = []
      @error_names = []    # error.X names; the id of X is its index + 1
      @c_names = {}
      @scopes = []
      @tenv = {}
      @this = nil
      @current = nil
      @frames = []         # closures being checked, innermost last (check_fn_lit)
      @closures = []       # [FnLit, its Sig] for the ownership check, in order
      @closure_caps = {}.compare_by_identity # VarInfo of a closure local -> its captures
      @loop_depth = 0
      @registering = 0     # depth of register_decl calls under way
      @elem_checks = []    # E141 checks waiting for those to finish
      @externs = []        # Sigs of extern fns, every declaration, in order
      @ct_hits = 0         # names ct_subst replaced (a const from @typeInfo must be used)
      @cv_types = {}       # canons of type function instances with comptime values (Vec(3))
      @reload = nil        # loads the program afresh, for comptime_now (Egg.check sets it)
      @ct_depth = 0        # how many comptime_now checkers this one is inside
      @ct_pending = []     # comptime constants being worked out by the checkers this is inside
      @ct_now = {}         # comptime values worked out while checking, by what they come from
      @unavailable = {}.compare_by_identity # Sig -> the constant its signature needs (comptime_now)
      @ct_deferred = {}.compare_by_identity # Sigs a comptime_now checker checks once called
      @sig_errors = {}.compare_by_identity  # Sig -> errors of its signature, kept back until it is called
      @ct_arms = {}        # [module, line] of each arm of a switch on @typeInfo -> chosen by some instance
      @extern_c = {}       # C name -> Sig, to catch clashing declarations
      @modules = program.modules || { "" => ModuleInfo.new("", nil, nil, program.uses || [], {}, [], [], program.allows || [], program.links || []) }
      @mod = @modules[""]
      PRIMS.each { |p| @types[p] = TInfo.new(p, :prim) }
      FILE_TYPES.each_key do |t|
        info = @types[t]
        info.kind = :struct
        info.resource = true
        info.fields = []
      end
    end

    def check
      collect
      # Every constant is checked, whether anything uses it or not, once
      # the signatures are known: a `comptime f(...)` one, or one that
      # names it, calls f. A type or signature that needs a constant
      # before then evaluates it on the spot (const_type).
      @sigs_ready = true
      @consts.each_value { |c| const_type(c) }
      until @queue.empty?
        sig = @queue.shift
        check_body(sig)
      end
      check_main
      check_recursive_structs
      @diagnostics
    end

    def c_type_name(canon)
      @types[canon].c_name
    end

    private

    # ---- top level ----------------------------------------------------

    def collect
      @modules.each_value { |m| in_module(m.prefix) { check_uses(m) } }
      @program.types.each do |d|
        in_module(d.mod) do
          if @decls.key?(d.name) || RESERVED_TYPES.include?(base_name(d.name))
            builtin = RESERVED_TYPES.include?(base_name(d.name)) ? " (#{base_name(d.name)} is built in)" : ""
            err("E106", "type '#{d.name}' is defined more than once#{builtin}", d.line, d.col)
            next
          end
          @decls[d.name] = d
        end
      end
      (@program.consts || []).each do |c|
        in_module(c.mod) do
          if @decls.key?(c.name) || @consts.key?(c.name) || RESERVED_TYPES.include?(base_name(c.name))
            err("E106", "'#{base_name(c.name)}' is defined more than once", c.line, c.col)
            next
          end
          @consts[c.name] = c
        end
      end
      # const B = A, where A is a constant, parses as an alias of a type A.
      # const X = f(1), with f an ordinary function, parses as a type
      # function's instance; it is a value that is not a constant.
      changed = true
      while changed
        changed = false
        @decls.values.each do |d|
          next unless d.kind == :alias && d.members.is_a?(String)
          target = in_module(d.mod) { qualify(d.members) }
          next unless @consts.key?(target)
          @decls.delete(d.name)
          @consts[d.name] = ConstDecl.new(d.name, nil, Var.new(d.members, d.line, d.col), d.line, d.col, d.mod)
          changed = true
        end
      end
      @decls.values.each do |d|
        next unless d.kind == :alias && d.members.is_a?(GenericType)
        next unless @program.funcs.any? { |f| f.name == in_module(d.mod) { qualify(d.members.name) } && f.ret != "type" }
        @decls.delete(d.name)
        in_module(d.mod) { err("E150", "a top-level constant must be known when compiling; '#{d.members.name}(...)' is a call", d.line, d.col) }
        @consts[d.name] = ConstDecl.new(d.name, nil, nil, d.line, d.col, d.mod, "error")
      end
      @program.funcs.each do |f|
        in_module(f.mod) do
          # Buf(...) and MultiArrayList(...) always mean the built-in types, so no function may take the names.
          builtin = %w[Buf MultiArrayList].include?(base_name(f.name))
          if @decls.key?(f.name) || @consts.key?(f.name) || @sigs.key?(f.name) || @type_fns.key?(f.name) || @generic_fns.key?(f.name) || builtin
            err("E106", "function '#{f.name}' is defined more than once#{builtin ? " (#{base_name(f.name)} is built in)" : ''}", f.line, f.col)
            next
          end
          if !f.ext.nil?
            sig = new_sig(f.name, f, base_name(f.name), {}, nil, nil)
            sig.checked = true # no body
            @sigs[f.name] = sig
          elsif f.ret == "type"
            @type_fns[f.name] = f
          elsif f.params.any? { |p| p.mode == "comptime" }
            @generic_fns[f.name] = f
          else
            @sigs[f.name] = new_sig(f.name, f, c_name("fn_#{f.name}"), {}, nil, nil)
          end
        end
      end
      # Types first (so signatures can refer to them), then signatures.
      @decls.each_value do |d|
        begin
          decl_type(d)
        rescue NeedsConst
          nil # met again where it is used, which then cannot be worked out
        end
      end
      @program.funcs.each do |f|
        sig = @sigs[f.name]
        next if sig.nil? || sig.func != f
        before = @diagnostics.length
        begin
          build_sig(sig)
        rescue NeedsConst => x
          @unavailable[sig] = x.const
          next
        end
        # A comptime_now checker reports a signature's errors only if its
        # code calls the function.
        if @ct_depth > 0 && @diagnostics.length > before
          @sig_errors[sig] = @diagnostics.slice!(before..)
          next
        end
        if f.ext.nil?
          enqueue(sig)
        else
          in_module(f.mod) { check_extern(sig) }
        end
      end
    end

    # extern fn name(params) R [uses ...]: a C function called by its own
    # name. Only scalars and pointers cross, so the C types are exact.
    def check_extern(sig)
      f = sig.func
      return unless require_unsafe("extern fn", f.line, f.col)
      c = sig.c_name
      if C_RESERVED.include?(c) || C_RESERVED_PATTERNS.any? { |r| c.match?(r) } || C_PREFIXES.any? { |p| c.start_with?(p) }
        err("E132", "an extern fn cannot be named '#{c}': it is a C keyword, a name the C headers eggc includes declare, reserved in C, or uses a prefix of generated names", f.line, f.col)
        return
      end
      if f.params.any? { |p| !p.mode.nil? }
        err("E132", "an extern fn takes its parameters by value; no inout, sink or comptime", f.line, f.col)
        return
      end
      bad = sig.params.map(&:first).find { |t| t != "error" && !c_arg?(t) }
      bad ||= sig.ret unless sig.ret == "void" || sig.ret == "error" || c_arg?(sig.ret)
      unless bad.nil?
        err("E132", "an extern fn passes only integers, floats, bool, pointers to C types, function values and extern structs (and may return void), not #{bad}#{c_why(bad)}", f.line, f.col)
        return
      end
      f.ext.each do |u|
        if CAPABILITIES.include?(u.name)
          sig.direct[u.name] ||= [u.line, u.col, "extern fn #{c}"]
        else
          err("E128", "unknown capability '#{u.name}' (capabilities: #{CAPABILITIES.join(', ')})", u.line, u.col)
        end
      end
      other = @extern_c[c]
      if !other.nil? && (other.params != sig.params || other.ret != sig.ret)
        err("E132", "extern fn '#{c}' is declared elsewhere with a different signature", f.line, f.col)
        return
      end
      @extern_c[c] ||= sig
      # Every declaration is kept: each is checked against its own file's
      # capabilities, even when another file declares the same C function.
      @externs << sig
      @c_names[c] = true
    end

    # A type that crosses into C as itself: a C type other than an array,
    # which C does not pass by value.
    def c_arg?(t)
      @types[t]&.kind != :array && c_type?(t)
    end

    # A type C lays out as Egg does: an integer, a float, bool, a pointer
    # to a C type, a function value taking and giving them, an array of
    # one or an extern struct. A plain struct may hold str, slices or
    # buffers, and may be laid out differently some day; an enum's C type
    # is Egg's to choose.
    def c_type?(t)
      return true if num?(t) || t == "bool" || t == "error"
      info = @types[t]
      case info&.kind
      when :ptr then c_type?(info.inner)
      when :fn
        info.modes.none? && info.fields.all? { |ft| c_arg?(ft) } && (info.inner == "void" || c_arg?(info.inner))
      when :array then c_type?(info.elem)
      when :struct then info.ext == true
      else false
      end
    end

    # Why t is no C type, when it is a plain struct or holds or points to
    # one.
    def c_why(t)
      info = @types[t]
      info = @types[info.kind == :ptr ? info.inner : info.elem] while %i[ptr array].include?(info&.kind)
      return "" unless info&.kind == :struct && !info.ext
      "; declare #{base_name(info.canon)} as an extern struct for C to see it"
    end

    # `uses alloc, io`: known capabilities, each named once.
    def check_uses(m)
      seen = {}
      m.uses.each do |u|
        if !CAPABILITIES.include?(u.name)
          err("E128", "unknown capability '#{u.name}' (capabilities: #{CAPABILITIES.join(', ')})", u.line, u.col)
        elsif seen[u.name]
          err("E128", "capability '#{u.name}' is declared twice", u.line, u.col)
        end
        seen[u.name] = true
      end
      m.allows.each do |u|
        err("E131", "only `allow unsafe` exists, found `allow #{u.name}`", u.line, u.col) unless u.name == "unsafe"
      end
      m.links.each do |l|
        next unless require_unsafe("`link`", l.line, l.col)
        # Passed to the C compiler as -l<name>, so it must not read as a flag.
        if !l.name.valid_encoding?
          err("E138", "a library name must be valid UTF-8; this one has a byte that is not (from a \\xNN escape): write the part after -l, as in link \"m\" for -lm", l.line, l.col)
        elsif !l.name.match?(/\A[A-Za-z0-9_][A-Za-z0-9_.+-]*\z/)
          err("E138", "'#{l.name}' is not a library name: write the part after -l, as in link \"m\" for -lm", l.line, l.col)
        end
      end
    end

    # Is the current module `allow unsafe`?
    def unsafe?
      @mod.allows.any? { |u| u.name == "unsafe" }
    end

    # Pointer operations need `allow unsafe` in the file (E131).
    def require_unsafe(what, line, col)
      return true if unsafe?
      where = @mod.file.nil? ? "the file" : @mod.file
      err("E131", "#{what} needs `allow unsafe`: add it at the top of #{where}", line, col)
      false
    end

    # "*T", registered.
    def ptr_type(inner)
      canon = "*#{inner}"
      register(canon, :ptr, nil, nil).inner = inner
      canon
    end

    # The type a pointer type points to, or nil.
    def pointee(t)
      info = @types[t]
      info&.kind == :ptr ? info.inner : nil
    end

    # t without its optional levels: i64 for ??i64.
    def opt_base(t)
      t = @types[t].inner while !t.nil? && @types[t]&.kind == :opt
      t
    end

    # Methods are keyed apart from functions, which may be named "m.f".
    def method_key(owner, name)
      "#{owner}::#{name}"
    end

    def new_sig(name, func, c_name, tenv, this, owner)
      Sig.new(name, nil, nil, func, c_name, tenv, this, owner, false, {}, [])
    end

    # "m.Point" -> "Point"
    def base_name(name)
      i = name.rindex(".")
      i.nil? ? name : name[(i + 1)..]
    end

    # ---- top-level constants ------------------------------------------

    INT_CONST_OPS = %w[+ - * / % << >> & | ^].freeze

    # A use of the constant c, in a Var or a module's Field.
    def const_use(e, c)
      t = const_type(c)
      e.info ||= {}
      e.info[:const] = c
      t
    end

    # The constant's type, evaluating it the first time: c.lit becomes one
    # literal holding its value.
    def const_type(c)
      return c.ty unless c.ty.nil?
      if @const_path.include?(c.name)
        in_module(c.mod) { err("E150", "constant '#{base_name(c.name)}' is defined in terms of itself", c.line, c.col) }
        return c.ty = "error"
      end
      @const_path << c.name
      saved_scopes = @scopes
      saved_tenv = @tenv
      @scopes = [{}]
      @tenv = {}
      begin
        in_module(c.mod) { c.ty = eval_const(c) }
      ensure
        @scopes = saved_scopes
        @tenv = saved_tenv
        @const_path.pop
      end
      c.ty
    end

    def eval_const(c)
      declared = c.type.nil? ? nil : resolve_type(c.type, c.line, c.col)
      return "error" if declared == "error"
      if c.value.is_a?(ComptimeExpr)
        # const X = comptime f(...): any value comptime can give, once the
        # functions it may call are known (not in a type, such as [X]u8).
        unless @sigs_ready
          err("E150", "a `comptime` constant is not known while types and signatures are read (as in [N]T): use a literal or integer arithmetic there", c.line, c.col)
          return "error"
        end
        # Only here may it own memory: a static constant (check_comptime).
        @static_const = c.value
        t = check_expr(c.value, declared)
        expect_type(declared, t, c.value) unless declared.nil? || t == "error"
        c.lit = c.value
        return declared || t
      end
      unless declared.nil? || num?(declared) || %w[bool str].include?(declared) || @types[declared]&.kind == :enum
        err("E150", "a constant is a number, bool, str or enum, not a #{declared}", c.line, c.col)
        return "error"
      end
      v = c.value
      other = const_ref(v)
      unless other.nil?
        t = const_type(other)
        c.lit = other.lit
        return t if declared.nil? || t == "error"
        expect_type(declared, t, v)
        return declared
      end
      if int_const?(v)
        n = eval_int(v)
        return "error" if n.nil?
        lit = int_literal(n, c.line, c.col)
        c.lit = lit
        t = check_expr(lit, declared || "i64")
        expect_type(declared, t, v) unless declared.nil? || t == "error"
        return declared || t
      end
      plain = case v
              in FloatLit | StrLit | BoolLit | EnumLit then true
              in Unary[op: "-", operand: FloatLit] then true
              else false
              end
      # Built from a constant that already failed: that error is enough.
      return "error" if !plain && failed_const_inside?(v)
      unless plain
        if (w = wrap_inside(v))
          err("E150", "'#{w.op}' wraps at the width of a type, and constant arithmetic is exact, on i64: write the value, or compute it in a function", w.line, w.col)
          return "error"
        end
        err("E150", "a top-level constant must be known when compiling: a number, bool, text or enum literal, another constant, or integer arithmetic on those; to compute one, write `comptime f(...)`", v.line, v.col)
        return "error"
      end
      v.info ||= {}
      t = check_expr(v, declared)
      expect_type(declared, t, v) unless declared.nil? || t == "error"
      c.lit = v
      declared || t
    end

    # An integer, folded at compile time, as a literal to check against a
    # type. A negative value is -literal: -n of i64's minimum, or of a u64
    # above it (which only a float constant can be), is digits (ints.rb).
    def int_literal(n, line, col)
      lit = if n.is_a?(String) && n.start_with?("-")
              Unary.new("-", IntLit.new(n[1..], line, col), line, col)
            elsif n.is_a?(Integer) && n < 0
              Unary.new("-", IntLit.new(n == I64_MIN ? I64_MIN_DIGITS : -n, line, col), line, col)
            else
              IntLit.new(n, line, col)
            end
      lit.info = {}
      lit
    end

    # The constant e names, if it names one.
    def const_ref(e)
      q = case e
          in Var[name:] then qualify(name)
          in Field[obj: Var[name: m], name:] then @mod.aliases.key?(m) ? qualify("#{m}.#{name}") : nil
          else nil
          end
      q.nil? ? nil : @consts[q]
    end

    def failed_const_inside?(e)
      case e
      in Unary[operand:] then failed_const_inside?(operand)
      in Binary[lhs:, rhs:] then failed_const_inside?(lhs) || failed_const_inside?(rhs)
      else
        other = const_ref(e)
        !other.nil? && const_type(other) == "error"
      end
    end

    # The first wrapping operation (+% -% *%) in e, or nil.
    def wrap_inside(e)
      case e
      in Binary[op:, lhs:, rhs:] then WRAP_OPS.include?(op) ? e : (wrap_inside(lhs) || wrap_inside(rhs))
      in Unary[operand:] then wrap_inside(operand)
      in Call | Builtin | MethodCall
        found = nil
        e.args.each { |x| found ||= wrap_inside(x) }
        found
      else nil
      end
    end

    def int_const?(e)
      case e
      in IntLit then true
      in Unary[op: "-" | "~", operand:] then int_const?(operand)
      in Binary[op:, lhs:, rhs:] then INT_CONST_OPS.include?(op) && int_const?(lhs) && int_const?(rhs)
      else
        other = const_ref(e)
        return false if other.nil? || const_type(other) == "error" || !int?(other.ty)
        other.lit.is_a?(IntLit) || (other.lit.is_a?(Unary) && other.lit.operand.is_a?(IntLit))
      end
    end

    # The integer value of an int_const? expression, or nil after an error.
    # A u64 above i64 (digits, ints.rb) may be a constant, but arithmetic
    # works on i64 values, and one that overflows is an error.
    def eval_int(e)
      case e
      in IntLit[value:] then value
      in Unary[op:, operand:, line:, col:]
        x = eval_int(operand)
        return nil if x.nil?
        return(op == "-" ? -x : ~x) if x.is_a?(Integer) && !(op == "-" && x == I64_MIN)
        return Egg.neg_int(x) if op == "-" && x.is_a?(String)
        err("E150", "this constant overflows i64: constant arithmetic works on i64 values", line, col)
        nil
      in Binary[op:, lhs:, rhs:, line:, col:]
        x = eval_int(lhs)
        y = eval_int(rhs)
        return nil if x.nil? || y.nil?
        if x.is_a?(String) || y.is_a?(String)
          err("E150", "constant arithmetic works on i64 values; a u64 above i64 can only be written as it is", line, col)
          return nil
        end
        if %w[/ %].include?(op) && y.zero?
          err("E150", "a zero divisor in a constant", line, col)
          return nil
        end
        if %w[<< >>].include?(op) && (y.negative? || y > 63)
          err("E150", "a shift in a constant must be by 0 to 63", line, col)
          return nil
        end
        r = const_op(op, x, y)
        err("E150", "this constant overflows i64: constant arithmetic works on i64 values", line, col) if r.nil?
        r
      else
        lit = const_ref(e).lit
        lit.is_a?(IntLit) ? lit.value : Egg.neg_int(lit.operand.value)
      end
    end

    # x op y on i64 values, or nil when it overflows. Integer division
    # truncates toward zero, as in C.
    def const_op(op, x, y)
      case op
      when "+" then (y > 0 && x > I64_MAX - y) || (y < 0 && x < I64_MIN - y) ? nil : x + y
      when "-" then (y < 0 && x > I64_MAX + y) || (y > 0 && x < I64_MIN + y) ? nil : x - y
      when "*" then mul_fits?(x, y) ? x * y : nil
      when "/", "%"
        # i64's minimum / -1 overflows; its remainder is 0, as egg_mod says.
        return(op == "/" ? nil : 0) if x == I64_MIN && y == -1
        q = x / y
        q += 1 if x % y != 0 && (x < 0) != (y < 0)
        op == "/" ? q : x - y * q
      when "<<" then x > (I64_MAX >> y) || x < (I64_MIN >> y) ? nil : x << y
      when ">>" then x >> y
      when "&" then x & y
      when "|" then x | y
      else x ^ y
      end
    end

    # Does x * y fit an i64? Checked by division, as C's CERT rule does,
    # so that nothing passes 64 bits (i64's minimum itself is a product).
    def mul_fits?(x, y)
      if x > 0
        y > 0 ? x <= tdiv(I64_MAX, y) : y >= tdiv(I64_MIN, x)
      elsif y > 0
        x >= tdiv(I64_MIN, y)
      else
        x.zero? || y >= tdiv(I64_MAX, x)
      end
    end

    # a / b truncated toward zero (b is not 0, and not -1 with i64's minimum).
    def tdiv(a, b)
      q = a / b
      q += 1 if a % b != 0 && (a < 0) != (b < 0)
      q
    end

    def in_module(prefix)
      saved = @mod
      @mod = @modules[prefix || ""]
      yield
    ensure
      @mod = saved
    end

    # A name as written in the current module -> its global name: "Point"
    # declared here -> "m.Point"; "u.Point" with `const u = @import(...)`
    # -> that module's "Point". Anything else is returned unchanged (a
    # primitive, a local, or an unknown name the caller reports).
    def qualify(name)
      dot = name.index(".")
      if dot.nil?
        return @mod.names.include?(name) ? Egg.qualify(@mod, name) : name
      end
      prefix = @mod.aliases[name[0...dot]]
      return name if prefix.nil?
      target = @modules[prefix]
      rest = name[(dot + 1)..]
      target.names.include?(rest) ? Egg.qualify(target, rest) : name
    end

    # The module an expression names (`m` with `const m = @import(...)`),
    # or nil.
    def module_ref(e)
      return nil unless e.is_a?(Var) && lookup(e.name).nil?
      prefix = @mod.aliases[e.name]
      prefix.nil? ? nil : @modules[prefix]
    end

    def enqueue(sig)
      return if sig.checked
      # A checker of comptime_now checks only what its code calls.
      if @ct_depth > 0
        @ct_deferred[sig] = true
        return
      end
      sig.checked = true
      @queue << sig
    end

    # main returns void, i64 or !void, and takes only capability values
    # (each at most once), which the runtime creates.
    def check_main
      sig = @sigs["main"]
      if sig.nil?
        err("E109", "program has no 'main' function", 1, 1)
      else
        f = sig.func
        types = sig.params.map(&:first)
        bad = sig.params.any? { |t, mode| !CAP_TYPES.key?(t) || !mode.nil? } || types.uniq.length != types.length
        if bad
          err("E109", "'main' takes only capability values, each at most once, such as (io: Io, a: Allocator)", f.line, f.col)
        elsif !%w[void i64 !void].include?(sig.ret)
          err("E109", "'main' must return void, i64 or !void", f.line, f.col)
        end
      end
      @main_sig = sig
    end

    # Resolve parameter and return types of a signature (in its type env).
    def build_sig(sig)
      f = sig.func
      with_env(sig.tenv, sig.this, f.mod) do
        sig.params = []
        f.params.each do |p|
          next if p.mode == "comptime"
          t = resolve_type(p.type, p.line, p.col)
          if t == "void" || t == "noreturn" || t == "type"
            err("E108", t == "type" ? "only a comptime parameter can have type 'type'" : "a value cannot have type #{t}", p.line, p.col)
            t = "error"
          elsif owned_err?(t)
            err("E133", "a parameter cannot be a #{t}; unwrap it with #{unwrap_how(t)} and pass the #{@types[t].inner}", p.line, p.col)
            t = "error"
          elsif p.mode == "inout" && t.start_with?("[][]")
            # Its elements view what the caller's do: writing one could
            # leave a view of something that ends first.
            err("E116", "a slice of slices is read-only: '#{p.name}' cannot be inout", p.line, p.col)
            t = "error"
          elsif p.mode == "sink" && t != "error" && !owned?(t) && @types[t]&.kind != :fn && (sig.tenv.nil? || sig.tenv.empty?)
            # A sink function parameter may be kept: it takes only a named
            # function, never a closure.
            # In a generic instance T may or may not own something.
            err("E145", "'sink' takes ownership, but #{t} owns nothing; remove 'sink' (a plain parameter reads it)", p.line, p.col)
          end
          sig.params << [t, p.mode]
        end
        r = resolve_type(f.ret, f.line, f.col)
        if !slice_in(r).nil? && !f.ext.nil?
          err("E116", "an extern fn cannot return a slice; return a pointer and make the slice with @sliceFromPtr", f.line, f.col)
        elsif slice_in(r)&.start_with?("[][]")
          err("E116", "a function cannot return a slice of slices (#{r}); one is only made at a call, for a parameter", f.line, f.col)
        elsif r == "type"
          err("E120", "only a type function (`fn Name(comptime T: type) type`) returns 'type'", f.line, f.col)
        end
        sig.ret = r
        sig.borrows = slice_borrows(sig, r)
      end
    end

    # ---- types --------------------------------------------------------

    def with_env(tenv, this, mod)
      saved = [@tenv, @this, @mod]
      @tenv = tenv
      @this = this
      @mod = @modules[mod || ""]
      yield
    ensure
      @tenv, @this, @mod = saved
    end

    def register(canon, kind, line, col)
      info = @types[canon]
      return info unless info.nil?
      info = TInfo.new(canon, kind)
      info.line = line
      info.col = col
      info.c_name = c_name("ty_#{canon}")
      @types[canon] = info
      @type_order << canon
      info
    end

    # A unique C identifier derived from `base`.
    def c_name(base)
      clean = base.gsub(/[^A-Za-z0-9_]+/, "_").sub(/_+\z/, "")
      name = clean
      n = 2
      while @c_names.key?(name)
        name = "#{clean}_#{n}"
        n += 1
      end
      @c_names[name] = true
      name
    end

    # The canon of a declared type; an alias is the type it names.
    def decl_type(d)
      d.kind == :alias ? alias_type(d) : register_decl(d).canon
    end

    # const Name = T resolves T where it was written, whatever is being
    # checked now. A cycle is only one made of aliases: a struct on the way
    # is already registered, and containing itself is E119.
    def alias_type(d)
      return @alias_types[d.name] if @alias_types.key?(d.name)
      if @alias_path.include?(d.name)
        in_module(d.mod) { err("E119", "alias '#{base_name(d.name)}' is defined in terms of itself", d.line, d.col) }
        return @alias_types[d.name] = "error"
      end
      @alias_path.push(d.name)
      t = with_env({}, nil, d.mod) { resolve_type(d.members, d.line, d.col) }
      @alias_path.pop
      if t == "type"
        in_module(d.mod) { err("E108", "an alias names a value type, not 'type'", d.line, d.col) }
        t = "error"
      end
      @alias_types[d.name] ||= t
    end

    # Declarations reached from here start a fresh alias path.
    def outside_aliases
      saved = @alias_path
      @alias_path = []
      yield
    ensure
      @alias_path = saved
    end

    def register_decl(d)
      return @types[d.name] if @types.key?(d.name)
      info = register(d.name, d.kind, d.line, d.col)
      info.mod = d.mod || ""
      info.resource = d.owned == true
      info.ext = d.ext == true
      # A type is registered on first use, maybe from another module; its
      # own errors belong to its file.
      @registering += 1
      begin
        in_module(d.mod) { outside_aliases { register_members(d, info) } }
      rescue NeedsConst
        # Its fields need the comptime constant being worked out: it is
        # not registered at all, so every use of it meets that again.
        @types.delete(d.name)
        @type_order.delete(d.name)
        prefix = method_key(d.name, "")
        @sigs.delete_if { |k, _| k.start_with?(prefix) }
        raise
      ensure
        @registering -= 1
      end
      flush_elem_checks if @registering.zero?
      info
    end

    # E141 checks met while types are being registered wait until every
    # one is done: Node { kids: Buf(Node) } resolves Buf(Node) before
    # Node's deinit is known.
    def flush_elem_checks
      until @elem_checks.empty?
        elem, what, line, col, mod = @elem_checks.shift
        saved = @mod
        @mod = mod
        begin
          case what
          when :shared then shared_value_error(elem, line, col)
          when :cmap then shared_value_error(elem, line, col, "a ConcurrentMap's value")
          when :map_entry
            info = @types[elem]
            entry = @types["MapEntry(#{info.inner}, #{info.elem})"]
            entry.fields << ["val", cmap_value(info.elem, line, col), line] if entry.fields.length == 1
          when :soa then soa_elem_error(elem, line, col)
          when :owned_err then owned_place_error(elem, "a Buf element", line, col) if owned_err?(elem)
          else resource_elem_error(elem, what, line, col)
          end
        ensure
          @mod = saved
        end
      end
    end

    def register_members(d, info)
      if d.kind == :distinct
        register_distinct(d, info)
      elsif d.kind == :enum
        names = d.members.map(&:name)
        dup = names.find { |n| names.count(n) > 1 }
        err("E106", "enum member '#{dup}' is listed twice", d.line, d.col) unless dup.nil?
        info.members = names
        info.member_lines = d.members.map(&:line)
      elsif d.kind == :union
        with_env({}, d.name, d.mod) { info.fields = resolve_fields(d.members, true) }
        d.fns.each do |m|
          m.owner = d.name
          add_method(d.name, m, {}, d.name)
        end
      else
        with_env({}, d.name, d.mod) { info.fields = resolve_fields(d.members, false, info.ext) }
        d.fns.each do |m|
          m.owner = d.name
          add_method(d.name, m, {}, d.name)
        end
        set_deinit(d, info) if info.resource
      end
    end

    # const Name = distinct T: a new type made from a number type, bool or
    # str (or another distinct type, which is made from one), with its
    # operations and its methods. It does not mix with T or any other type.
    DISTINCT_BASES = (INT_TYPES + FLOAT_TYPES + %w[bool str]).freeze

    def register_distinct(d, info)
      base = with_env({}, d.name, d.mod) { resolve_type(d.members, d.line, d.col) }
      b = under(base)
      if base == d.name || b.nil?
        err("E119", "distinct type '#{base_name(d.name)}' is made from itself", d.line, d.col)
        b = "error"
      elsif b != "error" && !DISTINCT_BASES.include?(b)
        err("E108", "a distinct type is made from a number type, bool or str, not #{base}", d.line, d.col)
        b = "error"
      end
      info.inner = b
      d.fns.each do |m|
        m.owner = d.name
        add_method(d.name, m, {}, d.name)
      end
    end

    # An owned struct's `deinit`, which a.free calls: fn deinit(self: T)
    # void, or with a second parameter `a: Allocator`.
    def set_deinit(d, info)
      m = d.fns.find { |f| f.name == "deinit" }
      return if m.nil?
      sig = @sigs[method_key(d.name, "deinit")]
      return if sig.nil? || sig.params.nil?
      ok = sig.ret == "void" && sig.params[0] == [d.name, "sink"] &&
           (sig.params.length == 1 || (sig.params.length == 2 && sig.params[1] == ["Allocator", nil]))
      unless ok
        in_module(d.mod) do
          err("E143", "deinit of an owned struct must be fn deinit(sink self: #{d.name}) void, or take a second parameter a: Allocator: a.free calls it with nothing else", m.line, m.col)
        end
        return
      end
      info.deinit = sig
    end

    # Methods of plain types are checked eagerly; methods of a generic
    # instance only when called (lazy, as in Zig), so Stack(T) can have a
    # method that needs `>` on T and still be used with a T that has none.
    def add_method(owner, m, tenv, this, eager = true)
      key = method_key(owner, m.name)
      if @sigs.key?(key) || @types[owner]&.fields&.any? { |f, _| f == m.name }
        err("E106", "'#{m.name}' is defined more than once in #{owner}", m.line, m.col)
        return
      end
      # Methods of Vec(3) take its C name (ty_Vec__3 -> fn_Vec__3__len).
      base = @cv_types.key?(owner) ? @types[owner].c_name.sub("ty_", "") : owner
      sig = new_sig(m.name, m, c_name("fn_#{base}__#{m.name}"), tenv, this, owner)
      @sigs[key] = sig
      build_sig(sig)
      enqueue(sig) if eager
    end

    # Struct fields, or union members (a union member may have no payload:
    # its type is "void").
    # ext: an extern struct's, which hold only C types (E154).
    def resolve_fields(members, union = false, ext = false)
      fields = []
      members.each do |f|
        if fields.any? { |n, _| n == f.name }
          err("E106", "#{union ? 'member' : 'field'} '#{f.name}' is declared twice", f.line, f.col)
          next
        end
        if union && f.type.nil?
          fields << [f.name, "void", f.line]
          next
        end
        t = resolve_type(f.type, f.line, f.col)
        if t == "void" || t == "noreturn" || t == "type"
          err("E108", "a field cannot have type #{t}", f.line, f.col)
          t = "error"
        elsif ext && !c_type?(t)
          err("E154", "field '#{f.name}' of an extern struct cannot be a #{t}: its fields are integers, floats, bool, pointers to C types, function values, arrays of them and extern structs#{c_why(t)}", f.line, f.col)
          t = "error"
        elsif !slice_in(t).nil?
          err("E116", "a struct cannot hold a slice (#{t}); slices exist only as parameters, local consts and results", f.line, f.col)
          t = "error"
        elsif owned_err?(t)
          err("E133", "a #{union ? 'union' : 'struct'} cannot hold a #{t}; unwrap it with #{unwrap_how(t)} and store the #{@types[t].inner}", f.line, f.col)
          t = "error"
        end
        fields << [f.name, t, f.line]
      end
      fields
    end

    # Stat and FileKind, registered the first time either is named, so a
    # program that does not use them does not carry them.
    def fs_value_type(name)
      unless @types.key?("Stat")
        register("FileKind", :enum, nil, nil).members = %w[file dir other]
        register("Stat", :struct, nil, nil).fields = [%w[kind FileKind], %w[size i64], %w[modified i64]]
      end
      name
    end

    # PollEvent and Interest, the same way.
    def net_value_type(name)
      unless @types.key?("PollEvent")
        register("Interest", :enum, nil, nil).members = %w[read write read_write]
        register("PollEvent", :struct, nil, nil).fields = [%w[token i64], %w[readable bool], %w[writable bool], %w[hangup bool]]
      end
      name
    end

    # Source type -> canonical type string (registering composite types).
    def resolve_type(t, line, col)
      case t
      when String
        return @tenv[t] if @tenv.key?(t)
        return t if PRIMS.include?(t) || t == "type" || t == "anyerror"
        return fs_value_type(t) if FS_VALUE_TYPES.include?(t)
        return net_value_type(t) if NET_VALUE_TYPES.include?(t)
        if t == "Buf"
          err("E108", "Buf needs its element type: Buf(T), such as Buf(u8)", line, col)
          return "error"
        end
        if t == "MultiArrayList"
          err("E108", "MultiArrayList needs its element type: MultiArrayList(T), with T a struct", line, col)
          return "error"
        end
        q = qualify(t)
        decl = @decls[q]
        return decl_type(decl) unless decl.nil?
        if @type_fns.key?(q)
          err("E108", "'#{t}' is a type function; write #{t}(...) with its arguments", line, col)
        else
          err("E108", "unknown type '#{t}'#{module_hint(t)}", line, col)
        end
        "error"
      when ArrayType
        if t.len.nil?
          err("E108", "an array type needs a length; [_]T is only for array literals", line, col)
          return "error"
        end
        len = array_len(t.len, line, col)
        return "error" if len.nil?
        if len < 1
          err("E124", "an array needs at least one element", line, col)
          return "error"
        end
        elem = resolve_type(t.elem, line, col)
        return "error" if elem == "error"
        return value_type_error(elem, "an array element", line, col) unless storable?(elem)
        return owned_place_error(elem, "an array element", line, col) if owned_err?(elem)
        return "error" if resource_elem_error(elem, "an array element", line, col)
        canon = "[#{len}]#{elem}"
        info = register(canon, :array, line, col)
        info.elem = elem
        info.len = len
        canon
      when SliceType
        elem = resolve_type(t.elem, line, col)
        return "error" if elem == "error"
        # A slice of slices ([][]u8) is second-class like any slice: a
        # parameter, made at a call from an array literal of slices.
        return value_type_error(elem, "a slice element", line, col) unless storable?(elem) || elem.start_with?("[]")
        return owned_place_error(elem, "a slice element", line, col) if owned_err?(elem)
        canon = "[]#{elem}"
        info = register(canon, :slice, line, col)
        info.elem = elem
        canon
      when ErrType
        inner = resolve_type(t.inner, line, col)
        return "error" if inner == "error"
        if inner.start_with?("!") || inner == "type" || inner == "noreturn"
          err("E108", "!#{inner} is not a valid error union", line, col)
          return "error"
        end
        canon = "!#{inner}"
        info = register(canon, :err, line, col)
        info.inner = inner
        canon
      when OptType
        inner = resolve_type(t.inner, line, col)
        return "error" if inner == "error"
        # ??T and ?*T are two levels: null, or a value that is itself
        # null or not, as when a ?V is instantiated with V = ?T or *T.
        unless (storable?(inner) || !slice_in(inner).nil?) && !inner.start_with?("!")
          err("E108", "?#{inner} is not a valid optional", line, col)
          return "error"
        end
        # An owned ?T is unwrapped where it is made, so it is never
        # wrapped again.
        if owned_err?(inner)
          err("E133", "?#{inner} cannot be made: a #{inner} must be unwrapped right away with orelse", line, col)
          return "error"
        end
        opt_type(inner)
      when GenericType
        f = %w[Buf Sender Receiver TrySend Shared ConcurrentMap MapEntry MultiArrayList].include?(t.name) ? nil : @type_fns[qualify(t.name)]
        unless f.nil?
          args = type_fn_args(f, t.args, line, col, t.name)
          return args.nil? ? "error" : instantiate_type_fn(qualify(t.name), args, line, col, t.name)
        end
        if (bad = t.args.find { |a| !type_node?(a) })
          err("E108", "#{t.name}(...) takes types", bad.line, bad.col)
          return "error"
        end
        args = t.args.map { |a| resolve_type(a, line, col) }
        return "error" if args.include?("error")
        return buf_type(args, line, col) if t.name == "Buf"
        return chan_type(t.name, args, line, col) if %w[Sender Receiver].include?(t.name)
        return try_send_type(args, line, col) if t.name == "TrySend"
        return shared_type(args, line, col) if t.name == "Shared"
        return cmap_type(args, line, col) if t.name == "ConcurrentMap"
        return map_entry_of(args, line, col) if t.name == "MapEntry"
        return soa_type(args, line, col) if t.name == "MultiArrayList"
        instantiate_type_fn(qualify(t.name), args, line, col, t.name)
      when PtrType
        inner = resolve_type(t.inner, line, col)
        return "error" if inner == "error"
        return value_type_error(inner, "a pointer's target", line, col) unless storable?(inner)
        return owned_place_error(inner, "a pointer's target", line, col) if owned_or_err?(inner)
        ptr_type(inner)
      when FnType
        params = t.params.map { |p| resolve_type(p, line, col) }
        ret = resolve_type(t.ret, line, col)
        return "error" if params.include?("error") || ret == "error"
        bad = params.find { |p| p == "void" || p == "noreturn" || p == "type" }
        return value_type_error(bad, "a function parameter", line, col) unless bad.nil?
        if ret == "type"
          err("E108", "a function type cannot return #{ret}", line, col)
          return "error"
        end
        # As in a function: T may or may not own something in a generic one.
        known = @registering.zero? && (@tenv.nil? || @tenv.empty?) && !generic_instance?
        wasted = known ? params.each_index.find { |i| t.modes[i] == "sink" && !owned?(params[i]) && @types[params[i]]&.kind != :fn } : nil
        unless wasted.nil?
          err("E145", "'sink' takes ownership, but #{params[wasted]} owns nothing; remove 'sink'", line, col)
          return "error"
        end
        fn_type(params, ret, t.modes)
      when ThisType
        return @this unless @this.nil?
        err("E108", "@This() is only valid inside a struct", line, col)
        "error"
      else
        raise "typecheck: unknown type node #{t.inspect}"
      end
    end

    # Is the function being checked an instance of a generic one (or a
    # method of a type function's struct), where T may be any type?
    def generic_instance?
      !@current.nil? && !@current.tenv.nil? && !@current.tenv.empty?
    end

    # TrySend(T), what tx.try_send(v) did with v: .sent, or .full and
    # .closed, which give it back. A union of its own for each T, owned
    # when T is, so a switch must take v back on both.
    def try_send_type(args, line, col)
      if args.length != 1
        err("E104", "TrySend takes one type argument, but #{args.length} were given", line, col)
        return "error"
      end
      t = args[0]
      return "error" if t == "error"
      return value_type_error(t, "a channel's value", line, col) unless storable?(t)
      return owned_place_error(t, "a channel's value", line, col) if owned_err?(t)
      canon = "TrySend(#{t})"
      return canon if @types.key?(canon)
      info = register(canon, :union, line, col)
      info.fields = [["sent", "void", line], ["full", t, line], ["closed", t, line]]
      info.mod = ""
      canon
    end

    # Sender(T), Receiver(T): the two ends of a channel, owned. Types of
    # their own for each T, with methods like a capability value's.
    def chan_type(name, args, line, col)
      if args.length != 1
        err("E104", "#{name} takes one type argument, but #{args.length} were given", line, col)
        return "error"
      end
      t = args[0]
      return "error" if t == "error"
      return value_type_error(t, "a channel's value", line, col) unless storable?(t)
      return owned_place_error(t, "a channel's value", line, col) if owned_err?(t)
      canon = "#{name}(#{t})"
      info = register(canon, :struct, line, col)
      info.resource = true
      info.fields = []
      info.elem = t
      info.mod = ""
      canon
    end

    def chan_end?(t)
      info = @types[t]
      info&.kind == :struct && !info.elem.nil?
    end
    public :chan_end?

    # Shared(T): a T no thread may change, which every thread holding a
    # clone may copy out. Owned, like a channel's end, and laid out like
    # one (a pointer to the T and its count of holders).
    def shared_type(args, line, col)
      if args.length != 1
        err("E104", "Shared takes one type argument, but #{args.length} were given", line, col)
        return "error"
      end
      t = args[0]
      return "error" if t == "error"
      return value_type_error(t, "a shared value", line, col) unless storable?(t)
      return owned_place_error(t, "a shared value", line, col) if owned_err?(t)
      # A struct still being registered (Node { next: Shared(Node) }) has
      # no fields yet: checked once every type is.
      if @registering.positive?
        @elem_checks << [t, :shared, line, col, @mod]
      elsif shared_value_error(t, line, col)
        return "error"
      end
      canon = "Shared(#{t})"
      info = register(canon, :struct, line, col)
      info.resource = true
      info.fields = []
      info.elem = t
      info.mod = ""
      canon
    end

    # E155 for a T no Shared(T) can hold.
    def shared_value_error(t, line, col, what = "a shared value")
      r = any_resource(t)
      unless r.nil?
        held = r == t ? "" : " (it holds a #{r})"
        err("E155", "#{what} cannot be a #{t}#{held}: #{r} is an owned struct, which copying could not duplicate; share the data it holds", line, col)
        return true
      end
      p = ptr_in(t)
      return false if p.nil?
      err("E155", "#{what} cannot hold a pointer (#{p}): what it points at could change under other threads", line, col)
      true
    end

    # ConcurrentMap(K, V): a hash map every thread holding one reads and
    # changes, a handle like a Shared(T). K is text (str or Buf(u8), the
    # map keeping a copy) or an integer. A V that owns nothing is kept in
    # place and read as a copy; any other is kept as a Shared(V), and read
    # as another holder of it. info.elem is V, info.inner K.
    def cmap_type(args, line, col)
      if args.length != 2
        err("E104", "ConcurrentMap takes a key type and a value type, but #{args.length} were given", line, col)
        return "error"
      end
      k, v = args
      return "error" if k == "error" || v == "error"
      why = key_error(k)
      unless why.nil?
        err("E157", why, line, col)
        return "error"
      end
      return value_type_error(v, "a ConcurrentMap's value", line, col) unless storable?(v)
      return owned_place_error(v, "a ConcurrentMap's value", line, col) if owned_err?(v)
      if @registering.positive?
        @elem_checks << [v, :cmap, line, col, @mod]
      elsif shared_value_error(v, line, col, "a ConcurrentMap's value")
        return "error"
      end
      canon = "ConcurrentMap(#{k}, #{v})"
      info = register(canon, :struct, line, col)
      info.resource = true
      info.fields = []
      info.elem = v
      info.inner = k
      info.mod = ""
      canon
    end

    def cmap?(t)
      t.start_with?("ConcurrentMap(") && chan_end?(t)
    end
    public :cmap?

    def cmap_text_key?(k)
      k == "str" || k == "Buf(u8)"
    end
    public :cmap_text_key?

    # What a map with values of type v gives for one: v itself when it owns
    # nothing, else a Shared(v).
    def cmap_value(v, line = nil, col = nil)
      owned?(v) ? shared_type([v], line, col) : v
    end
    public :cmap_value

    # MapEntry(K, V): what entries gives for each pair, a key of the
    # caller's own (text as a Buf(u8)) and the value as get gives it.
    def map_entry_type(t, line, col)
      info = @types[t]
      k = cmap_text_key?(info.inner) ? resolve_type(GenericType.new("Buf", ["u8"]), line, col) : info.inner
      canon = "MapEntry(#{info.inner}, #{info.elem})"
      return canon if @types.key?(canon)
      e = register(canon, :struct, line, col)
      e.mod = ""
      if @registering.positive?
        # Whether V owns something (so the value is a Shared(V)) is known
        # once the types being registered are: Node(T) with a field of
        # Buf(MapEntry(i64, @This())). The key alone until then.
        e.fields = [["key", k, line]]
        @elem_checks << [t, :map_entry, line, col, @mod]
      else
        e.fields = [["key", k, line], ["val", cmap_value(info.elem, line, col), line]]
      end
      canon
    end

    # MapEntry(K, V) as written: the entry type of a ConcurrentMap(K, V).
    def map_entry_of(args, line, col)
      if args.length != 2
        err("E104", "MapEntry takes a key type and a value type, but #{args.length} were given", line, col)
        return "error"
      end
      t = cmap_type(args, line, col)
      t == "error" ? "error" : map_entry_type(t, line, col)
    end

    # threads.map(K, V): a new, empty ConcurrentMap(K, V).
    def check_map(e, args, line, col)
      @current.direct["thread"] ||= [line, col, "Threads.map"]
      if args.length != 2
        err("E104", "'map' takes a key type and a value type, but #{args.length} were given", line, col)
        return check_all_error(args)
      end
      k = type_arg(args[0])
      v = type_arg(args[1])
      return "error" if k == "error" || v == "error"
      t = cmap_type([k, v], line, col)
      return "error" if t == "error"
      e.info[:cap_method] = "Threads.map"
      e.info[:args] = []
      e.info[:params] = []
      t
    end

    CMAP_METHODS = %w[get put put_new take remove contains count add put_if remove_if entries clone close].freeze

    def check_cmap_method(e, obj, t, name, args, line, col)
      info = @types[t]
      k = info.inner
      v = info.elem
      ve = cmap_value(v, line, col)
      @current.direct["thread"] ||= [line, col, "ConcurrentMap.#{name}"]
      unless CMAP_METHODS.include?(name)
        err("E122", "ConcurrentMap has no method '#{name}' (methods: #{CMAP_METHODS.join(', ')})", line, col)
        return check_all_error(args)
      end
      check_borrowed(obj, t) unless name == "close"
      # A text key is any text, passed as a []u8.
      key = [cmap_text_key?(k) ? resolve_type(SliceType.new("u8"), line, col) : k, nil]
      value = [v, owned?(v) ? "sink" : nil]
      al = ["Allocator", nil]
      params = case name
               when "get", "take", "remove", "contains" then [key]
               when "put", "put_new" then [al, key, value]
               when "add" then [al, key, ["i64", nil]]
               when "put_if" then [al, key, [ve, nil], value]
               when "remove_if" then [key, [ve, nil]]
               when "entries" then [al]
               else []
               end
      if name == "add" && v != "i64"
        err("E103", "'add' adds to the values of a ConcurrentMap(#{k}, i64), not of #{t}", line, col)
        return check_all_error(args)
      end
      if %w[put_if remove_if].include?(name) && !owned?(v) && !cmap_comparable?(v)
        err("E103", "'#{name}' compares the value with ==, which a #{v} does not have", line, col)
        return check_all_error(args)
      end
      check_args(Sig.new(name, params, "void"), args, name, line, col)
      @current.direct["alloc"] ||= [line, col, "ConcurrentMap.#{name}"] if params.first == al
      e.info[:cap_method] = "ConcurrentMap.#{name}"
      e.info[:args] = args
      e.info[:params] = params
      case name
      when "get", "put", "take" then opt_type(ve)
      when "put_new", "remove", "contains", "put_if", "remove_if" then "bool"
      when "count", "add" then "i64"
      when "entries" then buf_type([map_entry_type(t, line, col)], line, col)
      when "clone" then t
      else "void"
      end
    end

    def text_type?(t)
      t == "str" || t == "[]u8" || t == "Buf(u8)"
    end

    # A map key, checked: text, or anything key_error accepts.
    def key_arg(k)
      t = slice_expr?(k) ? check_slice_arg(k, nil) : check_expr(k)
      return t if t == "error"
      why = key_error(t)
      err("E157", why, k.line, k.col) unless why.nil?
      check_borrowed(k, t) if owned?(t)
      t
    end

    # Why t cannot be a map key, or nil. A key is hashed and compared by
    # its canonical bytes: an integer as its type's width of bytes, least
    # significant first; a bool as 0 or 1; an enum as its member's index
    # (4 bytes); a union as its member's index, then that member; a
    # struct as its fields, an array as its elements, in order; text as
    # its bytes, after its length (8 bytes) inside another key (never
    # padding). Text inside another key is a Buf(u8), which a map can copy.
    def key_error(t, top = true, seen = {})
      return nil if INT_TYPES.include?(under(t)) || under(t) == "bool"
      return nil if top && (text_type?(t) || str_like?(t))
      return "a #{t} inside a map key would point at text the map does not own; make the field a Buf(u8)" if str_like?(t)
      return nil if t == "Buf(u8)"
      if FLOAT_TYPES.include?(t)
        return "#{t} cannot be a map key: NaN is not equal to itself and -0.0 is equal to 0.0, so equal keys could hash apart; key by @floatBits(x), the #{t == "f32" ? "u32" : "u64"} of its bits, or by a scaled integer"
      end
      info = @types[t]
      return "#{t} cannot be a map key" if info.nil?
      return "#{t} cannot be a map key: a pointer's address says nothing of what it points at; key by an id or a name" if info.kind == :ptr
      return "a map key cannot hold a #{t}: key by an id, a number or text that names it" if info.resource || FILE_TYPES.key?(t)
      return nil if seen[t]
      seen[t] = true
      case info.kind
      when :enum then nil
      when :struct
        (info.fields || []).each do |f, ft, _|
          why = key_error(ft, false, seen)
          return "#{t} cannot be a map key: field '#{f}' #{key_part(ft, why)}" unless why.nil?
        end
        nil
      when :array
        why = key_error(info.elem, false, seen)
        why.nil? ? nil : "#{t} cannot be a map key: #{why}"
      when :union
        (info.fields || []).each do |m, ft, _|
          next if ft == "void"
          why = key_error(ft, false, seen)
          return "#{t} cannot be a map key: member '#{m}' #{key_part(ft, why)}" unless why.nil?
        end
        nil
      when :opt, :err then "#{t} cannot be a map key: unwrap it, or key by a union with a member for null"
      else "#{t} cannot be a map key"
      end
    end
    public :key_error

    # "is a f32: ..." for a part of type ft that key_error refused.
    def key_part(ft, why)
      prefix = "#{ft} cannot be a map key: "
      why.start_with?(prefix) ? "is a #{ft}: #{why[prefix.length..]}" : "is a #{ft}: #{why}"
    end

    # Values put_if and remove_if compare in the map: those == takes.
    def cmap_comparable?(v)
      INT_TYPES.include?(v) || FLOAT_TYPES.include?(v) || %w[bool str].include?(v) || @types[v]&.kind == :enum
    end

    # A Shared(T) or an Atomic: a handle that a.free ends as close does,
    # by dropping its count of holders (the last frees what it holds), so
    # it may live in a Buf or a struct like a buffer.
    def self_ending?(t)
      shared?(t) || t == "Atomic" || cmap?(t)
    end
    public :self_ending?

    # Does t hold a Shared(T) or an Atomic, at any depth?
    def handle_in?(t, seen = {})
      return false if seen[t]
      seen[t] = true
      return true if self_ending?(t)
      info = @types[t]
      case info&.kind
      when :array, :buf, :soa then handle_in?(info.elem, seen)
      when :struct, :union
        return false if info.resource
        (info.fields || []).any? { |_, ft, _| ft != "void" && handle_in?(ft, seen) }
      when :err, :opt then info.inner != "void" && handle_in?(info.inner, seen)
      else false
      end
    end

    def shared?(t)
      t.start_with?("Shared(") && chan_end?(t)
    end
    public :shared?

    # The pointer type t is or holds, or nil.
    def ptr_in(t, seen = {})
      return nil if seen[t]
      seen[t] = true
      info = @types[t]
      case info&.kind
      when :ptr then t
      when :array, :buf, :soa, :opt, :err
        inner = info.elem || info.inner
        inner.nil? || inner == "void" ? nil : ptr_in(inner, seen)
      when :struct, :union
        (info.fields || []).each do |_, ft, _|
          next if ft == "void"
          r = ptr_in(ft, seen)
          return r unless r.nil?
        end
        nil
      end
    end

    # ?T: a T or null.
    def opt_type(inner)
      canon = "?#{inner}"
      register(canon, :opt, nil, nil).inner = inner
      canon
    end

    # "fn(i64, bool) i64", registered: params in fields, result in inner.
    def fn_type(params, ret, modes)
      shown = params.each_with_index.map { |p, i| [modes[i], p].compact.join(" ") }
      canon = "fn(#{shown.join(', ')}) #{ret}"
      info = register(canon, :fn, nil, nil)
      info.fields = params
      info.inner = ret
      info.modes = modes
      canon
    end

    # The [type, mode] of each parameter of a function type.
    def fn_params(info)
      info.fields.each_with_index.map { |t, i| [t, info.modes[i]] }
    end

    def storable?(t)
      !(t == "void" || t == "noreturn" || t == "type" || !slice_in(t).nil?)
    end

    # Buf(T): an owned buffer of T. Its elements may be owned too.
    def buf_type(args, line, col)
      if args.length != 1
        err("E104", "Buf takes one type argument, its element type, but #{args.length} were given", line, col)
        return "error"
      end
      elem = args[0]
      return value_type_error(elem, "a Buf element", line, col) unless storable?(elem)
      # ?Node while Node is being registered: whether Node owns anything is
      # known once it is (as for E141 below).
      if %i[err opt].include?(@types[elem]&.kind) && @registering.positive?
        @elem_checks << [elem, :owned_err, line, col, @mod]
      elsif owned_err?(elem)
        return owned_place_error(elem, "a Buf element", line, col)
      end
      return "error" if resource_elem_error(elem, "a Buf element", line, col)
      canon = "Buf(#{elem})"
      register(canon, :buf, line, col).elem = elem
      canon
    end

    # MultiArrayList(T): the elements of the struct T kept as one column per field
    # (a struct of arrays), in one allocation. Owned, like a buffer. Its
    # fields must own nothing.
    def soa_type(args, line, col)
      if args.length != 1
        err("E104", "MultiArrayList takes one type argument, its element struct, but #{args.length} were given", line, col)
        return "error"
      end
      t = args[0]
      info = @types[t]
      unless info&.kind == :struct && !info.resource && !chan_end?(t) && !FILE_TYPES.key?(t) && !CAP_METHODS.key?(t)
        err("E156", "MultiArrayList needs a struct of plain values, found #{t}", line, col)
        return "error"
      end
      # A struct still being registered has no fields yet.
      if @registering.positive?
        @elem_checks << [t, :soa, line, col, @mod]
      elsif soa_elem_error(t, line, col)
        return "error"
      end
      canon = "MultiArrayList(#{t})"
      register(canon, :soa, line, col).elem = t
      canon
    end

    # E156 for a struct T no MultiArrayList(T) can hold.
    def soa_elem_error(t, line, col)
      fields = @types[t].fields || []
      if fields.empty?
        err("E156", "MultiArrayList(#{t}) needs a struct with fields, but #{t} has none", line, col)
        return true
      end
      # A field may own memory, as a Buf's element may (E141 for an owned
      # struct a.free could not end).
      fields.any? { |_, ft, _| resource_elem_error(ft, "a MultiArrayList field", line, col) }
    end

    def soa?(t)
      @types[t]&.kind == :soa
    end
    public :soa?

    # An owned value: a buffer, or a struct or array holding one. It is
    # moved, not copied (own.rb). seen: the structs and unions on the way
    # here, so that one containing itself (E119, reported elsewhere) ends.
    def owned?(t, seen = nil)
      info = @types[t]
      return false if info.nil?
      case info.kind
      when :buf, :soa then true
      when :array then owned?(info.elem, seen)
      when :struct, :union
        return true if info.resource
        fields = info.fields || []
        return false if fields.empty?
        seen ||= {}
        return false if seen[t]
        seen[t] = true
        fields.any? { |_, ft, _| ft != "void" && owned?(ft, seen) }
      else false
      end
    end
    public :owned?

    # The `owned struct` without a deinit that t is or holds (in a field
    # or element, at any depth), or nil: what a.free cannot end. One with a
    # deinit ends its own fields.
    def resource_in(t, seen = {})
      return nil if seen[t]
      seen[t] = true
      info = @types[t]
      return nil if info.nil?
      case info.kind
      when :array, :buf, :soa then resource_in(info.elem, seen)
      when :struct
        return(info.deinit.nil? && !self_ending?(t) ? t : nil) if info.resource
        (info.fields || []).each do |_, ft, _|
          r = resource_in(ft, seen)
          return r unless r.nil?
        end
        nil
      when :union
        (info.fields || []).each do |_, ft, _|
          r = resource_in(ft, seen)
          return r unless r.nil?
        end
        nil
      else nil
      end
    end

    # Methods that take an owned struct t by value (self: T): the ways its
    # API ends one, for messages.
    def enders(t)
      @sigs.values.select { |g| g.owner == t && g.params&.first == [t, "sink"] }.map(&:name)
    end
    public :enders

    # The owned struct, with a deinit or not, that t is or holds, or nil.
    def any_resource(t, seen = {})
      return nil if seen[t]
      seen[t] = true
      info = @types[t]
      case info&.kind
      when :array, :buf, :soa then any_resource(info.elem, seen)
      when :err, :opt then info.inner == "void" ? nil : any_resource(info.inner, seen)
      when :struct, :union
        return t if info.resource
        info.fields.each do |_, ft, _|
          r = any_resource(ft, seen)
          return r unless r.nil?
        end
        nil
      end
    end

    # The deinit methods a.free runs to free a value of type t.
    def deinits(t, out = [], seen = {})
      return out if seen[t]
      seen[t] = true
      info = @types[t]
      case info&.kind
      when :array, :buf, :soa then deinits(info.elem, out, seen)
      when :struct
        if info.resource
          out << info.deinit unless info.deinit.nil?
        else
          info.fields.each { |_, ft, _| deinits(ft, out, seen) }
        end
      when :union
        info.fields.each { |_, ft, _| deinits(ft, out, seen) }
      end
      out
    end

    # Declared in the file being checked?
    def own_type?(t)
      return false if FILE_TYPES.key?(t) || chan_end?(t)
      (@types[t].mod || "") == (@mod.prefix || "")
    end

    def resource_elem_error(elem, what, line, col)
      if @registering.positive?
        @elem_checks << [elem, what, line, col, @mod]
        return false
      end
      r = resource_in(elem)
      return false if r.nil?
      held = r == elem ? "" : " (it holds a #{r})"
      err("E141", "#{what} cannot be a #{elem}#{held}: #{r} is an owned struct without a deinit, so a.free could not end it; give #{r} a deinit method, or keep it in a local or a struct field", line, col)
      true
    end

    # !T or ?T with an owned T, or a wrapper of one (!?Buf(u8)): it must be
    # unwrapped right away.
    def owned_err?(t)
      info = @types[t]
      %i[err opt].include?(info&.kind) && (owned?(info.inner) || owned_err?(info.inner))
    end

    def unwrap_how(t)
      @types[t].kind == :opt ? "orelse" : "try or catch"
    end

    def owned_or_err?(t)
      owned?(t) || owned_err?(t)
    end

    def owned_place_error(t, what, line, col)
      err("E133", "#{what} cannot be a #{t}; owned values live in locals, parameters, results, struct fields, union members, arrays and buffers", line, col)
      "error"
    end

    # Borrowing from an owned value (b[i], b[lo..], @len(b), for (b), v.f)
    # needs a place that owns it: a temporary would never be freed.
    def check_borrowed(obj, t)
      return unless owned?(t) && !owned_place?(obj)
      if obj.is_a?(IfExpr)
        # Borrowing whichever one is chosen would hide which variable is
        # held (by a for loop, against inout in the same call).
        err("E133", "an if with a value cannot lend a #{t}: it is a place only in each branch; use an if statement and borrow each variable in its own branch", obj.line, obj.col)
        return
      end
      err("E133", "this #{t} is a temporary that would never be freed; store it in a variable first", obj.line, obj.col)
    end

    # A variable, or a field or element of one.
    def owned_place?(e)
      case e
      in Var then true
      in Field[obj:] then owned_place?(obj)
      in Index[obj:] then owned_place?(obj)
      # s.get() and s.items(.f) lend what s holds.
      in MethodCall then shared_get?(e) || (column?(e) && owned_place?(e.obj))
      else false
      end
    end

    # s.get(): a Shared(T)'s value, lent for as long as the expression it
    # is in; moving it is E139 (own.rb).
    def shared_get?(e)
      e.is_a?(MethodCall) && e.info.is_a?(Hash) && e.info[:cap_method] == "Shared.get"
    end
    public :shared_get?

    # An owned value made without taking anything: Buf(T).empty, and
    # literals and @splat built only of those. a.alloc, a.resize and @splat
    # copy their fill value, which is safe only for these.
    def empty_value?(e)
      return true unless owned?(e.ty)
      # A union member without a payload owns nothing, whatever the
      # others may hold.
      return true if (e.is_a?(Field) || e.is_a?(EnumLit)) && e.info&.[](:union_tag).is_a?(Integer)
      return false unless any_resource(e.ty).nil?
      case e
      in Field[info: { buf_empty: true }] | EnumLit[info: { buf_empty: true }] then true
      in StructLit[fields:] then fields.all? { |f| empty_value?(f[1]) }
      in ArrayLit[items:] then items.all? { |i| empty_value?(i) }
      in Builtin[name: "splat", args:] then empty_value?(args[0])
      else false
      end
    end
    public :empty_value?

    def check_empty_fill(a, what)
      return if a.ty.nil? || a.ty == "error" || empty_value?(a)
      r = any_resource(a.ty)
      unless r.nil?
        err("E140", "#{what} would copy this #{a.ty} into every element, but #{r} is an owned struct and cannot be copied; start from .empty and a.push each one", a.line, a.col)
        return
      end
      err("E140", "#{what} copies this #{a.ty} into every element, but it owns buffers; fill with #{empty_hint(a.ty)} and put values in with @replace", a.line, a.col)
    end

    def empty_hint(t)
      info = @types[t]
      case info.kind
      when :buf, :soa then "#{t}.empty"
      when :array then "@splat(#{empty_hint(info.elem)})"
      when :union
        bare = info.fields.find { |_, ft, _| ft == "void" }
        bare.nil? ? "a #{t} literal of empty buffers" : ".#{bare[0]}"
      else "a #{t} literal of empty buffers"
      end
    end

    def value_type_error(t, what, line, col)
      if !slice_in(t).nil?
        err("E116", "#{what} cannot be a slice (#{t}); slices exist only as parameters, local consts and results", line, col)
      else
        err("E108", "#{what} cannot have type #{t}", line, col)
      end
      "error"
    end

    # Pair(i64): run the type function at compile time. Its body must be
    # `return struct { ... }`; T is substituted by deep-copying the struct.
    # name: global name; written: as in the source, for messages
    def instantiate_type_fn(name, args, line, col, written = name)
      f = @type_fns[name]
      if f.nil?
        err("E108", "'#{written}' is not a type function#{module_hint(written)}", line, col)
        return "error"
      end
      canon = "#{name}(#{args.map { |a| a.is_a?(CompVal) ? cv_show(a) : a }.join(', ')})"
      return canon if @types.key?(canon)
      if f.params.length != args.length || f.params.any? { |p| p.mode != "comptime" }
        err("E104", "'#{name}' takes #{f.params.length} comptime argument(s) but #{args.length} were given", line, col)
        return "error"
      end
      body = f.body.stmts
      unless body.length == 1 && body[0].is_a?(Return) && body[0].value.is_a?(StructTypeExpr)
        in_module(f.mod) { err("E120", "a type function's body must be `return struct { ... }`", f.line, f.col) }
        return "error"
      end
      st = Egg.deep_copy(body[0].value)
      tenv = {}
      f.params.each_with_index do |p, i|
        if args[i].is_a?(CompVal)
          cv_subst_struct(st, p.name, args[i])
        else
          tenv[p.name] = args[i]
        end
      end
      info = register(canon, :struct, st.line, st.col)
      # Vec(3) is ty_Vec__3, as an instance of a function is named.
      if args.any? { |a| a.is_a?(CompVal) }
        @cv_types[canon] = true
        info.c_name = c_name("ty_#{name}__#{args.map { |a| a.is_a?(CompVal) ? cv_mangle(a) : a }.join('__')}")
      end
      info.mod = f.mod || ""
      info.fn_line = f.line
      info.return_line = body[0].line
      # As for a declared struct: checks that need its fields wait until
      # they are all resolved (Node(T) { kids: ConcurrentMap(i64, @This()) }).
      @registering += 1
      begin
        outside_aliases { with_env(tenv, canon, f.mod) { info.fields = resolve_fields(st.members) } }
      ensure
        @registering -= 1
      end
      flush_elem_checks if @registering.zero?
      outside_aliases do
        in_module(f.mod) do
          st.fns.each do |m|
            m.owner = canon
            add_method(canon, m, tenv, canon, false)
          end
        end
      end
      canon
    end

    def check_recursive_structs
      state = {}
      @type_order.each { |c| visit_value_deps(c, state, []) }
    end

    # A struct that contains itself by value would be infinitely large.
    def visit_value_deps(canon, state, path)
      return if state[canon] == :done
      info = @types[canon]
      return if info.nil?
      if state[canon] == :visiting
        cycle = path.drop_while { |c| c != canon } + [canon]
        first = @types[cycle[0]]
        in_module(first.mod) { err("E119", "#{cycle.join(' -> ')}: a struct cannot contain itself by value", first.line || 1, first.col || 1) }
        return
      end
      state[canon] = :visiting
      value_deps(info).each { |d| visit_value_deps(d, state, path + [canon]) }
      state[canon] = :done
    end

    def value_deps(info)
      case info.kind
      when :struct then (info.fields || []).map { |_, t| t }
      when :union then (info.fields || []).map { |_, t| t }.reject { |t| t == "void" }
      when :array then [info.elem]
      when :err, :opt then [info.inner]
      else []
      end
    end

    # ---- function bodies ----------------------------------------------

    def check_body(sig)
      f = sig.func
      @concrete << sig
      with_env(sig.tenv, sig.this, f.mod) do
        @current = sig
        @scopes = [{}]
        @loop_depth = 0
        runtime = f.params.reject { |p| p.mode == "comptime" }
        runtime.each_with_index do |p, i|
          t, mode = sig.params[i]
          declare(p.name, VarInfo.new(param_var_type(t, mode), mode == "inout", false, false, p.line, p.col, true, mode == "inout", mode == "sink"))
        end
        f.params.each do |p|
          next unless p.mode == "comptime"
          declare(p.name, VarInfo.new("type", false, true, false, p.line, p.col, true, false))
        end
        check_block(f.body)
        sig.unused = @scopes[0].select { |_, info| info.param && !info.used && info.type != "type" }.keys
        ret = sig.ret
        if ret == "noreturn" && !block_returns?(f.body)
          err("E107", "function '#{f.name}' is noreturn but can reach its end; end every path with @panic or a call of a noreturn function", f.line, f.col)
        elsif ret != "void" && ret != "!void" && ret != "error" && ret != "noreturn" && !block_returns?(f.body)
          err("E107", "function '#{f.name}' can reach its end without returning #{ret}", f.line, f.col)
        end
        @scopes = []
      end
    end

    # The result type and the name of the function or closure whose body
    # is being checked: return, try and errdefer act on it.
    def cur_ret
      @frames.empty? ? @current.ret : @frames.last[:ret]
    end

    def cur_fn_name
      @frames.empty? ? "function '#{@current.func.name}'" : "the closure on line #{@frames.last[:line]}"
    end

    # A closure: a function value that may use the locals around it, as
    # places (it reads and writes the variables themselves). It is
    # second-class, as a slice is: its type, `closure fn(...) R`, fits only a
    # function parameter (which borrows it) and a local const, so it never
    # outlives the variables it uses.
    def check_fn_lit(e)
      e.info ||= {}
      modes = e.params.map(&:mode)
      e.params.each do |p|
        err("E125", "a closure cannot take a comptime parameter; write a generic function", p.line, p.col) if p.mode == "comptime"
      end
      pts = e.params.map { |p| resolve_type(p.type, p.line, p.col) }
      ret = resolve_type(e.ret, e.line, e.col)
      return "error" if pts.include?("error") || ret == "error" || modes.include?("comptime")
      unless slice_in(ret).nil?
        err("E116", "a closure cannot return a slice (#{ret}); return a value, or write the slice's work in a function", e.line, e.col)
        return "error"
      end
      ft = fn_type(pts, ret, modes)
      @scopes << {}
      e.params.each_with_index do |p, i|
        mode = modes[i]
        declare(p.name, VarInfo.new(param_var_type(pts[i], mode), mode == "inout", false, false, p.line, p.col, true, mode == "inout", mode == "sink"))
      end
      frame = { base: @scopes.length - 1, caps: {}, ret: ret, line: e.line }
      @frames << frame
      saved_loops = @loop_depth
      @loop_depth = 0
      begin
        check_block(e.body)
      ensure
        @loop_depth = saved_loops
        @frames.pop
      end
      params = @scopes.pop
      if ret != "void" && ret != "!void" && !block_returns?(e.body)
        err("E107", "the closure can reach its end without returning #{ret}", e.line, e.col)
      end
      e.info[:unused] = params.select { |_, info| !info.used }.keys
      # [name, type, written, roots]: roots are the variables a captured
      # slice or borrow views, which it uses too.
      e.info[:captures] = frame[:caps].map do |n, (info, written)|
        roots = (info.sources || []).select { |x| x.is_a?(String) }.map { |x| x.split(".").first }
        [n, info.type, written, roots]
      end
      e.info[:fn_type] = ft
      func = Func.new("closure", e.params, e.ret, e.body, e.line, e.col, nil, @current.func.mod)
      sig = Sig.new("closure on line #{e.line}", pts.zip(modes), ret, func, nil, @tenv, nil, nil, true, {}, [])
      @closures << [e, sig]
      closure_type(ft)
    end

    # A parameter's type inside its function: a function parameter only
    # borrows what it is given, which may be a closure.
    def param_var_type(t, mode)
      mode.nil? && @types[t]&.kind == :fn ? closure_type(t) : t
    end

    def closure_type(ft)
      canon = "closure #{ft}"
      register(canon, :closure, nil, nil).inner = ft
      canon
    end
    public :closure_type

    # The Sig of a closure, for code generation.
    def closure_sig(e)
      @closures.each { |c, sig| return sig if c.equal?(e) }
      nil
    end
    public :closure_sig

    def closure?(t)
      @types[t]&.kind == :closure
    end

    # [name, type, written] for each variable a closure value uses: one
    # written here, or a local naming one. nil for anything else (a
    # function parameter's closure uses only its caller's variables).
    def closure_caps(e)
      case e
      in FnLit then e.info&.[](:captures)
      in Var then e.info&.[](:caps)
      else nil
      end
    end
    public :closure_caps

    # ---- statements ---------------------------------------------------

    def check_block(block)
      @scopes << {}
      stmts = block.stmts
      i = 0
      while i < stmts.length
        ct_prepare(stmts, i)
        check_stmt(stmts[i])
        i += 1
      end
      close_scope(@scopes.pop)
    end

    def close_scope(scope)
      scope.each do |name, info|
        next if info.param
        if !info.used
          err("E110", "local variable '#{name}' is never used", info.line, info.col)
        elsif info.borrow == :mut && !info.mutated
          err("E111", "'#{name}' never changes what it borrows; borrow it with `const #{name} = &...`", info.line, info.col)
        elsif info.borrow
          nil
        elsif info.mutable && !info.mutated
          err("E111", "local variable '#{name}' is never reassigned; declare it with 'const'", info.line, info.col)
        elsif info.inout && !info.mutated
          err("E111", "local slice '#{name}' is never written; declare it with 'const'", info.line, info.col)
        end
      end
    end

    def check_stmt(stmt)
      case stmt
      in VarDecl[name:, type:, value: AddrOf[expr: SliceExpr => view], line:, col:, inout: true]
        declared = type.nil? ? nil : resolve_type(type, line, col)
        ty = check_mut_slice(view)
        expect_type(declared, ty, view) unless declared.nil?
        stmt.value = view
        stmt.ty = ty
        declare(name, ty == "error" ? VarInfo.new(ty, true, true, true, line, col, false, false) : VarInfo.new(ty, false, false, false, line, col, false, true, false, (src = place_sources(view.obj, false)).is_a?(Array) ? src : nil))
      in VarDecl[name:, type:, value: AddrOf[expr: MethodCall[name: "items"] => call], line:, col:, inout: true]
        # inout xs = &s.items(.x): a writable column of a MultiArrayList.
        declared = type.nil? ? nil : resolve_type(type, line, col)
        ty = check_mut_column(call, "an inout local borrows a place: `inout #{name} = &x`, `&x.f`, `&x[i]`, `&x[lo..hi]` or `&s.items(.f)` of a MultiArrayList", "E116")
        expect_type(declared, ty, call) unless declared.nil? || ty == "error"
        stmt.value = call
        stmt.ty = ty
        declare(name, ty == "error" ? VarInfo.new(ty, true, true, true, line, col, false, false) : VarInfo.new(ty, false, false, false, line, col, false, true, false, (src = place_sources(call.obj, false)).is_a?(Array) ? src : nil))
      in VarDecl[name:, type:, value: AddrOf[expr: place], line:, col:, inout: true]
        check_borrow(stmt, name, type, place, true, line, col)
      in VarDecl[name:, type:, value: AddrOf[expr: place], line:, col:, mutable: false] if !pointer_type_expr?(type, line, col)
        check_borrow(stmt, name, type, place, false, line, col)
      in VarDecl[name:, type:, value: AddrOf => value, line:, col:, mutable: true] if !pointer_type_expr?(type, line, col)
        check_expr(value.expr)
        err("E121", "a borrow is `const #{name} = &x` (to read it) or `inout #{name} = &x` (to change it), not a var", line, col)
        stmt.ty = "error"
        declare(name, VarInfo.new("error", false, true, false, line, col, false, false))
      in VarDecl[name:, value:, line:, col:, inout: true]
        check_expr(value)
        err("E116", "an inout local borrows a place: `inout #{name} = &x`, `&x.f`, `&x[i]` or `&x[lo..hi]`", line, col)
        stmt.ty = "error"
        declare(name, VarInfo.new("error", true, true, true, line, col, false, false))
      in VarDecl[name:, mutable:, type:, value:, line:, col:]
        declared = type.nil? ? nil : resolve_type(type, line, col)
        vt = slice_expr?(value) ? check_slice_arg(value, declared) : check_expr(value, declared)
        ty = declared.nil? ? vt : declared
        expect_type(declared, vt, value) unless declared.nil?
        if ty == "void" || ty == "noreturn"
          err("E103", "cannot store a #{ty} value in '#{name}'", line, col)
          ty = "error"
        elsif ty == "type"
          err("E125", "'#{name}' would hold a type; types exist only at compile time", line, col)
          ty = "error"
        elsif !slice_in(ty).nil? && (mutable || lit_slice?(value) || !(local_view?(value, vt) || (!slice_in(vt).nil? && view_sources(value).is_a?(Array))))
          why = mutable ? "a local slice is a const" : lit_slice?(value) ? "a slice of an array literal is only an argument" : "a local slice views a variable"
          err("E116", "'#{name}' cannot hold this slice (#{why}): `const #{name} = x[lo..hi]`, or the result of a call that lends one", line, col)
          ty = "error"
        elsif owned_err?(ty)
          err("E133", "'#{name}' cannot hold a #{ty}; unwrap it right away with #{unwrap_how(ty)}", line, col)
          ty = "error"
        elsif closure?(ty) && mutable
          err("E116", "a closure is named by a local const, `const #{name} = fn(...) R { ... }`, not a var", line, col)
          ty = "error"
        end
        stmt.ty = ty
        var_info = VarInfo.new(ty, mutable, false, false, line, col, false, false, false, slice_view_sources(ty, value))
        caps = closure_caps(value)
        @closure_caps[var_info] = caps unless caps.nil?
        declare(name, var_info)
      in Assign[name:, value:, line:, col:, target:]
        if target.nil?
          info = lookup(name)
          if info.nil?
            vt = check_expr(value)
            err(*undefined_place(name), line, col)
          else
            vt = check_expr(value, info.type)
            if info.inout && info.type.start_with?("[]")
              err("E105", "cannot assign to slice '#{name}': only its elements can change (#{name}[i] = v)", line, col)
            elsif !info.mutable
              what = info.param ? "parameter" : "constant"
              err("E105", "cannot assign to #{what} '#{name}'", line, col)
            else
              mark_mutated(name, info)
              info.used = true if info.borrow # writing through it is its use
              expect_type(info.type, vt, value)
            end
          end
        else
          t = check_lvalue(target, "assign to")
          vt = check_expr(value, t)
          expect_type(t, vt, value)
        end
      in If[cond:, then_body:, else_body:, capture: String => name, line:, col:]
        t = check_expr(cond)
        unless t == "error" || @types[t]&.kind == :opt
          err("E118", "'if (x) |v|' needs an optional (?T), found #{t}", cond.line, cond.col)
        end
        inner = t != "error" && @types[t]&.kind == :opt ? @types[t].inner : "error"
        @scopes << {}
        declare(name, VarInfo.new(inner, false, false, false, line, col, false, false, false, slice_view_sources(inner, cond)))
        check_block(then_body)
        close_scope(@scopes.pop)
        case else_body
        in nil then nil
        in Block then check_block(else_body)
        in If then check_stmt(else_body)
        end
      in If[cond:, then_body:, else_body:]
        if fold_comptime_if(stmt)
          # Only the branch the types choose is checked (and generated).
          check_block(stmt.then_body)
          return
        end
        expect_bool(check_expr(cond), cond)
        check_block(then_body)
        case else_body
        in nil then nil
        in Block then check_block(else_body)
        in If then check_stmt(else_body)
        end
      in While[cond:, body:]
        expect_bool(check_expr(cond), cond)
        @loop_depth += 1
        check_block(body)
        @loop_depth -= 1
      in For[iter:, var:, index_var:, body:, line:, col:]
        # A slice may be iterated directly: it lives only as long as the loop.
        it = slice_expr?(iter) ? check_slice_arg(iter, nil) : check_expr(iter)
        check_borrowed(iter, it)
        elem = elem_type(it)
        if elem.nil? && it != "error"
          err("E103", "'for' needs an array, a slice, a Buf or a str, found #{it}", iter.line, iter.col)
        end
        @loop_depth += 1
        @scopes << {}
        declare(var, VarInfo.new(elem || "error", false, false, false, line, col, false, false, false, element_sources(iter, it))) unless var == "_"
        declare(index_var, VarInfo.new("i64", false, false, false, line, col, false, false)) unless index_var.nil? || index_var == "_"
        check_block(body)
        close_scope(@scopes.pop)
        @loop_depth -= 1
      in Switch[subject:, arms:, line:, col:]
        check_switch(stmt, subject, arms, line, col)
      in Select[arms:, line:, col:]
        check_select(arms, line, col)
      in Break[line:, col:]
        err("E126", "'break' outside a loop", line, col) if @loop_depth.zero?
      in Continue[line:, col:]
        err("E126", "'continue' outside a loop", line, col) if @loop_depth.zero?
      in Return[value:, line:, col:]
        ret = cur_ret
        if ret == "noreturn"
          check_expr(value) unless value.nil?
          err("E103", "#{cur_fn_name} is noreturn: it cannot return; end the path with @panic or a call of a noreturn function", line, col)
        elsif value.nil?
          if ret != "void" && ret != "!void" && ret != "error"
            err("E103", "#{cur_fn_name} must return #{ret}", line, col)
          end
        else
          if ret == "void"
            check_expr(value)
            err("E103", "#{cur_fn_name} returns void and cannot return a value", line, col)
          elsif !slice_in(ret).nil?
            vt = slice_expr?(value) ? check_slice_arg(value, ret) : check_expr(value, ret)
            expect_type(ret, vt, value)
            check_returned_slice(value) unless vt == "error" || ret == "error"
          else
            vt = check_expr(value, ret)
            expect_type(ret, vt, value)
          end
        end
      in Defer[expr:, err:, line:, col:]
        what = err ? "errdefer" : "defer"
        if err && !cur_ret.start_with?("!") && cur_ret != "error"
          if @frames.empty? && @current.func.name.start_with?("comptime#")
            err("E118", "'errdefer' runs when a function returns an error, and a comptime expression is not one; use defer", line, col)
          else
            err("E118", "'errdefer' runs when the function returns an error, but #{cur_fn_name} returns #{cur_ret}; use defer", line, col)
          end
        end
        t = check_expr(expr)
        if contains_try?(expr)
          err("E118", "'try' and 'orelse/catch return/break/continue' cannot be used in #{what}: leaving from there would skip the rest", line, col)
        elsif t != "void" && t != "error" && t != "noreturn"
          err("E113", "#{what} runs an action, which must be void; found #{t}", line, col)
        end
      in ExprStmt[expr:, line:, col:, discard: true]
        t = check_expr(expr)
        inner = @types[t]&.kind == :opt ? @types[t].inner : t
        if t.start_with?("!")
          hint = @types[t].inner == "void" ? "try f()" : "_ = try f()"
          err("E113", "the error in this #{t} is ignored; handle it with 'try' or 'catch' (#{hint})", line, col)
        elsif t == "void" || t == "noreturn"
          err("E113", "'_ =' drops a value, but this is #{t}; call it on its own", line, col)
        elsif t == "type"
          err("E113", "'_ =' drops a value, but a type has none", line, col)
        elsif t != "error" && (owned?(t) || owned?(inner))
          err("E113", "'_ =' cannot drop a #{t}: it would never be freed; end it with a.free (or its own sink method)", line, col)
        end
      in ExprStmt[expr:, line:, col:]
        t = check_expr(expr)
        if t.start_with?("!")
          err("E113", "the error in this #{t} is ignored; handle it with 'try' or 'catch'", line, col)
        elsif t == "type"
          err("E113", "a type is not a value; this statement does nothing", line, col)
        elsif t == "noreturn"
          nil
        elsif t != "void" && t != "error" && (owned?(t) || owned?(@types[t]&.kind == :opt ? @types[t].inner : t))
          err("E113", "value of type #{t} is ignored, and it would never be freed; end it with a.free (or its own sink method)", line, col)
        elsif t != "void" && t != "error"
          err("E113", "value of type #{t} is ignored; drop it with _ = ... if it is not needed", line, col)
        end
      else
        raise "typecheck: unhandled statement #{stmt.class}"
      end
    end

    # A switch on an owned union that a call has just made, which nothing
    # else owns: a function's or method's result, or @replace's. A place
    # that is not followed (an element, a field of a temporary) is not one.
    def temp_union_switch?(subject, t)
      owned?(t) && @types[t]&.kind == :union && fresh_value?(subject)
    end

    # A call's result, which nothing else owns (s.get() lends its value).
    def fresh_value?(e)
      (e.is_a?(Call) || e.is_a?(MethodCall) || e.is_a?(Builtin)) && !shared_get?(e)
    end

    # Each member that holds something owned needs an arm of its own that
    # captures it: anything else would leave it in the temporary, unfreed.
    def check_temp_switch(t, arms)
      @types[t].fields.each do |name, ft, _|
        next if ft == "void" || !owned?(ft)
        arm = arms.find { |a| !a.names.nil? && a.names.include?(name) } || arms.find { |a| a.names.nil? }
        next if arm.nil? # a missing member is reported with the others
        next if arm.names&.length == 1 && !arm.capture.nil? && arm.capture != "_"
        err("E133", "this #{t} is a temporary: the arm for '.#{name}' must capture its #{ft} (|v|) and free or keep it, or store the #{t} in a variable first", arm.line, arm.col)
      end
    end

    # switch over an enum or a union: every member handled once, or an else.
    def check_switch(stmt, subject, arms, line, col)
      t = check_expr(subject)
      # Its arms borrow from it, or move it: it must be a place, but for an
      # owned union whose every owned payload an arm takes over, which then
      # owns it: switch (tx.try_send(v)) { .full => |back| ... }.
      if t != "error"
        if temp_union_switch?(subject, t)
          check_temp_switch(t, arms)
        else
          check_borrowed(subject, t)
        end
      end
      return check_error_switch(stmt, arms, line, col) if t == "anyerror"
      return check_int_switch(stmt, t, arms, line, col) if int?(t)
      info = @types[t]
      if t != "error" && (info.nil? || (info.kind != :enum && info.kind != :union))
        err("E127", "switch needs an enum, a union(enum), an integer or an error, found #{t}", subject.line, subject.col)
      end
      ok = t != "error" && !info.nil? && (info.kind == :enum || info.kind == :union)
      members = ok ? (info.kind == :enum ? info.members : info.fields.map(&:first)) : []
      seen = {}
      has_else = false
      arms.each do |arm|
        payload = nil
        if arm.names.nil?
          err("E127", "switch has more than one else", arm.line, arm.col) if has_else
          err("E127", "else must be the last arm of a switch", arm.line, arm.col) unless arm.equal?(arms.last)
          # else covers several members, so there is no single payload.
          err("E127", "an else arm has no payload to capture", arm.line, arm.col) unless arm.capture.nil?
          has_else = true
        elsif ok
          unless arm.values.empty?
            v = arm.values[0][0]
            err("E127", "a switch on a #{t} has arms such as .#{members[0]}, not values", v.line, v.col)
          end
          arm.names.each do |n|
            if n.start_with?("error.")
              err("E127", "#{n} is an error, but this switch is on a #{t}", arm.line, arm.col)
            elsif !members.include?(n)
              err("E122", "#{t} has no member '#{n}'", arm.line, arm.col)
            elsif seen[n]
              err("E127", "'.#{n}' is handled twice", arm.line, arm.col)
            end
            seen[n] = true
          end
          if !arm.capture.nil?
            if info.kind == :enum
              err("E127", "an enum member has no payload to capture", arm.line, arm.col)
            elsif arm.names.length != 1
              err("E127", "a payload can be captured only in an arm for a single member", arm.line, arm.col)
            else
              payload = info.fields.find { |n, _| n == arm.names[0] }&.[](1)
              if payload == "void"
                err("E127", "'.#{arm.names[0]}' has no payload to capture", arm.line, arm.col)
                payload = nil
              end
            end
          end
        end
        @scopes << {}
        unless arm.capture.nil? || arm.capture == "_"
          # An else capture is already an error; do not also call it unused.
          declare(arm.capture, VarInfo.new(payload || "error", false, arm.names.nil?, false, arm.line, arm.col, false, false))
        end
        check_block(arm.body)
        close_scope(@scopes.pop)
      end
      return unless ok
      missing = members.reject { |m| seen[m] }
      if !missing.empty? && !has_else
        err("E127", "switch does not handle #{missing.map { |m| ".#{m}" }.join(', ')}; add arms or an else", line, col)
      elsif missing.empty? && has_else
        err("E127", "every member is already handled, so the else can never run", line, col)
      end
      stmt_info = { kind: info.kind, members: members }
      stmt.subject.info[:switch] = stmt_info
    end

    # select: waits until one arm can go, and runs it. Each arm head is
    # evaluated once, before waiting.
    def check_select(arms, line, col)
      @current.direct["thread"] ||= [line, col, "select"]
      count = Hash.new(0)
      arms.each do |arm|
        count[arm.kind] += 1
        heads = [arm.chan, arm.call, arm.value].compact
        if heads.any? { |h| contains_try?(h) }
          err("E153", "a select arm's head is evaluated before waiting, so it cannot leave with try, orelse return or catch return", arm.line, arm.col)
        end
        payload = nil
        case arm.kind
        when :recv
          t = check_expr(arm.chan)
          if t != "error" && !t.start_with?("Receiver(")
            err("E153", "a select arm receives from a Receiver(T), or sends with tx.send(v); found #{t}", arm.chan.line, arm.chan.col)
          elsif t != "error"
            payload = @types[t].elem
            if arm.capture.nil? && owned?(payload)
              err("E153", "this arm receives a #{payload}, which must be given away: name it with => |v|", arm.line, arm.col)
            end
          end
        when :send
          call = arm.call
          check_expr(call)
          t = call.obj.ty.to_s
          if t != "error" && !t.start_with?("Sender(")
            err("E153", "a select arm sends with tx.send(v) on a Sender(T); found #{t}", call.line, call.col)
          elsif t.start_with?("Sender(") && call.args.length == 1 && owned?(@types[t].elem) && !path_place?(call.args[0])
            v = call.args[0]
            err("E153", "a select arm sends an owned value only from a variable or a field, which keeps it when another arm runs", v.line, v.col)
          end
        when :timeout
          expect_type("i64", check_expr(arm.value, "i64"), arm.value)
        end
        @scopes << {}
        declare(arm.capture, VarInfo.new(payload || "error", false, false, false, arm.line, arm.col, false, false)) unless arm.capture.nil?
        check_block(arm.body)
        close_scope(@scopes.pop)
      end
      count.each do |k, n|
        err("E153", "a select has more than one #{k} arm", line, col) if %i[timeout closed].include?(k) && n > 1
      end
      if count[:recv] + count[:send] == 0
        err("E153", "a select needs an arm that receives or sends", line, col)
      elsif count[:send] == 0 && count[:closed] == 0
        err("E153", "a select of only receiving arms needs a `closed => { ... }` arm, for when every channel in it is closed", line, col)
      elsif count[:send] > 0 && count[:closed] > 0
        err("E153", "a select with a sending arm can never run its closed arm: a send goes out or panics", line, col)
      end
    end

    # x, x.f, x.f.g: a place that stays when it is not moved.
    def path_place?(e)
      case e
      in Var then true
      in Field[obj:] then path_place?(obj)
      else false
      end
    end

    # switch over an integer: arms are constants of its type and inclusive
    # ranges of them, no value in two arms. An else is required, as the
    # values of an integer type are too many to list.
    def check_int_switch(stmt, t, arms, line, col)
      has_else = false
      ranges = [] # [lo, hi, expr] of every arm so far
      arm_ranges = []
      arms.each do |arm|
        mine = []
        if arm.names.nil?
          err("E127", "switch has more than one else", arm.line, arm.col) if has_else
          err("E127", "else must be the last arm of a switch", arm.line, arm.col) unless arm.equal?(arms.last)
          has_else = true
        else
          unless arm.names.empty?
            err("E127", "a switch on a #{t} has arms such as 1 or 'a'...'z', not .#{arm.names[0].delete_prefix('error.')}", arm.line, arm.col)
          end
          arm.values.each do |lo, hi|
            a = int_switch_value(lo, t)
            b = hi.nil? ? a : int_switch_value(hi, t)
            next if a.nil? || b.nil?
            if int_cmp(a, b) > 0
              err("E127", "the range #{a}...#{b} is empty: its first value is above its last", lo.line, lo.col)
              next
            end
            ranges << [a, b, lo]
            mine << [a, b]
          end
        end
        err("E127", "an integer has no payload to capture", arm.line, arm.col) unless arm.capture.nil?
        arm_ranges << mine
        @scopes << {}
        check_block(arm.body)
        close_scope(@scopes.pop)
      end
      report_overlaps(ranges)
      err("E127", "a switch on a #{t} needs an else, for the values no arm lists", line, col) unless has_else
      stmt.subject.info ||= {}
      stmt.subject.info[:switch] = { kind: :int, ranges: arm_ranges }
    end

    # A value in two arms of an integer switch: ranges are [lo, hi, expr],
    # in the order written. Sorted by their first values, a switch with no
    # overlap is checked in one pass over neighbours, so a large one costs
    # n log n; only when two overlap is each range compared with those
    # written before it, to report it where it was written.
    def report_overlaps(ranges)
      high = nil
      clash = ranges.sort { |x, y| int_cmp(x[0], y[0]) }.any? do |a, b, _|
        next true if !high.nil? && int_cmp(a, high) <= 0
        high = b if high.nil? || int_cmp(b, high) > 0
        false
      end
      return unless clash
      ranges.each_with_index do |(a, b, lo), i|
        ranges[0...i].each do |c, d, _|
          next if int_cmp(a, d) > 0 || int_cmp(c, b) > 0
          shown = int_cmp(a, c) > 0 ? a : c
          err("E127", "#{shown} is handled twice", lo.line, lo.col)
          break
        end
      end
    end

    # The value of an arm's constant, checked against the subject's type t:
    # an Integer, or the digits of a u64 above i64 (ints.rb); nil after an
    # error. As for a constant's value (eval_const): a constant keeps its
    # type, which must be t; anything else is folded first, exactly, and its
    # value then checked against t, so 200 + 100 does not fit a u8 and
    # 256 - 1 does.
    def int_switch_value(e, t)
      unless int_const?(e)
        return nil if check_expr(e, t) == "error"
        err("E127", "a switch arm is a value known when compiling: an integer or character literal, a constant, or arithmetic on those", e.line, e.col)
        return nil
      end
      if const_ref(e).nil?
        n = eval_int(e)
        return nil if n.nil?
        got = check_expr(int_literal(n, e.line, e.col), t)
        return nil if got == "error"
      else
        got = check_expr(e, t)
        return nil if got == "error"
        n = eval_int(e)
      end
      unless fits?(t, got)
        err("E103", "expected #{t}, found #{got}", e.line, e.col)
        return nil
      end
      n
    end

    # Orders two values of int_switch_value: digits are above every Integer.
    def int_cmp(a, b)
      if a.is_a?(String) || b.is_a?(String)
        return -1 unless a.is_a?(String)
        return 1 unless b.is_a?(String)
        return(a.length < b.length ? -1 : 1) if a.length != b.length
      end
      return 0 if a == b
      a < b ? -1 : 1
    end

    # switch over an error (e in catch |e|): arms name errors; since error
    # names are open, an else is required.
    def check_error_switch(stmt, arms, line, col)
      seen = {}
      has_else = false
      arms.each do |arm|
        if arm.names.nil?
          err("E127", "switch has more than one else", arm.line, arm.col) if has_else
          err("E127", "else must be the last arm of a switch", arm.line, arm.col) unless arm.equal?(arms.last)
          has_else = true
        else
          unless arm.values.empty?
            v = arm.values[0][0]
            err("E127", "a switch on an error has arms such as error.Name, not values", v.line, v.col)
          end
          arm.names.each do |n|
            if !n.start_with?("error.")
              err("E127", "a switch on an error has arms such as error.#{n}, not .#{n}", arm.line, arm.col)
            elsif seen[n]
              err("E127", "'#{n}' is handled twice", arm.line, arm.col)
            else
              error_id(n.delete_prefix("error."))
            end
            seen[n] = true
          end
        end
        err("E127", "an error has no payload to capture", arm.line, arm.col) unless arm.capture.nil?
        @scopes << {}
        check_block(arm.body)
        close_scope(@scopes.pop)
      end
      err("E127", "a switch on an error needs an else: any error name may reach it", line, col) unless has_else
      stmt.subject.info ||= {}
      stmt.subject.info[:switch] = { kind: :error }
    end

    def elem_type(t)
      return "u8" if str_like?(t)
      info = @types[t]
      return nil if info.nil?
      return info.elem if %i[array slice buf].include?(info.kind)
      nil
    end

    # The error for assigning to or lending a name that is no variable.
    def undefined_place(name)
      return ["E105", "cannot change constant '#{name}'"] if @consts.key?(qualify(name))
      ["E101", "undefined variable '#{name}'"]
    end

    # Type of an assignable place (x, p.f, a[i]); requires a mutable root.
    def check_lvalue(e, verb)
      case e
      in Var[name:, line:, col:]
        info = lookup(name)
        e.info = { local: true, inout: info&.inout }
        if info.nil?
          err(*undefined_place(name), line, col)
          e.ty = "error"
          return "error"
        end
        if mut_slice?(e)
          err("E105", "cannot #{verb} slice '#{name}': only its elements can change (#{name}[i] = v)", line, col)
        elsif !info.mutable
          what = info.param ? "parameter" : info.borrow ? "shared borrow" : "constant"
          err("E105", "cannot #{verb} #{what} '#{name}'#{info.borrow ? "; borrow it with `inout #{name} = &...`" : ""}", line, col)
        else
          mark_mutated(name, info)
        end
        info.used = true if info.borrow # writing through it is its use
        e.ty = info.type
      in Field[obj:, name:, line:, col:]
        t = check_lvalue(obj, verb)
        if @types[t]&.resource && !own_type?(t)
          err("E142", "#{t} is an owned struct, so only its own file can change its fields", line, col)
        end
        e.ty = field_type(t, name, line, col)
        e.info = {}
        e.ty
      in Index[obj:, index:, line:, col:]
        writable = mut_slice?(obj)
        # Writing an element changes a variable, but neither moves nor
        # resizes it: a closure doing only that may run inside a loop over it.
        saved_elem = @elem_write
        @elem_write = true
        begin
          t = slice_var?(obj) ? check_expr(obj) : check_lvalue(obj, verb)
        ensure
          @elem_write = saved_elem
        end
        expect_type("i64", check_expr(index), index)
        if str_like?(t)
          err("E105", "cannot #{verb} an element of a #{t}: it is read-only", line, col)
        elsif t.start_with?("[]") && !writable
          err("E105", "cannot #{verb} an element of a read-only slice; declare the parameter `inout #{root_name(obj) || 'xs'}: #{t}` and pass &x[lo..hi], or name it with `inout s = &x[lo..hi]`", line, col)
        elsif writable
          mark_mutated(obj.name, lookup(obj.name))
        end
        e.ty = index_type(t, line, col)
        # An element that owns buffers is changed in what it owns: for a
        # closure that is a change of the whole, as for a loop over it.
        unless @frames.empty? || !owned?(e.ty) || (root = root_name(obj)).nil? || (ri = lookup(root)).nil?
          saved_elem = @elem_write
          @elem_write = false
          mark_mutated(root, ri)
          @elem_write = saved_elem
        end
        e.info = { len: @types[t]&.len }
        e.ty
      in Deref[expr: ptr, line:, col:]
        # Writing through a pointer: the pointer itself need not be a var.
        e.info = {}
        t = check_expr(ptr)
        return(e.ty = "error") if t == "error" || !require_unsafe("'.*'", line, col)
        inner = pointee(t)
        if inner.nil?
          err("E103", "'.*' needs a pointer, found #{t}", line, col)
          return(e.ty = "error")
        end
        e.ty = inner
      else
        err("E105", "can only #{verb} a variable, a field or an element", e.line, e.col)
        check_expr(e)
        "error"
      end
    end

    # An `inout xs: []T` parameter or `inout s = &x[lo..hi]` local: its
    # elements can be written, but it is a view and cannot be reassigned.
    def mut_slice?(e)
      slice_var?(e) && lookup(e.name).inout
    end

    def slice_var?(e)
      return false unless e.is_a?(Var)
      info = lookup(e.name)
      !info.nil? && info.type.start_with?("[]")
    end

    # &x[lo..hi] lent to an `inout []T` parameter or named by an inout local:
    # a writable view of a var array, a var or inout Buf, or an inout slice.
    def check_mut_slice(s)
      s.info = {}
      obj = s.obj
      t = slice_var?(obj) ? check_expr(obj) : check_lvalue(obj, "lend a mutable slice of")
      mark_root_used(obj)
      expect_type("i64", check_expr(s.lo), s.lo)
      expect_type("i64", check_expr(s.hi), s.hi) unless s.hi.nil?
      check_bounds_writes(obj, s.lo, s.hi)
      return(s.ty = "error") if t == "error"
      info = @types[t]
      if str_like?(t)
        err("E105", "cannot lend a mutable slice of a #{t}: it is read-only", s.line, s.col)
        return(s.ty = "error")
      elsif info.nil? || !%i[array slice buf].include?(info.kind)
        err("E103", "cannot slice a #{t}", s.line, s.col)
        return(s.ty = "error")
      elsif info.kind == :slice && !mut_slice?(obj)
        err("E105", "cannot lend a mutable slice of a read-only slice", s.line, s.col)
        return(s.ty = "error")
      end
      mark_mutated(obj.name, lookup(obj.name)) if info.kind == :slice
      s.info[:len] = info.len
      canon = "[]#{info.elem}"
      register(canon, :slice, s.line, s.col).elem = info.elem
      s.ty = canon
    end

    # &place in an `allow unsafe` file: a pointer to a mutable place (a
    # var, its fields and elements, or a place behind a pointer).
    def address_of(place)
      t = check_lvalue(place, "take the address of")
      mark_root_used(place)
      return "error" if t == "error"
      unless storable?(t)
        err("E108", "cannot take the address of a #{t}", place.line, place.col)
        return "error"
      end
      return owned_place_error(t, "a pointer's target", place.line, place.col) if owned?(t)
      ptr_type(t)
    end

    # `const r = &place` / `inout r = &place`: r names the place (a
    # variable, or a field or element of one) until its last use. A shared
    # borrow reads it; a writable one may also change it, but neither may
    # give away what it borrows (own.rb).
    def check_borrow(stmt, name, type, place, writable, line, col)
      declared = type.nil? ? nil : resolve_type(type, line, col)
      errors = @diagnostics.length
      not_place = "a borrow names a variable, or a field or element of one: `const #{name} = &x.f`"
      t = if !writable
            # Checked first: s.items(.f) is known to be a column, a place,
            # only once it is.
            pt = check_expr(place)
            if owned_place?(place)
              pt
            else
              err("E121", not_place, place.line, place.col)
              "error"
            end
          elsif !owned_place?(place)
            check_expr(place)
            err("E121", not_place, place.line, place.col)
            "error"
          else
            slice_var?(place) ? check_expr(place) : check_lvalue(place, "borrow as writable")
          end
      mark_root_used(place)
      if t != "error" && (!slice_in(t).nil? || str_like?(t))
        err("E116", "'#{name}' would borrow a #{t}, which already views its data: `const #{name} = #{t == "str" ? "s" : "x[lo..hi]"}`", line, col)
        t = "error"
      elsif t != "error" && (!storable?(t) || t == "module")
        err("E108", "cannot borrow a #{t}", line, col)
        t = "error"
      end
      expect_type(declared, t, place) unless declared.nil? || t == "error"
      stmt.value.info = { borrow: writable ? :mut : :shared }
      stmt.value.ty = t
      stmt.ty = t
      # After an error, do not also call it unused or never written.
      failed = @diagnostics.length > errors
      declare(name, VarInfo.new(t, writable, failed, failed, line, col, false, false, false, nil, writable ? :mut : :shared))
    end

    # Does the declared type (nil: none) ask for a pointer, as in
    # `const p: *T = &x` or through an alias of one? (A type named wrongly
    # is reported once: the declaration resolves it again.)
    def pointer_type_expr?(type, line, col)
      return false if type.nil?
      t = opt_base(resolve_type(type, line, col))
      @types[t]&.kind == :ptr
    end

    # ---- expressions --------------------------------------------------

    # expected: the type the context wants, used to type `.member`,
    # `error.X`, @splat and array literals; nil if the context has none.
    def check_expr(e, expected = nil)
      e.info ||= {}
      e.ty = infer(e, expected)
    end

    def infer(e, expected)
      case e
      in IntLit[value:, line:, col:]
        # A comptime parameter's value has the parameter's type.
        t = num_target(expected) || e.info[:ct_val]&.type
        float?(t) ? t : int_lit(value, t, line, col)
      in FloatLit[text:, line:, col:]
        t = num_target(expected)
        float_lit(text, float?(t) ? t : "f64", line, col)
      # Where a distinct bool or str is wanted, a literal is one.
      in BoolLit
        t = value_target(expected)
        !t.nil? && under(t) == "bool" ? t : "bool"
      in StrLit
        t = value_target(expected)
        !t.nil? && str_like?(t) ? t : "str"
      in Var[name:, line:, col:]
        info = lookup(name)
        unless info.nil?
          info.used = true
          if info.type == "type"
            e.info[:type] = @tenv[name]
            return "type"
          end
          e.info[:local] = true
          e.info[:inout] = info.inout
          if closure?(info.type)
            e.info[:closure] = true
            e.info[:caps] = @closure_caps[info] || []
            inherit_caps(e.info[:caps])
          end
          return info.type
        end
        q = qualify(name)
        return const_use(e, @consts[q]) if @consts.key?(q)
        t = type_named(name)
        unless t.nil?
          e.info[:type] = t
          return "type"
        end
        if @sigs.key?(q)
          return fn_value(e, @sigs[q], name, line, col)
        elsif @generic_fns.key?(q)
          err("E103", "'#{name}' is a generic function; call it with (...)", line, col)
          "error"
        elsif @mod.aliases.key?(name)
          err("E129", "'#{name}' is a module; name something in it, such as #{name}.f(...)", line, col)
        else
          err("E101", "undefined variable '#{name}'", line, col)
        end
        "error"
      in TypeExpr[type:, line:, col:]
        # f.type from @typeInfo is already resolved.
        e.info[:type] = resolve_type(type, line, col) unless e.info[:canon]
        "type"
      in CtVal[val:, line:, col:]
        err("E161", "#{ct_what(val)} is known only when compiling: switch on it, walk it with inline for, or read a name, type or number from it", line, col) unless val[0] == :error
        "error"
      in Unary[op:, operand:, line:, col:]
        if op == "-" && operand.is_a?(IntLit)
          # -128 as one literal, so it fits i8.
          t = num_target(expected) || e.info[:ct_val]&.type || "i64"
          if float?(t)
            operand.info = {}
            operand.ty = t
            e.info[:neg_lit] = true
            return t
          end
          if !signed?(t)
            err("E103", "cannot negate a #{t}: it is unsigned", line, col)
            return "error"
          end
          operand.info = {}
          operand.ty = int_lit(Egg.neg_int(operand.value), t, operand.line, operand.col)
          e.info[:neg_lit] = true
          return operand.ty
        end
        t = check_expr(operand, op == "-" || op == "~" ? num_target(expected) : nil)
        if op == "~"
          if t != "error" && !int?(t)
            err("E103", "'~' needs an integer, found #{t}", operand.line, operand.col)
            return "error"
          end
          t
        elsif op == "-"
          if t != "error" && !signed?(t) && !float?(t)
            err("E103", int?(t) ? "cannot negate a #{t}: it is unsigned" : "expected a signed integer or a float, found #{t}", line, col)
            return "error"
          end
          t
        else
          # ! of a distinct bool is that type.
          return t if t != "error" && distinct?(t) && under(t) == "bool"
          expect_type("bool", t, operand)
          "bool"
        end
      in Binary[op:, lhs:, rhs:, line:, col:]
        t = check_binary(op, lhs, rhs, line, col, expected)
        # Text comparisons borrow both sides (and/or run the right side
        # later, so they cannot clash).
        check_nested_writes([lhs, rhs]) unless op == "and" || op == "or"
        t
      in Call[name:, args:, line:, col:]
        check_call(e, name, args, line, col)
      in MethodCall[obj:, name:, args:, line:, col:]
        check_method_call(e, obj, name, args, line, col, expected)
      in Builtin[name:, args:, line:, col:]
        check_builtin(e, name, args, expected, line, col)
      in Field[obj:, name:, line:, col:]
        unless module_ref(obj).nil?
          # m.Point / m.Color: a type of another module
          obj.info = {}
          obj.ty = "module"
          q = qualify("#{obj.name}.#{name}")
          return const_use(e, @consts[q]) if @consts.key?(q)
          t = type_named("#{obj.name}.#{name}")
          if t.nil?
            q = qualify("#{obj.name}.#{name}")
            if @sigs.key?(q)
              return fn_value(e, @sigs[q], "#{obj.name}.#{name}", line, col)
            elsif @generic_fns.key?(q)
              err("E103", "'#{obj.name}.#{name}' is a generic function; call it with (...)", line, col)
            elsif @type_fns.key?(q)
              err("E108", "'#{obj.name}.#{name}' is a type function; write #{obj.name}.#{name}(...) with its arguments", line, col)
            else
              err("E122", "module '#{obj.name}' declares no '#{name}'", line, col)
            end
            return "error"
          end
          e.info[:type] = t
          return "type"
        end
        t = check_expr(obj)
        if t == "type"
          enum_t = obj.info[:type]
          info = @types[enum_t]
          # Point.norm: a function the type declares, as a value of its
          # declared type (a method's self is its first parameter), unless
          # the name is a member of the enum or union.
          member = info && %i[union enum].include?(info.kind) && (info.kind == :enum ? info.members.include?(name) : (info.fields || []).any? { |f| f[0] == name })
          if !member && !enum_t.nil?
            sig = @sigs[method_key(enum_t, name)]
            return fn_value(e, sig, "#{enum_t}.#{name}", line, col) unless sig.nil?
          end
          return union_tag_value(e, info, enum_t, name, line, col) if info&.kind == :union
          if %i[buf soa].include?(info&.kind)
            if name == "empty"
              e.info[:buf_empty] = true
              return enum_t
            end
            err("E122", "#{enum_t} has no member '#{name}' (#{info.kind == :buf ? 'Buf' : 'MultiArrayList'}(T).empty is an empty #{info.kind == :buf ? 'buffer' : 'MultiArrayList'})", line, col)
            return "error"
          end
          if info&.kind == :enum
            idx = info.members.index(name)
            if idx.nil?
              err("E122", "#{enum_t} has no member '#{name}'", line, col)
              return "error"
            end
            e.info[:enum_index] = idx
            return enum_t
          end
          err("E122", "#{enum_t || 'this type'} has no member '#{name}'", line, col) unless enum_t.nil?
          return "error"
        end
        check_borrowed(obj, t)
        field_type(t, name, line, col)
      in Index[obj:, index:, line:, col:]
        t = check_expr(obj)
        check_borrowed(obj, t)
        expect_type("i64", check_expr(index), index)
        # s.get()[i]: i must not close or replace s first.
        check_bounds_writes(obj, index, nil, "an index into") unless shared_root(obj).nil?
        e.info[:len] = @types[t]&.len
        index_type(t, line, col)
      in SliceExpr[obj:, lo:, hi:, line:, col:]
        check_slice(e, obj, lo, hi, line, col)
      in StructLit[type:, fields:, line:, col:]
        check_struct_lit(e, type, fields, line, col)
      in ArrayLit[type:, items:, line:, col:]
        check_array_lit(type, items, expected, line, col)
      in EnumLit[name:, line:, col:]
        target = value_target(expected) || e.info[:ct_val]&.type
        info = target.nil? ? nil : @types[target]
        if !info.nil? && info.kind == :union
          return union_tag_value(e, info, target, name, line, col)
        end
        if !info.nil? && %i[buf soa].include?(info.kind) && name == "empty"
          e.info[:buf_empty] = true
          return target
        end
        if info.nil? || info.kind != :enum
          err("E115", "cannot infer the enum type of '.#{name}'; write Type.#{name}", line, col) unless expected == "error"
          return "error"
        end
        idx = info.members.index(name)
        if idx.nil?
          err("E122", "#{target} has no member '#{name}'", line, col)
          return "error"
        end
        e.info[:enum_index] = idx
        target
      in ErrorLit[name:]
        e.info[:error_id] = error_id(name)
        "anyerror"
      in Try[expr:, line:, col:]
        inner_expected = expected.nil? || expected == "error" ? nil : "!#{expected}"
        inner_expected = nil unless !inner_expected.nil? && @types.key?(inner_expected)
        t = check_expr(expr, inner_expected)
        return "error" if t == "error"
        unless t.start_with?("!")
          err("E118", "'try' needs an error union (!T), found #{t}", line, col)
          return "error"
        end
        unless cur_ret.start_with?("!")
          err("E118", "'try' can only be used in a function that returns !T; #{cur_fn_name} returns #{cur_ret}", line, col)
        end
        @types[t].inner
      in Catch[expr:, fallback:, line:, col:, capture:]
        t = check_expr(expr)
        ok = t != "error" && t.start_with?("!")
        err("E118", "'catch' needs an error union (!T), found #{t}", line, col) unless ok || t == "error"
        inner = ok ? @types[t].inner : nil
        # The error, named by |e|, is in scope only in the fallback.
        @scopes << {}
        unless capture.nil? || capture[0] == "_"
          declare(capture[0], VarInfo.new("anyerror", false, false, false, capture[1], capture[2], false, false))
        end
        if inner == "void" && !fallback_jump?(fallback) && !fallback.is_a?(Block)
          # `f() catch g()`: on error, run g(), which must be void.
          ft = check_expr(fallback)
          if ft != "void" && ft != "error"
            err("E118", "the fallback of a !void catch is an action and must be void, found #{ft}", fallback.line, fallback.col)
          end
        else
          check_orelse_fallback(fallback, inner, "catch", line, col)
        end
        close_scope(@scopes.pop)
        ok ? inner : "error"
      in Orelse[expr:, fallback:, line:, col:]
        t = check_expr(expr)
        unless @types[t]&.kind == :opt
          err("E118", "'#{e.capture ? 'while (x) |v|' : 'orelse'}' needs an optional (?T), found #{t}", line, col) unless t == "error"
          check_orelse_fallback(fallback, nil, "orelse", line, col)
          return "error"
        end
        inner = @types[t].inner
        check_orelse_fallback(fallback, inner, "orelse", line, col)
        inner
      in IfExpr[cond:, then_expr:, else_expr:, line:, col:]
        expect_bool(check_expr(cond), cond)
        # A branch may be a slice (x[lo..hi]): the if then yields one, which
        # views what either branch does, and goes where slices may.
        slice_ok = @slice_ok
        @slice_ok = true
        # Both branches have the type the context expects, or else the
        # first one's; a literal (5, .red, null) takes the other's.
        first, second = expected.nil? && untyped_lit?(then_expr) && !untyped_lit?(else_expr) ? [else_expr, then_expr] : [then_expr, else_expr]
        t1 = check_expr(first, expected)
        want = expected || t1
        t2 = check_expr(second, want)
        @slice_ok = slice_ok
        # A branch that never gives a value takes the other's type.
        want = t2 if expected.nil? && t1 == "noreturn"
        if expected.nil? && !fits?(want, t2)
          found = first.equal?(then_expr) ? "#{t1} and #{t2}" : "#{t2} and #{t1}"
          err("E103", "the branches of an if with a value must have one type, found #{found}; give the result a type (const x: ?i64 = ...) if one fits it", line, col)
          return "error"
        end
        expect_type(want, t1, first)
        expect_type(want, t2, second)
        t = want == "error" ? t2 : want
        unless t == "error" || t == "noreturn" || (storable?(t) && t != "module") || !slice_in(t).nil?
          err("E103", "an if with a value needs values, found #{t}; for actions use an if statement", line, col)
          return "error"
        end
        t
      in AddrOf[expr: place, line:, col:]
        unless unsafe?
          err("E121", "'&' marks an inout argument; it is only allowed directly in a call (taking an address needs `allow unsafe`)", line, col)
          return "error"
        end
        address_of(place)
      in Deref[expr: ptr, line:, col:]
        t = check_expr(ptr)
        return "error" if t == "error" || !require_unsafe("'.*'", line, col)
        inner = pointee(t)
        if inner.nil?
          err("E103", "'.*' needs a pointer, found #{t}", line, col)
          return "error"
        end
        inner
      in FnLit
        check_fn_lit(e)
      in NullLit[line:, col:]
        t = expected
        t = @types[t].inner if !t.nil? && @types[t]&.kind == :err
        return t if @types[t]&.kind == :opt
        if t.nil? || pointee(t).nil?
          err("E115", "cannot infer the pointer type of null; give it a type such as *i64", line, col) unless expected == "error"
          return "error"
        end
        t
      in StructTypeExpr[line:, col:]
        err("E120", "'struct { ... }' is only allowed as the body of a type function", line, col)
        "error"
      in ComptimeExpr
        check_comptime(e, expected)
      else
        raise "typecheck: unhandled expression #{e.class}"
      end
    end

    # `.none` / `Shape.none`: a union member without a payload.
    def union_tag_value(e, info, t, name, line, col)
      idx = info.fields.index { |n, _| n == name }
      if idx.nil?
        err("E122", "#{t} has no member '#{name}'", line, col)
        return "error"
      end
      if info.fields[idx][1] != "void"
        err("E123", "'#{name}' carries a #{info.fields[idx][1]}; write #{t}{ .#{name} = value }", line, col)
        return "error"
      end
      e.info[:union_tag] = idx
      t
    end

    # A type named by an identifier in a value position, or nil.
    def type_named(name)
      return @tenv[name] if @tenv.key?(name)
      return name if PRIMS.include?(name)
      return fs_value_type(name) if FS_VALUE_TYPES.include?(name)
      return net_value_type(name) if NET_VALUE_TYPES.include?(name)
      d = @decls[qualify(name)]
      d.nil? ? nil : decl_type(d)
    end

    # "; there is no import named 'u'" for "u.Point" without the import.
    def module_hint(name)
      dot = name.index(".")
      return "" if dot.nil?
      m = name[0...dot]
      @mod.aliases.key?(m) ? "; module '#{m}' declares no '#{name[(dot + 1)..]}'" : "; there is no import named '#{m}'"
    end

    def field_type(t, name, line, col)
      return "error" if t == "error"
      info = @types[t]
      if info&.kind == :union
        err("E122", "#{t} is a union; read its members with switch", line, col)
        return "error"
      end
      if info.nil? || info.kind != :struct
        err("E122", "a #{t} has no field '#{name}'", line, col)
        return "error"
      end
      f = info.fields.find { |n, _| n == name }
      if f.nil?
        hint = @sigs.key?(method_key(t, name)) ? "; '#{name}' is a method, call it with (...)" : ""
        err("E122", "#{t} has no field '#{name}'#{hint}", line, col)
        return "error"
      end
      f[1]
    end

    def index_type(t, line, col)
      return "error" if t == "error"
      elem = elem_type(t)
      return elem unless elem.nil?
      err("E103", "cannot index a #{t}", line, col)
      "error"
    end

    # Both operands of an arithmetic or ordering operator have one integer
    # type; a literal takes the other side's type (or, for arithmetic, the
    # type the context expects), so `x + 1` works for any integer x.
    def check_binary(op, lhs, rhs, line, col, expected = nil)
      return check_shift(op, lhs, rhs, expected) if SHIFT_OPS.include?(op)
      arith = ARITH_OPS.include?(op)
      typed_by_other = (op == "==" || op == "!=" || arith || INT_OPS.include?(op) || ORDER_OPS.include?(op))
      hint = arith || INT_OPS.include?(op) ? num_target(expected) : nil
      # The typed side goes first and types the literal; of two literals,
      # a float one does (2 * 1.5 is f64).
      # A slice may be compared directly (b[0..3] == "row"): it lives only
      # as long as the comparison.
      operand = lambda do |x, want|
        op_eq = op == "==" || op == "!=" || ORDER_OPS.include?(op)
        op_eq && slice_expr?(x) ? check_slice_arg(x, nil) : check_expr(x, want)
      end
      if typed_by_other && untyped_lit?(lhs) && (!untyped_lit?(rhs) || (float_lit?(rhs) && !float_lit?(lhs)))
        rt = operand.(rhs, hint)
        lt = check_expr(lhs, rt)
      else
        lt = operand.(lhs, hint)
        rt = operand.(rhs, typed_by_other ? lt : nil)
      end
      if INT_OPS.include?(op)
        # No float remainder: C's fmod (libm) is one extern fn away.
        fmod = op == "%" ? " (for floats, declare fmod from libm)" : ""
        if lt != "error" && !int?(lt)
          err("E103", "'#{op}' needs integers, found #{lt}#{float?(lt) ? fmod : ''}", lhs.line, lhs.col)
        elsif rt != "error" && !int?(rt)
          err("E103", "'#{op}' needs integers, found #{rt}#{float?(rt) ? fmod : ''}", rhs.line, rhs.col)
        elsif lt != "error" && rt != "error" && lt != rt
          err("E103", "'#{op}' needs both sides of one type, found #{lt} and #{rt}; convert one with @as", line, col)
        end
        return int?(lt) ? lt : "error"
      elsif ORDER_OPS.include?(op) && lt == rt && distinct?(lt) && str_like?(lt)
        # Two of one distinct str order as text does.
        return "bool"
      elsif ORDER_OPS.include?(op) && (text?(lt) || text?(rt))
        # Text orders by its bytes, as unsigned, the shorter of two with
        # one start first ("ab" < "abc"), whichever kind each side is.
        if lt == "error" || rt == "error"
          # already reported
        elsif !text?(lt) || !text?(rt)
          other, side = text?(lt) ? [rt, rhs] : [lt, lhs]
          err("E103", "'#{op}' compares text with text or numbers with numbers, found #{other}", side.line, side.col)
        else
          check_borrowed(lhs, lt)
          check_borrowed(rhs, rt)
        end
        return "bool"
      elsif arith || ORDER_OPS.include?(op)
        if lt != "error" && !num?(lt)
          err("E103", "'#{op}' needs numbers, found #{lt}", lhs.line, lhs.col)
        elsif rt != "error" && !num?(rt)
          err("E103", "'#{op}' needs numbers, found #{rt}", rhs.line, rhs.col)
        elsif lt != "error" && rt != "error" && lt != rt
          err("E103", "'#{op}' needs both sides of one type, found #{lt} and #{rt}; convert one with @as", line, col)
        end
        return arith ? (num?(lt) ? lt : "error") : "bool"
      elsif op == "==" || op == "!="
        if lt != "error" && rt != "error"
          if lt == "type" || rt == "type"
            err("E103", "types are compared only in an if condition, which is decided at compile time: if (K == str) { ... }", line, col)
          elsif text?(lt) && text?(rt)
            # Text compares by its bytes, whichever kind each side is; a
            # Buf(u8) is only looked at.
            check_borrowed(lhs, lt)
            check_borrowed(rhs, rt)
          elsif (lhs.is_a?(NullLit) || rhs.is_a?(NullLit)) && @types[lt]&.kind == :opt
            # opt == null asks only whether there is a value. An owned one
            # must be unwrapped where it is made: nothing could free it.
            if owned?(@types[lt].inner)
              err("E133", "a #{lt} must be unwrapped where it is made (orelse, or if (x) |v| { ... }): compared with null, nothing would free its value", line, col)
            end
          elsif lt != rt
            err("E103", "cannot compare #{lt} with #{rt}", line, col)
          elsif owned?(lt)
            err("E103", "cannot compare #{lt} with #{op}: it owns buffers; compare their elements", line, col)
          elsif !comparable?(lt)
            err("E103", "cannot compare values of type #{lt} with #{op}; compare their fields", line, col)
          end
        end
        "bool"
      else # and / or
        # Of one distinct bool, the result is that type.
        return lt if lt == rt && distinct?(lt) && under(lt) == "bool"
        expect_type("bool", lt, lhs)
        expect_type("bool", rt, rhs)
        "bool"
      end
    end

    # x << n, x >> n: x is any integer, and a literal x takes the type the
    # context expects (const m: u8 = 1 << 7); n is any integer type. A
    # literal n must be below x's width.
    def check_shift(op, lhs, rhs, expected)
      want = num_target(expected)
      lt = check_expr(lhs, int?(want) ? want : nil)
      rt = check_expr(rhs)
      if lt != "error" && !int?(lt)
        err("E103", "'#{op}' shifts an integer, found #{lt}", lhs.line, lhs.col)
        return "error"
      end
      if rt != "error" && !int?(rt)
        err("E103", "'#{op}' shifts by an integer, found #{rt}", rhs.line, rhs.col)
      elsif lt != "error" && rt != "error"
        n = rhs.is_a?(IntLit) ? rhs.value : (rhs.is_a?(Unary) && rhs.info&.[](:neg_lit) ? Egg.neg_int(rhs.operand.value) : nil)
        bits = int_bits(lt)
        if !n.nil? && (n.is_a?(String) || n < 0 || n >= bits)
          err("E003", "cannot shift a #{lt} by #{n}: the amount must be 0 to #{bits - 1}", rhs.line, rhs.col)
        end
      end
      lt
    end

    def int_bits(t)
      t = under(t)
      t == "usize" ? 64 : t[1..].to_i
    end

    def comparable?(t)
      %w[bool str anyerror].include?(under(t)) || num?(t) || [:enum, :ptr, :fn].include?(@types[t]&.kind)
    end

    # Each of these holds for a distinct type when it holds for the type
    # it is made from, whose operations it has.
    def int?(t)
      INT_TYPES.include?(under(t))
    end

    def float?(t)
      FLOAT_TYPES.include?(under(t))
    end

    def num?(t)
      int?(t) || float?(t)
    end

    def signed?(t)
      int?(t) && under(t).start_with?("i")
    end

    # The type a distinct type is made from (a number, bool or str); any
    # other type itself.
    def under(t)
      info = t.nil? ? nil : @types[t]
      !info.nil? && info.kind == :distinct ? info.inner : t
    end
    public :under

    def distinct?(t)
      @types[t]&.kind == :distinct
    end

    # The expressions whose ty erase_distinct rewrites.
    TYPED_NODES = [IntLit, FloatLit, BoolLit, StrLit, Var, Unary, Binary, Call, Builtin, Field, Index, SliceExpr,
                   MethodCall, StructLit, ArrayLit, EnumLit, ErrorLit, AddrOf, Try, Catch, Orelse, IfExpr, TypeExpr,
                   Deref, NullLit, VarDecl].freeze

    # Once checked, a distinct type is the type it is made from: code
    # generation sees only that, in the code it emits and in the types
    # holding one (Buf(NodeId) holds u32s).
    def erase_distinct
      found = false
      @types.each_value { |info| found = true if info.kind == :distinct }
      return unless found
      @types.each_value do |info|
        next if info.kind == :distinct
        info.inner = under(info.inner) if info.inner.is_a?(String)
        info.elem = under(info.elem) if info.elem.is_a?(String)
        (info.fields || []).each { |f| f[1] = under(f[1]) if distinct?(f[1]) }
      end
      @concrete.each do |sig|
        (sig.params || []).each { |p| p[0] = under(p[0]) }
        sig.ret = under(sig.ret) if sig.ret.is_a?(String)
        erase_node(sig.func)
      end
      @consts.each_value { |c| erase_node(c.lit) }
    end
    public :erase_distinct

    def erase_node(n)
      if n.is_a?(Array)
        n.each { |x| erase_node(x) }
      elsif n.is_a?(Struct)
        n.ty = under(n.ty) if TYPED_NODES.include?(n.class) && n.ty.is_a?(String)
        n.each_pair { |k, v| erase_node(v) unless k == :info || k == :ty }
      end
    end

    # A str, or a distinct type made from one: it indexes, slices and loops
    # as a str does.
    def str_like?(t)
      under(t) == "str"
    end

    # The number type a literal should take where `expected` is wanted
    # (T, or the T of !T or ?T), or nil.
    # The type a value has where expected wants it: T for !T, ?T, ??T
    # and !?T.
    def value_target(expected)
      t = expected
      t = @types[t].inner if !t.nil? && @types[t]&.kind == :err
      opt_base(t)
    end

    def num_target(expected)
      t = value_target(expected)
      !t.nil? && num?(t) ? t : nil
    end

    # A literal whose type comes from context: 5, -5, 1.5, .red, null.
    def untyped_lit?(e)
      e.is_a?(IntLit) || e.is_a?(FloatLit) || e.is_a?(EnumLit) || e.is_a?(NullLit) ||
        (e.is_a?(Unary) && e.op == "-" && (e.operand.is_a?(IntLit) || e.operand.is_a?(FloatLit)))
    end

    # Literals and arithmetic on literals only: 300, -5, 1 / 2.
    def literal_math?(e)
      return true if untyped_lit?(e)
      case e
      in Unary[op: "-" | "~", operand:] then literal_math?(operand)
      in Binary[op: "+" | "-" | "*" | "/" | "%" | "+%" | "-%" | "*%" | "&" | "|" | "^", lhs:, rhs:] then literal_math?(lhs) && literal_math?(rhs)
      in Binary[op: "<<" | ">>", lhs:] then literal_math?(lhs)
      else false
      end
    end

    def float_lit?(e)
      e.is_a?(FloatLit) || (e.is_a?(Unary) && e.op == "-" && e.operand.is_a?(FloatLit))
    end

    # A float literal of type t: it must be finite there, and not round
    # to zero unless it is zero (it is rounded to the nearest value of t).
    def float_lit(text, t, line, col)
      v = text.to_f
      if v.infinite? || (under(t) == "f32" && v.abs > F32_MAX)
        err("E003", "float literal #{text} does not fit in #{t}", line, col)
        return "error"
      end
      if text.split(/[eE]/)[0].match?(/[1-9]/) && (v.zero? || (under(t) == "f32" && v.abs < F32_TINY))
        err("E003", "float literal #{text} is too small for #{t}: it rounds to zero", line, col)
        return "error"
      end
      t
    end

    # value: an Integer, or the digits of one above i64 (ints.rb).
    def int_lit(value, t, line, col)
      t ||= "i64"
      lo, hi = INT_RANGE[under(t)]
      fits = if value.is_a?(String)
               hi.nil? && !value.start_with?("-")
             else
               value >= lo && (hi.nil? || value <= hi)
             end
      unless fits
        err("E003", "integer literal #{value} does not fit in #{t} (#{lo} to #{hi || U64_MAX_TEXT})", line, col)
        return "error"
      end
      t
    end

    def printable?(t)
      %w[bool str Addr].include?(under(t)) || num?(t) || @types[t]&.kind == :enum || text?(t)
    end

    # A Buf(u8): text that can be freed.
    def bytes_buf?(t)
      info = @types[t]
      !info.nil? && info.kind == :buf && info.elem == "u8"
    end

    # Bytes that read as text: a str, a []u8, or a Buf(u8).
    def text?(t)
      t == "str" || t == "[]u8" || bytes_buf?(t)
    end

    # ---- calls --------------------------------------------------------

    # name: as written ("f", or "m.f" for a call into module m)
    def check_call(e, written, args, line, col)
      local = lookup(written)
      return check_indirect_call(e, local, args, written, line, col) unless local.nil?
      name = qualify(written)
      if %w[Buf MultiArrayList Shared ConcurrentMap MapEntry].include?(written)
        types = args.map { |a| type_arg(a) }
        return "error" if types.include?("error")
        e.info[:type] = case written
                        when "Buf" then buf_type(types, line, col)
                        when "MultiArrayList" then soa_type(types, line, col)
                        when "Shared" then shared_type(types, line, col)
                        when "ConcurrentMap" then cmap_type(types, line, col)
                        else map_entry_of(types, line, col)
                        end
        return e.info[:type] == "error" ? "error" : "type"
      end
      if @type_fns.key?(name)
        types = type_fn_args(@type_fns[name], args, line, col, written)
        return "error" if types.nil?
        e.info[:type] = instantiate_type_fn(name, types, line, col)
        return "type"
      end
      gf = @generic_fns[name]
      unless gf.nil?
        sig = instantiate_generic_fn(gf, args, line, col)
        return "error" if sig.nil?
        runtime_args = []
        gf.params.each_with_index { |p, i| runtime_args << args[i] unless p.mode == "comptime" }
        e.info[:c_name] = sig.c_name
        e.info[:sig] = sig
        e.info[:args] = runtime_args
        e.info[:params] = sig.params
        record_call(sig, line, col)
        check_args(sig, runtime_args, written, line, col)
        note_borrows(e, sig, sig.params, runtime_args)
        return sig.ret
      end
      sig = @sigs[name]
      if sig.nil?
        args.each { |a| check_expr(a) }
        if written.include?(".") && @mod.aliases.key?(written[0...written.index(".")])
          err("E102", "undefined function '#{written}'#{module_hint(written)}", line, col)
        else
          err("E102", "undefined function '#{written}'", line, col)
        end
        return "error"
      end
      e.info[:c_name] = sig.c_name
      e.info[:sig] = sig
      e.info[:args] = args
      e.info[:params] = sig.params
      record_call(sig, line, col)
      check_args(sig, args, written, line, col)
      note_borrows(e, sig, sig.params, args)
      sig.ret
    end

    # A function used as a value: its type is fn(...) R. Whoever takes the
    # value can call it, so for the capability check this is a call edge
    # (a module may hand out a function that uses its capabilities, as it
    # may hand out a capability value).
    def fn_value(e, sig, name, line, col)
      return "error" if sig.params.any? { |t, _| t == "error" } || sig.ret == "error"
      enqueue(sig)
      record_call(sig, line, col)
      e.info[:fn_ref] = sig.c_name
      fn_type(sig.params.map(&:first), sig.ret, sig.params.map(&:last))
    end

    # f(args) where f is a local of function type.
    def check_indirect_call(e, info, args, written, line, col)
      ft = @types[info.type]
      if ft&.kind == :closure
        e.info[:closure] = true
        e.info[:caps] = @closure_caps[info] || []
        inherit_caps(e.info[:caps])
        ft = @types[ft.inner]
      end
      info.used = true
      unless ft&.kind == :fn
        args.each { |a| check_expr(a) }
        err("E102", "'#{written}' is a variable, not a function", line, col) unless info.type == "error"
        return "error"
      end
      e.info[:indirect] = true
      e.info[:args] = args
      e.info[:params] = fn_params(ft)
      check_args(Sig.new(written, e.info[:params], ft.inner), args, written, line, col)
      note_borrows(e, Sig.new(written, e.info[:params], ft.inner), e.info[:params], args)
      ft.inner
    end

    # A call edge for the capability check.
    def record_call(sig, line, col)
      @diagnostics.concat(@sig_errors.delete(sig)) if @sig_errors.key?(sig)
      if @ct_deferred.key?(sig)
        @ct_deferred.delete(sig)
        sig.checked = true
        @queue << sig
      end
      unless (c = @unavailable[sig]).nil?
        err("E150", "the comptime code that works out #{base_name(c)} calls #{sig.name}, whose signature needs #{base_name(c)} itself", line, col)
      end
      @current.calls << [sig, line, col] unless @current.nil?
    end

    # A comptime argument: must name a type.
    def type_arg(a)
      t = check_expr(a)
      return "error" if t == "error"
      if t != "type"
        err("E125", "this argument must be a type, found a value of type #{t}", a.line, a.col)
        return "error"
      end
      a.info[:type]
    end

    def instantiate_generic_fn(f, args, line, col)
      if f.params.length != args.length
        err("E104", "'#{f.name}' takes #{f.params.length} argument(s) but #{args.length} were given", line, col)
        args.each { |a| check_expr(a) }
        return nil
      end
      tenv = {}
      vals = {}  # value parameter -> CompVal
      shown = []
      mangled = []
      f.params.each_with_index do |p, i|
        next unless p.mode == "comptime"
        if p.type == "type"
          t = type_arg(args[i])
          return nil if t == "error"
          tenv[p.name] = t
          shown << t
          mangled << t
        else
          pt = value_param_type(f, p, tenv)
          if pt.nil?
            check_expr(args[i])
            return nil
          end
          v = cv_value(args[i], pt, p.name)
          return nil if v.nil?
          vals[p.name] = v
          shown << cv_show(v)
          mangled << cv_mangle(v)
        end
      end
      key = "#{f.name}(#{shown.join(', ')})"
      sig = @sigs[key]
      return sig unless sig.nil?
      copy = Egg.deep_copy(f)
      vals.each { |n, v| cv_subst_func(copy, n, v) }
      # repeat(3) is fn_repeat__3; max(i64) stays fn_max_i64.
      base = vals.empty? ? "fn_#{key}" : "fn_#{f.name}__#{mangled.join('__')}"
      sig = new_sig(f.name, copy, c_name(base), tenv, nil, nil)
      @sigs[key] = sig
      build_sig(sig)
      enqueue(sig)
      sig
    end

    def check_method_call(e, obj, name, args, line, col, expected = nil)
      unless module_ref(obj).nil?
        # m.f(...): a function of another module
        obj.info = {}
        obj.ty = "module"
        e.info[:static] = true
        return check_call(e, "#{obj.name}.#{name}", args, line, col)
      end
      t = check_expr(obj)
      return check_all_error(args) if t == "error"
      return check_spawn(e, args, line, col) if t == "Threads" && name == "spawn"
      return check_channel(e, args, line, col) if t == "Threads" && name == "channel"
      return check_share(e, args, line, col) if t == "Threads" && name == "share"
      return check_map(e, args, line, col) if t == "Threads" && name == "map"
      # The receiver is an operand too: an argument must not take it
      # (x.add(close(x))) before it is used.
      if soa?(t)
        r = check_soa_method(e, obj, t, name, args, line, col)
        check_nested_writes([obj] + args)
        return r
      end
      if shared?(t) || cmap?(t) || chan_end?(t)
        r = if shared?(t) then check_shared_method(e, obj, t, name, args, line, col)
            elsif cmap?(t) then check_cmap_method(e, obj, t, name, args, line, col)
            else check_chan_method(e, t, name, args, line, col)
            end
        check_nested_writes([obj] + args)
        return r
      end
      if CAP_METHODS.key?(t)
        r = check_cap_method(e, obj, t, name, args, line, col, expected)
        check_nested_writes([obj] + args)
        return r
      end
      if t == "type"
        owner = obj.info[:type]
        sig = @sigs[method_key(owner, name)]
        if sig.nil?
          err("E122", "#{owner} has no function '#{name}'", line, col)
          return check_all_error(args)
        end
        enqueue(sig)
        record_call(sig, line, col)
        e.info[:c_name] = sig.c_name
        e.info[:sig] = sig
        e.info[:static] = true
        e.info[:args] = args
        e.info[:params] = sig.params
        check_args(sig, args, "#{owner}.#{name}", line, col)
        note_borrows(e, sig, sig.params, args)
        return sig.ret
      end
      sig = @sigs[method_key(t, name)]
      field = @types[t]&.kind == :struct ? (@types[t].fields || []).find { |n, _| n == name } : nil
      if sig.nil? && !field.nil? && @types[field[1]]&.kind == :fn
        # s.f(args) where f is a field of function type
        ft = @types[field[1]]
        e.info[:field_call] = true
        e.info[:args] = args
        e.info[:params] = fn_params(ft)
        check_args(Sig.new(name, e.info[:params], ft.inner), args, name, line, col, [obj])
        note_borrows(e, Sig.new(name, e.info[:params], ft.inner), e.info[:params], args)
        return ft.inner
      end
      if sig.nil?
        hint = (@types[t]&.fields || []).any? { |n, _| n == name } ? "; '#{name}' is a field" : ""
        err("E122", "#{t} has no method '#{name}'#{hint}", line, col)
        return check_all_error(args)
      end
      self_t, self_mode = sig.params[0]
      if self_t != t
        err("E122", "'#{name}' is not a method of #{t}: its first parameter is not #{t}; call it as #{t}.#{name}(...)", line, col)
        return check_all_error(args)
      end
      if self_mode == "inout"
        check_lvalue(obj, "modify")
        mark_root_used(obj)
      elsif self_mode.nil?
        check_borrowed(obj, t)
      end
      enqueue(sig)
      record_call(sig, line, col)
      e.info[:c_name] = sig.c_name
      e.info[:sig] = sig
      e.info[:self_inout] = self_mode == "inout"
      e.info[:self_sink] = self_mode == "sink"
      e.info[:args] = args
      e.info[:params] = sig.params.drop(1)
      rest = Sig.new(sig.name, sig.params.drop(1), sig.ret)
      check_args(rest, args, name, line, col, [obj], self_inout: self_mode == "inout")
      note_borrows(e, sig, sig.params, [obj] + args)
      if self_mode == "inout"
        # The arguments are computed before the call, so reading plain
        # values of self is fine; a slice of it or a buffer moved out of it
        # would not be.
        path = inout_path(obj)
        clash = path.nil? ? nil : args.find { |a| holds?(a, path) }
        unless clash.nil?
          err("E117", "'#{path}' is passed to '#{name}' as inout self, and this argument borrows from it or moves part of it; copy what you need into a local first", clash.line, clash.col)
        end
      elsif self_mode == "sink" && owned?(t)
        # self is moved into the call, as for a sink argument.
        path = place_path(obj)
        clash = path.nil? ? nil : args.find { |a| mentions_path?(a, path) }
        unless clash.nil?
          err("E117", "'#{path}' is moved into '#{name}' as sink self and also used by this argument; copy what you need into a local first", clash.line, clash.col)
        end
      end
      sig.ret
    end

    # threads.spawn(f, x, ...): f(x, ...) on a new thread. Nothing may be
    # lent to it: what it is given it owns, or it is a plain value, so no
    # two threads can reach the same memory.
    def check_spawn(e, args, line, col)
      @current.direct["thread"] ||= [line, col, "Threads.spawn"]
      if args.empty?
        err("E104", "'spawn' takes a function and its arguments", line, col)
        return "error"
      end
      t = check_expr(args[0])
      ft = @types[t]
      unless ft&.kind == :fn
        err("E103", "'spawn' needs a function, found #{t}", args[0].line, args[0].col) unless t == "error"
        return check_all_error(args[1..])
      end
      err("E148", "a thread's function returns nothing, found #{ft.inner}: nobody could use the result yet", args[0].line, args[0].col) unless ft.inner == "void"
      params = fn_params(ft)
      params.each do |pt, mode|
        lent = mode == "inout" || (mode.nil? && (owned?(pt) || !slice_in(pt).nil?))
        next unless lent
        err("E148", "a thread cannot borrow a #{pt}: it may outlive the owner; take it as `sink`, or pass a copy", args[0].line, args[0].col)
      end
      check_args(Sig.new("spawn", params, "void"), args[1..], "spawn", line, col)
      e.info[:cap_method] = "Threads.spawn"
      e.info[:args] = args[1..]
      e.info[:params] = params
      "Thread"
    end

    # threads.channel(T, n): the receiving end of a channel of T that holds
    # up to n values.
    def check_channel(e, args, line, col)
      @current.direct["thread"] ||= [line, col, "Threads.channel"]
      if args.length != 2
        err("E104", "'channel' takes a type and a capacity, but #{args.length} were given", line, col)
        return check_all_error(args)
      end
      t = type_arg(args[0])
      expect_type("i64", check_expr(args[1], "i64"), args[1])
      if args[1].ty == "i64" && args[1].is_a?(Unary) && args[1].op == "-" && args[1].operand.is_a?(IntLit) &&
         (args[1].operand.value.is_a?(String) || args[1].operand.value >= 1)
        err("E103", "a channel's capacity cannot be negative", args[1].line, args[1].col)
      end
      return "error" if t == "error"
      e.info[:cap_method] = "Threads.channel"
      e.info[:chan_of] = t
      e.info[:args] = [args[1]]
      e.info[:params] = [["i64", nil]]
      chan_type("Receiver", [t], line, col)
    end

    # threads.share(v): v, moved into a Shared(T).
    def check_share(e, args, line, col)
      @current.direct["thread"] ||= [line, col, "Threads.share"]
      if args.length != 1
        err("E104", "'share' takes the value to share, but #{args.length} were given", line, col)
        return check_all_error(args)
      end
      t = check_expr(args[0])
      return "error" if t == "error"
      st = shared_type([t], args[0].line, args[0].col)
      return "error" if st == "error"
      check_args(Sig.new("share", [[t, "sink"]], "void"), args, "share", line, col)
      e.info[:cap_method] = "Threads.share"
      e.info[:args] = args
      e.info[:params] = [[t, "sink"]]
      st
    end

    SHARED_METHODS = %w[get copy clone close].freeze

    def check_shared_method(e, obj, t, name, args, line, col)
      elem = @types[t].elem
      @current.direct["thread"] ||= [line, col, "Shared.#{name}"]
      unless SHARED_METHODS.include?(name)
        err("E122", "Shared has no method '#{name}' (methods: #{SHARED_METHODS.join(', ')})", line, col)
        return check_all_error(args)
      end
      # A holder that is a temporary would never be closed.
      check_borrowed(obj, t) unless name == "close"
      params = name == "copy" ? [["Allocator", nil]] : []
      check_args(Sig.new(name, params, "void"), args, name, line, col)
      @current.direct["alloc"] ||= [line, col, "Shared.copy"] if name == "copy"
      e.info[:cap_method] = "Shared.#{name}"
      e.info[:args] = args
      e.info[:params] = params
      case name
      when "get", "copy" then elem
      when "clone" then t
      else "void"
      end
    end

    SOA_METHODS = %w[append len get set replace pop swap_remove items].freeze

    # s.append(a, v), s.get(i), s.items(.x), ...: the methods of a MultiArrayList(T).
    def check_soa_method(e, obj, t, name, args, line, col)
      elem = @types[t].elem
      unless SOA_METHODS.include?(name)
        err("E122", "MultiArrayList has no method '#{name}' (methods: #{SOA_METHODS.join(', ')})", line, col)
        return check_all_error(args)
      end
      if name == "items"
        check_borrowed(obj, t)
        return check_soa_items(e, obj, t, args, line, col)
      end
      # An element that owns memory exists only as its columns: get would
      # copy it out, set would drop the old one.
      if owned?(elem) && %w[get set].include?(name)
        how = name == "get" ? "borrow a field with s.items(.f)[i]" : "s.replace(i, v) puts v in and returns the old element to free or pass on"
        err("E139", "'#{name}' cannot #{name == "get" ? "copy out" : "drop"} an element of #{t}: it owns memory; #{how}", line, col)
        return check_all_error(args)
      end
      inout = %w[append set replace pop swap_remove].include?(name)
      if inout
        check_lvalue(obj, "modify")
        mark_root_used(obj)
      else
        check_borrowed(obj, t)
      end
      # An owned element is moved in.
      v = [elem, owned?(elem) ? "sink" : nil]
      params = { "append" => [["Allocator", nil], v], "get" => [["i64", nil]], "set" => [["i64", nil], v],
                 "replace" => [["i64", nil], v], "swap_remove" => [["i64", nil]] }.fetch(name, [])
      check_args(Sig.new(name, params, "void"), args, name, line, col)
      if inout
        # As for an inout self method: an argument may not move or lend
        # what the list holds (s.append(a, N{ .kids = s, .n = 0 })).
        path = inout_path(obj)
        clash = path.nil? ? nil : args.find { |x| holds?(x, path) }
        unless clash.nil?
          err("E117", "'#{path}' is changed by '#{name}', and this argument borrows from it or moves part of it; copy what you need into a local first", clash.line, clash.col)
        end
      end
      @current.direct["alloc"] ||= [line, col, "MultiArrayList.append"] if name == "append"
      e.info[:cap_method] = "MultiArrayList.#{name}"
      e.info[:self_inout] = inout
      e.info[:args] = args
      e.info[:params] = params
      case name
      when "len" then "i64"
      when "get", "replace", "swap_remove" then elem
      when "pop" then opt_type(elem)
      else "void"
      end
    end

    # &s.items(.x): the column of field x, writable, so s must be.
    def check_mut_column(call, msg = nil, code = "E103")
      call.info = {}
      t = check_lvalue(call.obj, "lend a writable column of")
      mark_root_used(call.obj)
      ty = if t == "error"
             "error"
           elsif soa?(t)
             check_soa_items(call, call.obj, t, call.args, call.line, call.col)
           else
             err(code, msg || "only a MultiArrayList lends a writable column with &s.items(.f), found #{t}", call.line, call.col)
             "error"
           end
      call.ty = ty
    end

    # s.items(.x): the column of field x, a []F viewing s. The column is a
    # place of its own (s.x in own.rb), so two columns may be lent as
    # writable slices at once.
    def check_soa_items(e, obj, t, args, line, col)
      elem = @types[t].elem
      unless args.length == 1 && args[0].is_a?(EnumLit)
        err("E104", "'items' takes the field whose column it lends: s.items(.x)", line, col)
        return "error"
      end
      f = args[0].name
      field = (@types[elem].fields || []).find { |n, _| n == f }
      if field.nil?
        err("E122", "#{elem} has no field '#{f}'", args[0].line, args[0].col)
        return "error"
      end
      args[0].info = {}
      args[0].ty = field[1]
      e.info[:cap_method] = "MultiArrayList.items"
      e.info[:soa_field] = f
      e.info[:args] = []
      e.info[:params] = []
      e.info[:borrow_args] = [obj]
      canon = "[]#{field[1]}"
      register(canon, :slice, line, col).elem = field[1]
      canon
    end

    CHAN_METHODS = { "Sender" => %w[send try_send clone close], "Receiver" => %w[recv recv_timeout sender clone close] }.freeze

    def check_chan_method(e, t, name, args, line, col)
      kind = t[0...t.index("(")]
      elem = @types[t].elem
      @current.direct["thread"] ||= [line, col, "#{kind}.#{name}"]
      unless CHAN_METHODS[kind].include?(name)
        err("E122", "#{kind} has no method '#{name}' (methods: #{CHAN_METHODS[kind].join(', ')})", line, col)
        return check_all_error(args)
      end
      params = { "send" => [[elem, "sink"]], "try_send" => [[elem, "sink"]], "recv_timeout" => [["i64", nil]] }.fetch(name, [])
      check_args(Sig.new(name, params, "void"), args, name, line, col)
      e.info[:cap_method] = "#{kind}.#{name}"
      e.info[:args] = args
      e.info[:params] = params
      case name
      when "send", "close" then "void"
      when "recv", "recv_timeout" then opt_type(elem)
      when "try_send" then try_send_type([elem], line, col)
      when "clone" then t
      else chan_type("Sender", [elem], line, col)
      end
    end

    # io.print(x), a.concat(s, t): a direct use of a capability.
    def check_cap_method(e, obj, t, name, args, line, col, expected = nil)
      m = CAP_METHODS[t][name]
      if m.nil? && t == "Allocator" && name == "create"
        err("E122", "a.create is now a.leak: a.leak(v) keeps a copy of v for the whole program and returns a *T", line, col)
        return check_all_error(args)
      elsif m.nil?
        err("E122", "#{t} has no method '#{name}' (methods: #{CAP_METHODS[t].keys.join(', ')})", line, col)
        return check_all_error(args)
      end
      cap = CAP_TYPES[t] || FILE_TYPES[t]
      @current.direct[cap] ||= [line, col, "#{t}.#{name}"] unless cap.nil?
      net_value_type("Interest") if t == "Poller"
      # A file or socket used without closing it, such as (try c.clone()).write(s),
      # would never be closed; close (join, detach for a Thread) ends a temporary.
      check_borrowed(obj, t) if FILE_TYPES.key?(t) && !%w[close join detach].include?(name)
      params, ret = m
      ret = ptr_type("u8") if ret == "*u8"
      if ret == "!Buf(u8)"
        ret = resolve_type(ErrType.new(GenericType.new("Buf", ["u8"])), line, col)
      elsif ret.start_with?("!?")
        ret = resolve_type(ErrType.new(OptType.new(ret[2..])), line, col)
      elsif ret.start_with?("!")
        ret = resolve_type(ErrType.new(ret[1..]), line, col)
      end
      ret = resolve_type(GenericType.new("Buf", ["u8"]), line, col) if ret == "Buf(u8)"
      ret = opt_type(ret[1..]) if ret.start_with?("?") && ret != "?T"
      pop = ret == "?T"
      if t == "Fs"
        FS_ERRORS.each { |n| error_id(n) }
        # fs.read(a, path) allocates what it returns.
        @current.direct["alloc"] ||= [line, col, "Fs.#{name}"] if %w[read real_path].include?(name)
      end
      # Reading standard input can fail, and fills a buffer.
      if (t == "Io" && name.start_with?("read_")) || (FILE_TYPES.key?(t) && name != "close" && t != "Atomic")
        error_id("IoFailed")
        @current.direct["alloc"] ||= [line, col, "#{t}.#{name}"] if name.start_with?("read") || %w[recv_from next peer_ip].include?(name)
      end
      error_id("LineTooLong") if name == "read_line_max"
      NET_ERRORS.each { |n| error_id(n) } if ret.start_with?("!") && (FILE_TYPES[t] == "net" || t == "Net")
      # a.concat(s, t, ...) takes two or more texts.
      params = ["text"] * args.length if t == "Allocator" && name == "concat" && args.length > 2
      # io.print(x, y, ...) and io.eprint take one or more values.
      params = ["printable"] * args.length if %w[Io Writer].include?(t) && name.end_with?("print") && !args.empty?
      if params.length != args.length
        err("E104", "'#{name}' takes #{params.length} argument(s) but #{args.length} were given", line, col)
        return check_all_error(args)
      end
      # The element type of a.alloc / a.resize: from the buffer, or from
      # the type the context expects (`var b: Buf(u8) = a.alloc(4, 0)`).
      want = value_target(expected)
      elem = owned?(want) ? @types[want].elem : nil
      leak_value = false
      params.each_with_index do |pt, i|
        a = args[i]
        if pt == "element"
          at = check_expr(a, elem)
          return "error" if at == "error"
          expect_type(elem, at, a) unless elem.nil?
          return value_type_error(at, "a Buf element", a.line, a.col) unless storable?(at)
          return owned_place_error(at, "a Buf element", a.line, a.col) if owned_err?(at)
          check_empty_fill(a, "a.#{name}") unless name == "push"
          # Buf(?i8) from a.alloc(n, 4) where one is expected.
          ret = buf_type([elem.nil? ? at : elem], a.line, a.col) if name == "alloc"
        elsif pt == "buffer"
          at = check_expr(a)
          if at != "error" && !owned?(at) && generic_instance? && storable?(at)
            # In a generic instance T may or may not own something: freeing
            # a T that owns nothing does nothing.
            nil
          elsif at != "error" && !owned?(at)
            err("E103", "'#{name}' frees a Buf, or a struct or array holding buffers; found #{at}", a.line, a.col)
          elsif at != "error" && !(r = resource_in(at)).nil?
            held = r == at ? "" : ", which holds a #{r}"
            err("E141", "a.free cannot end a #{at}#{held}: #{r} is an owned struct without a deinit; end it with its own API (such as a close method)", a.line, a.col)
          elsif at != "error"
            # a.free calls the deinit of each owned struct it frees, and
            # closes each Shared or Atomic, which uses thread as close does.
            deinits(at).each { |g| @current.calls << [g, line, col] }
            @current.direct["thread"] ||= [line, col, "Allocator.free"] if handle_in?(at)
          end
        elsif pt == "inout_buffer"
          unless a.is_a?(AddrOf)
            err("E121", "'#{name}' changes the buffer in place: pass it as &b", a.line, a.col)
            check_expr(a)
            return "error"
          end
          a.info = {}
          at = check_lvalue(a.expr, "resize")
          mark_root_used(a.expr)
          a.ty = at
          return "error" if at == "error"
          unless @types[at]&.kind == :buf
            err("E103", "'#{name}' changes the length of a Buf, found #{at}", a.line, a.col)
            return "error"
          end
          elem = @types[at].elem
          if t == "Poller" && name == "wait" && elem != net_value_type("PollEvent")
            err("E103", "'wait' fills a Buf(PollEvent), found #{at}", a.line, a.col)
            return "error"
          end
          if (name.start_with?("append_") || name.start_with?("read") || name == "recv_from" || name == "fill") && elem != "u8"
            err("E103", "'#{name}' writes #{name == "fill" ? "random bytes to a Buf(u8) or a []u8" : "text to a Buf(u8)"}, found #{at}", a.line, a.col)
            return "error"
          end
          ret = opt_type(elem) if pop
          path = inout_path(a.expr)
          clash = args.find { |o| !o.equal?(a) && !path.nil? && mentions_path?(o, path) }
          unless clash.nil?
            err("E117", "'#{path}' is passed as inout and also used by another argument of the same call", a.line, a.col)
          end
        elsif pt == "printable"
          at = slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a)
          if at == "void"
            err("E103", "'#{name}' cannot print a void value", a.line, a.col)
          elsif at != "error" && !printable?(at)
            err("E103", "'#{name}' prints numbers, bool, text (str, []u8, Buf(u8)) and enums, not #{at}", a.line, a.col)
          else
            check_borrowed(a, at)
          end
        elsif pt == "text"
          at = slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a, "str")
          if at != "error" && !text?(at)
            err("E103", "'#{name}' needs text: a str, a []u8 or a Buf(u8), found #{at}", a.line, a.col)
          else
            check_borrowed(a, at)
          end
        elsif pt == "integer"
          at = check_expr(a)
          err("E103", "'#{name}' needs an integer, found #{at}", a.line, a.col) unless at == "error" || int?(at)
        elsif pt == "cstring"
          # Reading bytes up to a 0 through a pointer: as unsafe as p.*.
          unless require_unsafe("a.#{name}", line, col)
            check_expr(a)
            return "error"
          end
          want = ptr_type("u8")
          expect_type(want, check_expr(a, want), a)
        elsif pt == "float"
          # A literal here is an f64: a.float_str(10).
          at = check_expr(a, "f64")
          err("E103", "'#{name}' needs a float, found #{at}", a.line, a.col) unless at == "error" || float?(at)
        elsif pt == "text_or_value"
          # a.leak(s) keeps text, a.leak(v) a copy of any other value, for
          # the whole program: a str for text, a *T otherwise.
          at = slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a)
          return "error" if at == "error"
          if text?(at)
            check_borrowed(a, at)
            next
          end
          return value_type_error(at, "an allocated value", a.line, a.col) unless storable?(at)
          return owned_place_error(at, "a pointer's target", a.line, a.col) if owned_or_err?(at)
          ret = ptr_type(at)
          leak_value = true
        else
          expect_type(pt, check_expr(a, pt), a)
        end
      end
      e.info[:cap_method] = leak_value ? "Allocator.leak_value" : "#{t}.#{name}"
      ret
    end

    def check_all_error(args)
      args.each { |a| check_expr(a) }
      "error"
    end

    # Check call arguments against a signature, including inout (&x) and
    # slice parameters, and the exclusivity rule (E117).
    def check_args(sig, args, name, line, col, receivers = [], self_inout: false)
      if sig.params.length != args.length
        err("E104", "'#{name}' takes #{sig.params.length} argument(s) but #{args.length} were given", line, col)
        args.each { |a| a.is_a?(AddrOf) ? check_expr(a.expr) : (slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a)) }
        return
      end
      inout_roots = []
      sig.params.each_with_index do |(pt, mode), i|
        a = args[i]
        if mode == "inout"
          unless a.is_a?(AddrOf)
            how = pt.start_with?("[]") ? "a writable slice as &x[lo..hi]" : "a variable as &x"
            err("E121", "parameter #{i + 1} of '#{name}' is inout: pass #{how}", a.line, a.col)
            slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a)
            next
          end
          a.info = {}
          if pt.start_with?("[]")
            if a.expr.is_a?(MethodCall) && a.expr.name == "items"
              # &s.items(.x): a writable column of a MultiArrayList.
              a.ty = check_mut_column(a.expr)
              expect_type(pt, a.ty, a) unless a.ty == "error"
              path = inout_path(a.expr)
              inout_roots << [path, a] unless path.nil?
              next
            end
            unless a.expr.is_a?(SliceExpr)
              err("E103", "parameter #{i + 1} of '#{name}' is an inout slice: pass &x[lo..hi], &x[0..] or &s.items(.f)", a.line, a.col)
              check_expr(a.expr)
              next
            end
            a.ty = check_mut_slice(a.expr)
            expect_type(pt, a.ty, a)
            path = inout_path(a.expr)
            inout_roots << [path, a] unless path.nil?
            next
          end
          t = check_lvalue(a.expr, "pass as inout")
          mark_root_used(a.expr)
          a.ty = t
          # The callee writes a pt into the place: it must be one, not a
          # value that would be wrapped (an i64 for an inout ?i64).
          if t != pt && t != "error" && fits?(pt, t)
            err("E103", "parameter #{i + 1} of '#{name}' is an inout #{pt}: pass a #{pt} variable, found #{t}", a.line, a.col)
          else
            expect_type(pt, t, a)
          end
          path = inout_path(a.expr)
          inout_roots << [path, a] unless path.nil?
        elsif slice_expr?(a)
          at = check_slice_arg(a, pt)
          expect_type(pt, at, a)
        elsif a.is_a?(AddrOf) && !pointee(opt_base(pt)).nil?
          at = check_expr(a, pt)
          expect_type(pt, at, a)
        elsif a.is_a?(AddrOf)
          err("E121", "parameter #{i + 1} of '#{name}' is not inout; remove the '&'", a.line, a.col)
          check_expr(a.expr)
        else
          at = check_expr(a, pt)
          check_borrowed(a, at) if mode.nil? && !empty_value?(a)
          if pt.start_with?("[]") && (@types[at]&.kind == :array)
            err("E103", "expected #{pt}, found #{at}; pass a slice of it: x[0..]", a.line, a.col)
          elsif closure?(at) && @types[at].inner == pt && mode.nil? && sig.func&.ext.nil?
            # A function parameter borrows a closure for the call.
            nil
          else
            expect_type(pt, at, a)
          end
        end
      end
      check_closure_args(args, inout_roots)
      # Exclusivity: a variable passed as inout may not appear anywhere else
      # in the same call, so the callee never sees two views of it.
      others = receivers + args
      # An inout self, like an &x argument, is handed over as a pointer
      # after the arguments are computed, so it borrows nothing early.
      check_nested_writes((self_inout ? [] : receivers) + args)
      inout_roots.each do |path, a|
        clash = others.find { |o| !o.equal?(a) && mentions_path?(o, path) }
        next if clash.nil?
        err("E117", "'#{path}' is passed as inout and also used by another argument of the same call", a.line, a.col)
      end
      # Likewise a value moved into the call (sink): another argument must
      # not borrow from it (a slice of it would outlive a free in the
      # callee). Several borrows of one value are fine.
      args.each_with_index do |a, i|
        next unless sig.params[i][1] == "sink"
        path = place_path(a)
        next if path.nil? || !owned?(a.ty)
        clash = others.find { |o| !o.equal?(a) && mentions_path?(o, path) }
        next if clash.nil?
        err("E117", "'#{path}' is moved into this call and also used by another argument of the same call", a.line, a.col)
      end
    end

    # A closure argument uses its variables while the callee runs: no other
    # argument may be one it writes, and none passed as inout one it uses.
    def check_closure_args(args, inout_roots)
      args.each do |a|
        caps = closure_caps(a)
        next if caps.nil?
        caps.each do |name, _, written, roots|
          inout_roots.each do |path, r|
            root = path.split(".").first
            next unless root == name || (roots || []).include?(root)
            err("E117", "'#{root}' is passed as inout and also used by the closure passed to the same call#{root == name ? '' : " (through '#{name}')"}", r.line, r.col)
          end
          next unless written
          # An inout one is reported above.
          clash = args.find { |o| !o.equal?(a) && closure_caps(o).nil? && !o.is_a?(AddrOf) && mentions_path?(o, name) }
          err("E117", "'#{name}' is changed by the closure passed to this call and also used by another argument of the same call", clash.line, clash.col) unless clash.nil?
        end
      end
    end

    def check_slice_arg(a, _expected)
      a.info = {}
      saved = @slice_ok
      @slice_ok = true
      begin
        a.ty = infer(a, nil)
      ensure
        # A branch of an if that yields a slice is still one afterwards.
        @slice_ok = saved
      end
    end

    # x[lo..hi]: the bounds may not change x (E117). x may be an element of
    # a buffer (b[i][lo..hi]), which a bound that grew b would move while
    # it is being sliced.
    def check_bounds_writes(obj, lo, hi, what = "a bound of a slice of")
      root = root_name(obj) || shared_root(obj)
      return if root.nil?
      [lo, hi].compact.each do |b|
        if inout_writes(b).any? { |p| p.is_a?(String) && p.split(".").first == root }
          err("E117", "'#{root}' is changed by #{what} it; compute it into a local first", b.line, b.col)
        end
      end
    end

    def check_slice(e, obj, lo, hi, line, col)
      # [_][]u8{ x, y }[0..], where a slice may go: an array of slices
      # made only to be sliced, so a call borrows each one.
      @slice_array_ok = @slice_ok && obj.is_a?(ArrayLit)
      t = check_expr(obj)
      check_borrowed(obj, t)
      expect_type("i64", check_expr(lo), lo)
      expect_type("i64", check_expr(hi), hi) unless hi.nil?
      check_bounds_writes(obj, lo, hi)
      return "error" if t == "error"
      e.info[:len] = @types[t]&.len
      return t if str_like?(t)
      info = @types[t]
      if info.nil? || !%i[array slice buf].include?(info.kind)
        err("E103", "cannot slice a #{t}", line, col)
        return "error"
      end
      unless @slice_ok
        err("E116", "a slice can only be passed directly as an argument; slices exist only as parameters and local slices", line, col)
        return "error"
      end
      canon = "[]#{info.elem}"
      register(canon, :slice, line, col).elem = info.elem
      canon
    end

    # A local slice names a part of a place, or another slice.
    # A slice expression: x[lo..hi], or @sliceFromPtr(p, n) in an unsafe file.
    def slice_expr?(e)
      e.is_a?(SliceExpr) || pointer_slice?(e)
    end

    def pointer_slice?(e)
      e.is_a?(Builtin) && e.name == "sliceFromPtr"
    end

    # ---- slices as results -------------------------------------------

    # The slice type a result of type t carries ("[]u8" for "!?[]u8"), or
    # nil if it carries none.
    def slice_in(t)
      return nil if t.nil?
      t = t[1..] if t.start_with?("!")
      t = t[1..] while t.start_with?("?")
      t.start_with?("[]") ? t : nil
    end

    # Could a parameter of type t hold elements of type elem that outlive
    # the call: behind a pointer (a slice, a Buf, a str), not in the
    # parameter's own copy? An array's elements are in that copy, so only
    # what they point to counts.
    def can_supply?(t, elem, seen = {})
      return false if seen[t]
      seen[t] = true
      return elem == "u8" if str_like?(t)
      info = @types[t]
      return false if info.nil?
      case info.kind
      when :slice, :buf then info.elem == elem || can_supply?(info.elem, elem, seen)
      when :soa then (@types[info.elem].fields || []).any? { |_, ft, _| ft == elem || can_supply?(ft, elem, seen) }
      when :array then can_supply?(info.elem, elem, seen)
      when :opt then can_supply?(info.inner, elem, seen)
      when :struct, :union then (info.fields || []).any? { |_, ft, _| ft != "void" && can_supply?(ft, elem, seen) }
      else false
      end
    end

    # The parameters (indexes in sig.params) a slice result may view, from
    # the signature alone: those named after `from`; for a method, self;
    # else every read-only parameter that can hold elements of its type.
    # nil if the result is not a slice.
    def slice_borrows(sig, ret)
      st = slice_in(ret)
      f = sig.func
      runtime = f.nil? ? [] : f.params.reject { |p| p.mode == "comptime" }
      unless f.nil? || f.from.nil? || !st.nil?
        name, line, col = f.from[0]
        err("E152", "`from` says what a slice result borrows, but '#{f.name}' returns #{ret}", line, col)
      end
      return nil if st.nil?
      elem = @types[st]&.elem
      return [] if elem.nil?
      unless f.nil? || f.from.nil?
        return f.from.filter_map do |name, line, col|
          i = runtime.index { |p| p.name == name }
          if i.nil?
            err("E152", "'#{name}' after `from` is not a parameter of '#{f.name}'", line, col)
            sig.checked_from = false
            next
          end
          t, mode = sig.params[i]
          if !mode.nil?
            err("E152", "a slice result cannot borrow '#{name}': it is #{article(mode)} parameter; only a plain (read-only) one lends for longer than the call", line, col)
            sig.checked_from = false
            next
          end
          unless t == "error" || can_supply?(t, elem)
            err("E152", "a slice result cannot borrow '#{name}': #{article(t)} holds no #{elem} that outlives the call", line, col)
            sig.checked_from = false
            next
          end
          i
        end.uniq
      end
      default_borrows(sig.params, elem, !f.nil? && !f.owner.nil? && runtime[0]&.name == "self")
    end

    # Without `from`: self for a method that can supply the elements, else
    # every read-only parameter that can.
    def default_borrows(params, elem, method = false)
      can = params.each_index.select { |i| params[i][1].nil? && can_supply?(params[i][0], elem) }
      method && can.include?(0) ? [0] : can
    end

    # A call of a function with a slice result: note the arguments it
    # borrows (its result views them, in the checker and in own.rb).
    def note_borrows(e, sig, params, args)
      ret = sig.ret
      return if slice_in(ret).nil?
      idx = sig.borrows || default_borrows(params, @types[slice_in(ret)]&.elem)
      e.info[:borrow_args] = idx.filter_map { |i| args[i] }
    end

    # What a slice-valued expression views: the variables whose storage it
    # points into ([] for static text and null), or a String saying why it
    # views nothing that lasts (a temporary). ret: it is being returned, so
    # it must not point into a parameter's or a loop variable's own copy.
    def view_sources(e, ret = false)
      case e
      in StrLit | NullLit | ErrorLit then []
      in Var[name:]
        info = lookup(name)
        return "'#{name}' is not a variable" if info.nil?
        return info.sources unless info.sources.nil?
        place_sources(e, ret)
      in SliceExpr[obj: ArrayLit => lit] if slices_lit?(lit)
        # [_][]u8{ x, y }[0..] views what its slices do (any other array
        # literal is a temporary of copies, below).
        lit.items.reduce([]) do |out, i|
          s = view_sources(i, ret)
          break s if s.is_a?(String)
          out | s
        end
      in Index[obj:] if !slice_in(e.ty || "").nil?
        # An element of a slice of slices views what the slice does.
        view_sources(obj, ret)
      in SliceExpr[obj:]
        return [] if pointer_slice?(e)
        t = obj.ty
        through = str_like?(t) || %i[slice buf].include?(@types[t]&.kind)
        return "it views an array inside '#{root_name(obj) || 'a value'}' itself, which is a copy that ends with the function; return a slice of what a Buf or slice parameter points to" if ret && !through && !behind_pointer?(obj)
        place_sources(obj, ret)
      in Call | MethodCall
        args = e.info&.dig(:borrow_args)
        return "it is a temporary" if args.nil?
        out = []
        args.each do |a|
          s = arg_sources(a, ret)
          return s if s.is_a?(String)
          out |= s
        end
        out
      in Orelse | Catch
        expr = e.expr
        fallback = e.fallback
        a = view_sources(expr, ret)
        return a if a.is_a?(String)
        fb = fallback.is_a?(Return) || fallback.is_a?(Break) || fallback.is_a?(Continue) ? nil : fallback_expr(fallback)
        return a if fb.nil?
        b = view_sources(fb, ret)
        b.is_a?(String) ? b : a | b
      in Try[expr:] then view_sources(expr, ret)
      in IfExpr[then_expr:, else_expr:]
        a = view_sources(then_expr, ret)
        return a if a.is_a?(String)
        b = view_sources(else_expr, ret)
        b.is_a?(String) ? b : a | b
      else "it is a temporary"
      end
    end

    # What an argument lends to a slice result: a slice argument what it
    # views, and any other the variable it is a part of.
    def arg_sources(a, ret)
      return view_sources(a, ret) if str_like?(a.ty) || !slice_in(a.ty).nil?
      return [] if empty_value?(a)
      place_sources(a, ret)
    end

    # Is e (a place) inside an element of a Buf or slice, so in memory that
    # is not a variable's own?
    def behind_pointer?(e)
      case e
      in Index[obj:] then %i[buf slice].include?(@types[obj.ty]&.kind) || behind_pointer?(obj)
      in Field[obj:] then behind_pointer?(obj)
      else false
      end
    end

    # The variable a place (v, v.f, v[i], v.f[i].g) is part of, as sources.
    def place_sources(e, ret)
      root = e
      root = root.obj while root.is_a?(Field) || root.is_a?(Index) || root.is_a?(SliceExpr)
      # trim(s)[1..]: a part of a lent slice views what it does.
      return view_sources(root, ret) if !root.is_a?(Var) && !slice_in(root.ty || "").nil?
      return "it is a temporary" unless root.is_a?(Var)
      info = lookup(root.name)
      return "'#{root.name}' is not a variable" if info.nil?
      return info.sources unless info.sources.nil?
      if ret && !(info.param && !info.inout && !info.sink)
        what = info.param ? "a#{info.sink ? ' sink' : 'n inout'} parameter" : "a local variable"
        return "'#{root.name}' is #{what}, whose storage the function does not lend"
      end
      [root.name]
    end

    # Not a variable's name: a local slice's sources hold it when the slice
    # views storage that ends with the function (a local, or an array in a
    # parameter's own copy), so it cannot be returned.
    LOCAL_STORAGE = "(local)"

    # The sources of a local slice of type ty holding value, or nil.
    def slice_view_sources(ty, value)
      return nil if ty == "error" || slice_in(ty).nil?
      r = view_sources(value, true)
      return r if r.is_a?(Array)
      l = view_sources(value)
      l.is_a?(Array) ? l | [LOCAL_STORAGE] : nil
    end

    # What the variable of `for (iter) |x|` is part of: x is a copy of an
    # element, so what its buffers point to is what iter views.
    def element_sources(iter, it)
      return nil if it == "error"
      s = str_like?(it) || !slice_in(it).nil? ? view_sources(iter) : place_sources(iter, false)
      s.is_a?(Array) ? s : nil
    end

    # return v from a function with a slice result: v may view only the
    # parameters its signature lends.
    def article(word)
      "#{word.match?(/\A[aeiou]/i) ? 'an' : 'a'} #{word}"
    end

    def check_returned_slice(value)
      return if @current.checked_from == false # its `from` is wrong (E152)
      srcs = view_sources(value, true)
      f = @current.func
      runtime = f.params.reject { |p| p.mode == "comptime" }
      allowed = (@current.borrows || []).map { |i| runtime[i].name }
      if srcs.is_a?(String)
        err("E151", "this slice cannot be returned: #{srcs}", value.line, value.col)
        return
      end
      bad = srcs.find { |n| !allowed.include?(n) }
      return if bad.nil?
      if bad == LOCAL_STORAGE
        err("E151", "this slice cannot be returned: it views storage that ends with the function (a local, or an array in a parameter's own copy)", value.line, value.col)
        return
      end
      info = lookup(bad)
      if info.nil? || !info.param
        err("E151", "this slice cannot be returned: it views '#{bad}', which ends with the function", value.line, value.col)
      elsif info.inout || info.sink
        err("E151", "this slice cannot be returned: it views '#{bad}', a#{info.sink ? ' sink' : 'n inout'} parameter; a slice result can only borrow a plain (read-only) one", value.line, value.col)
      else
        lent = allowed.empty? ? "no parameter" : allowed.map { |n| "'#{n}'" }.join(", ")
        how = f.from.nil? ? "; name what it views with `from #{(allowed + [bad]).uniq.join(', ')}` after the result type" : "; add '#{bad}' after `from`"
        err("E151", "this slice views '#{bad}', but by its signature '#{f.name}' returns a view of #{lent}#{how}", value.line, value.col)
      end
    end

    def local_view?(value, vt)
      return vt.start_with?("[]") if value.is_a?(Var)
      return true if pointer_slice?(value)
      return viewable?(value.obj) if value.is_a?(Index) && vt.start_with?("[]")
      value.is_a?(SliceExpr) && viewable?(value.obj)
    end

    # An array literal of slices, [_][]u8{ x, y }.
    def slices_lit?(lit)
      @types[lit.ty]&.elem.to_s.start_with?("[]")
    end
    public :slices_lit?

    # [_][]u8{ x, y }[0..], or an if choosing one: a slice of an array
    # made for a call, which a local cannot keep.
    def lit_slice?(e)
      case e
      in SliceExpr[obj: ArrayLit] then true
      in IfExpr[then_expr:, else_expr:] then lit_slice?(then_expr) || lit_slice?(else_expr)
      else false
      end
    end

    def viewable?(e)
      case e
      in Var then true
      in Field | Index | SliceExpr then viewable?(e.obj)
      else false
      end
    end

    # The variable holding the Shared(T) whose s.get() e is, or a field,
    # element or slice of; nil for anything else.
    def shared_root(e)
      e = e.obj while e.is_a?(Field) || e.is_a?(Index) || e.is_a?(SliceExpr) || column?(e)
      shared_get?(e) ? root_name(e.obj) : nil
    end

    # s.items(.x): a column of a MultiArrayList, lent by s.
    def column?(e)
      e.is_a?(MethodCall) && e.info.is_a?(Hash) && !e.info[:soa_field].nil?
    end
    public :column?

    # Does computing e, whose value is only copied from, hold path? Not
    # the places it reads, only what its indices and calls do.
    def copy_holds?(e, path)
      case e
      in Field[obj:] then copy_holds?(obj, path)
      in Index[obj:, index:] then copy_holds?(obj, path) || holds?(index, path)
      in MethodCall[obj:, info: { soa_field: String }] then copy_holds?(obj, path)
      else place_path(e).nil? && holds?(e, path)
      end
    end

    # The index expressions of a place: i and j in xs[i].f[j].
    def index_exprs(e)
      out = []
      while e.is_a?(Field) || e.is_a?(Index)
        out << e.index if e.is_a?(Index)
        e = e.obj
      end
      out
    end

    def root_name(e)
      case e
      in Var[name:] then name
      in Field[obj:] then root_name(obj)
      in Index[obj:] then root_name(obj)
      else nil
      end
    end

    # "v", "v.f.g" for a variable or a chain of fields of one; else nil.
    def place_path(e)
      case e
      in Var[name:] then name
      in Field[obj:, name:]
        p = place_path(obj)
        p.nil? ? nil : "#{p}.#{name}"
      else nil
      end
    end

    # The place an inout argument hands over: v.f for &v.f, and the whole
    # container for an element (&v.data[i] -> v.data).
    def inout_path(e)
      p = place_path(e)
      return p unless p.nil?
      case e
      in MethodCall[obj:, info: { soa_field: String => f }]
        # &s.items(.x): the column x, a place of its own.
        p = inout_path(obj)
        p.nil? ? nil : "#{p}.#{f}"
      in Field[obj:] then inout_path(obj)
      in Index[obj:] then inout_path(obj)
      in SliceExpr[obj:] then inout_path(obj)
      else nil
      end
    end

    def overlap?(a, b)
      a == b || a.start_with?("#{b}.") || b.start_with?("#{a}.")
    end

    # Does e take a slice of `path` (or of something overlapping it) or
    # move an owned part of it? Plain values read from it are copies.
    def holds?(e, path)
      p = place_path(e)
      return owned?(e.ty) && overlap?(p, path) unless p.nil?
      case e
      # [_][]u8{ x, f(y) }[0..]: what its elements hold, as an argument
      # each (an element that is a copy holds nothing).
      in SliceExpr[obj: ArrayLit => lit, lo:, hi:] then lit.items.any? { |x| holds?(x, path) } || holds?(lo, path) || (!hi.nil? && holds?(hi, path))
      in SliceExpr[obj:, lo:, hi:] then mentions_path?(obj, path) || holds?(lo, path) || (!hi.nil? && holds?(hi, path))
      in Index[obj:, index:]
        # An owned element is lent by its container: xs[0] holds xs. A
        # plain one is a copy, from any container (s.items(.id)[0] too).
        op = place_path(obj)
        return copy_holds?(obj, path) || holds?(index, path) unless owned?(e.ty)
        (op.nil? ? holds?(obj, path) : overlap?(op, path)) || holds?(index, path)
      # So is a plain field (s.items(.profile)[0].id).
      in Field[obj:] then owned?(e.ty) ? holds?(obj, path) : copy_holds?(obj, path)
      in Builtin[name: "len"] then false
      in Unary[operand:] then holds?(operand, path)
      in Binary[lhs:, rhs:] then holds?(lhs, path) || holds?(rhs, path)
      in Call[args:, info:]
        # A slice result views the arguments it borrows.
        borrowed = info&.[](:borrow_args) || []
        (borrowed + sunk(info&.[](:args) || args, info)).any? { |x| holds?(x, path) }
      in Builtin[args:] then args.any? { |x| holds?(x, path) }
      in MethodCall[obj:] if shared_get?(e)
        # s.get() lends what s holds; a value that owns nothing and is no
        # view (an i64, a plain struct) is a copy and holds nothing.
        (owned?(e.ty) || str_like?(e.ty) || !slice_in(e.ty).nil?) && holds?(obj, path)
      in MethodCall[obj:, info: { soa_field: String => f }]
        # s.items(.x) lends only the column x (of an element: the
        # container's column, as inout_path names it).
        op = inout_path(obj)
        op.nil? ? holds?(obj, path) : overlap?("#{op}.#{f}", path) || index_exprs(obj).any? { |x| holds?(x, path) }
      in MethodCall[obj:, args:, info:]
        # A borrowed argument is given back when the call returns.
        own_obj = info.nil? || info[:params].nil? || info[:self_sink]
        borrowed = info&.[](:borrow_args) || []
        (own_obj && holds?(obj, path)) || (borrowed + sunk(info&.[](:args) || args, info)).any? { |x| holds?(x, path) }
      in StructLit[fields:] then fields.any? { |f| holds?(f[1], path) }
      in ArrayLit[items:] then items.any? { |x| holds?(x, path) }
      in AddrOf[expr:] then mentions_path?(expr, path)
      in Try[expr:] then holds?(expr, path)
      in Catch[expr:, fallback:] then holds?(expr, path) || (!(fb = fallback_expr(fallback)).nil? && holds?(fb, path))
      in Orelse[expr:, fallback:] then holds?(expr, path) || (!(fb = fallback_expr(fallback)).nil? && holds?(fb, path))
      in IfExpr[cond:, then_expr:, else_expr:] then [cond, then_expr, else_expr].any? { |x| holds?(x, path) }
      else false
      end
    end

    # The arguments of a call that it takes ownership of: those passed to
    # sink parameters, or all of them when the parameters are not known
    # (Allocator methods take what they are given).
    def sunk(args, info)
      params = info&.[](:params)
      return args if params.nil? || params.length != args.length
      args.each_index.select { |i| params[i][1] == "sink" }.map { |i| args[i] }
    end

    # Does e read `path`, a part of it, or something it is part of?
    def mentions_path?(e, path)
      root = path.split(".").first
      return false unless mentions?(e, root)
      paths = []
      collect_paths(e, paths)
      paths.any? { |p| overlap?(p, path) }
    end

    # The longest place paths in e (v.a.b counts once, not also v and v.a).
    def collect_paths(e, out)
      p = place_path(e)
      return out << p unless p.nil?
      case e
      in MethodCall[obj:, info: { cap_method: "MultiArrayList.items" | "MultiArrayList.len" => m }] if !inout_path(obj).nil?
        # A column, or the length: s.x, s.(len), not all of s; of an
        # element, the container's (xs.x for xs[i].items(.x)), as inout
        # arguments name it. The indices are read as well.
        out << "#{inout_path(obj)}.#{m == "MultiArrayList.len" ? "(len)" : e.info[:soa_field]}"
        index_exprs(obj).each { |x| collect_paths(x, out) }
      in Unary[operand:] then collect_paths(operand, out)
      in Binary[lhs:, rhs:] then [lhs, rhs].each { |x| collect_paths(x, out) }
      in Call[args:] then args.each { |x| collect_paths(x, out) }
      in Builtin[args:] then args.each { |x| collect_paths(x, out) }
      in MethodCall[obj:, args:] then [obj, *args].each { |x| collect_paths(x, out) }
      in Field[obj:] then collect_paths(obj, out)
      in Index[obj:, index:] then [obj, index].each { |x| collect_paths(x, out) }
      in SliceExpr[obj:, lo:, hi:] then [obj, lo, hi].compact.each { |x| collect_paths(x, out) }
      in StructLit[fields:] then fields.each { |f| collect_paths(f[1], out) }
      in ArrayLit[items:] then items.each { |x| collect_paths(x, out) }
      in AddrOf[expr:] then collect_paths(expr, out)
      in Deref[expr:] then collect_paths(expr, out)
      in Try[expr:] then collect_paths(expr, out)
      in Catch[expr:, fallback:] then [expr, fallback_expr(fallback)].compact.each { |x| collect_paths(x, out) }
      in Orelse[expr:, fallback:] then [expr, fallback_expr(fallback)].compact.each { |x| collect_paths(x, out) }
      in IfExpr[cond:, then_expr:, else_expr:] then [cond, then_expr, else_expr].each { |x| collect_paths(x, out) }
      else nil
      end
      out
    end

    # The places e may change while it is computed: &x anywhere in it (an
    # inout argument of a call inside it), the receiver of an inout self
    # method, and an owned place moved into a sink parameter (the callee
    # may free it). Locals change no other way inside an expression: there
    # are no globals or closures. :block stands for a catch block, which
    # may assign anything, and :pointer for a write through a pointer
    # (&p.*), which may change whatever p points to.
    def inout_writes(e, out = [])
      case e
      in AddrOf[expr:]
        out << (inout_path(expr) || :pointer)
        inout_writes(expr, out)
      in MethodCall[obj:, args:, info:]
        out << (inout_path(obj) || :pointer) if info&.[](:self_inout)
        moved_place(obj, out) if info&.[](:self_sink)
        sink_args(info&.[](:args) || args, info).each { |x| moved_place(x, out) }
        [obj, *args].each { |x| inout_writes(x, out) }
      in Unary[operand:] then inout_writes(operand, out)
      in Binary[lhs:, rhs:] then [lhs, rhs].each { |x| inout_writes(x, out) }
      in Call[args:, info:]
        sink_args(info&.[](:args) || args, info).each { |x| moved_place(x, out) }
        args.each { |x| inout_writes(x, out) }
      in Builtin[args:] then args.each { |x| inout_writes(x, out) }
      in Field[obj:] then inout_writes(obj, out)
      in Index[obj:, index:] then [obj, index].each { |x| inout_writes(x, out) }
      in SliceExpr[obj:, lo:, hi:] then [obj, lo, hi].compact.each { |x| inout_writes(x, out) }
      in StructLit[fields:] then fields.each { |f| inout_writes(f[1], out) }
      in ArrayLit[items:] then items.each { |x| inout_writes(x, out) }
      in Deref[expr:] then inout_writes(expr, out)
      in Try[expr:] then inout_writes(expr, out)
      in Catch | Orelse
        expr = e.expr
        fallback = e.fallback
        inout_writes(expr, out)
        fallback.is_a?(Block) ? (out << :block) : (f = fallback_expr(fallback)) && inout_writes(f, out)
      in IfExpr[cond:, then_expr:, else_expr:] then [cond, then_expr, else_expr].each { |x| inout_writes(x, out) }
      else nil
      end
      out
    end
    public :inout_writes

    # The arguments passed to sink parameters, when the parameters are
    # known (unlike sunk, nothing when they are not).
    def sink_args(args, info)
      params = info&.[](:params)
      return [] if params.nil? || params.length != args.length
      args.each_index.select { |i| params[i][1] == "sink" }.map { |i| args[i] }
    end

    def moved_place(e, out)
      p = place_path(e)
      out << p unless p.nil? || !owned?(e.ty)
    end

    # f(b[0..], g(&b)): one argument borrows what another changes deep
    # inside it (a nested inout argument, or a move into a nested sink
    # parameter), so the borrow could see the buffer freed or moved by a
    # resize: f(b, eat(a, b)). (A plain value read is a copy,
    # taken in order.) Direct &x arguments are checked by the callers.
    def check_nested_writes(args)
      args.each_with_index do |w, i|
        inout_writes(w).each do |path|
          next unless path.is_a?(String)
          args.each_with_index do |o, j|
            next if i == j || o.is_a?(AddrOf) || !holds?(o, path)
            err("E117", "this borrows '#{path}', which another operand of the same call or comparison changes (a call inside it takes '#{path}' as inout or sink); compute that operand into a local first", o.line, o.col)
          end
        end
      end
    end

    def mark_root_used(e)
      root = root_name(e)
      info = root.nil? ? nil : lookup(root)
      info.used = true unless info.nil?
    end

    # Does expression e read variable `name` anywhere?
    def mentions?(e, name)
      case e
      in Var[name: n] then n == name
      in IntLit | FloatLit | BoolLit | StrLit | EnumLit | ErrorLit | TypeExpr | ComptimeExpr then false
      in Unary[operand:] then mentions?(operand, name)
      in Binary[lhs:, rhs:] then mentions?(lhs, name) || mentions?(rhs, name)
      in Call[args:] then args.any? { |a| mentions?(a, name) }
      in Builtin[args:] then args.any? { |a| mentions?(a, name) }
      in MethodCall[obj:, args:] then mentions?(obj, name) || args.any? { |a| mentions?(a, name) }
      in Field[obj:] then mentions?(obj, name)
      in Index[obj:, index:] then mentions?(obj, name) || mentions?(index, name)
      in SliceExpr[obj:, lo:, hi:] then mentions?(obj, name) || mentions?(lo, name) || (!hi.nil? && mentions?(hi, name))
      in StructLit[fields:] then fields.any? { |f| mentions?(f[1], name) }
      in ArrayLit[items:] then items.any? { |i| mentions?(i, name) }
      in AddrOf[expr:] then mentions?(expr, name)
      in Deref[expr:] then mentions?(expr, name)
      in Try[expr:] then mentions?(expr, name)
      in Catch[expr:, fallback:] then mentions?(expr, name) || (!(fb = fallback_expr(fallback)).nil? && mentions?(fb, name))
      in Orelse[expr:, fallback:] then mentions?(expr, name) || (!(fb = fallback_expr(fallback)).nil? && mentions?(fb, name))
      in IfExpr[cond:, then_expr:, else_expr:] then [cond, then_expr, else_expr].any? { |x| mentions?(x, name) }
      else false
      end
    end

    # Does expression e contain a `try`?
    # in_loop: e is inside a loop of the code being checked, where break and
    # continue stay in that loop and do not leave.
    def contains_try?(e, in_loop = false)
      case e
      in Try then true
      in Var | IntLit | FloatLit | BoolLit | StrLit | EnumLit | ErrorLit | TypeExpr | NullLit | ComptimeExpr then false
      in Unary[operand:] then contains_try?(operand, in_loop)
      in Binary[lhs:, rhs:] then contains_try?(lhs, in_loop) || contains_try?(rhs, in_loop)
      in Call[args:] then args.any? { |a| contains_try?(a, in_loop) }
      in Builtin[args:] then args.any? { |a| contains_try?(a, in_loop) }
      in MethodCall[obj:, args:] then contains_try?(obj, in_loop) || args.any? { |a| contains_try?(a, in_loop) }
      in Field[obj:] then contains_try?(obj, in_loop)
      in AddrOf[expr:] then contains_try?(expr, in_loop)
      in Deref[expr:] then contains_try?(expr, in_loop)
      in Index[obj:, index:] then contains_try?(obj, in_loop) || contains_try?(index, in_loop)
      in SliceExpr[obj:, lo:, hi:] then contains_try?(obj, in_loop) || contains_try?(lo, in_loop) || (!hi.nil? && contains_try?(hi, in_loop))
      in StructLit[fields:] then fields.any? { |f| contains_try?(f[1], in_loop) }
      in ArrayLit[items:] then items.any? { |i| contains_try?(i, in_loop) }
      in IfExpr[cond:, then_expr:, else_expr:] then [cond, then_expr, else_expr].any? { |x| contains_try?(x, in_loop) }
      in Catch | Orelse
        # A fallback that leaves: return always does; break and continue
        # only when not inside a loop of their own.
        f = e.fallback
        contains_try?(e.expr, in_loop) ||
          case f
          in Return then true
          in Break | Continue then !in_loop
          in Block then in_loop ? block_has_return?(f) : block_jumps?(f)
          else contains_try?(f, in_loop)
          end
      else false
      end
    end

    # The fallback of orelse: a value of the inner type, or a way out.
    def check_orelse_fallback(f, inner, what = "orelse", line = nil, col = nil)
      case f
      in Return | Break | Continue then check_stmt(f)
      in Block
        check_block(f)
        unless inner == "void" || block_leaves?(f)
          err("E118", "the block after #{what} gives no value, so it must leave with return, break or continue (to give a value, call a function: #{what == 'catch' ? 'catch |e| f(e)' : 'orelse f()'})", line, col)
        end
      else
        ft = check_expr(f, inner)
        expect_type(inner, ft, f) unless inner.nil?
      end
    end

    # ---- comptime values while checking --------------------------------------
    #
    # A comptime value an instance or a type needs (repeat(comptime f()),
    # [N]u8 with const N = comptime f()) is worked out on the spot: a fresh
    # checker, over a fresh load of the program, checks just that code and
    # what it calls, and runs it as comptime.rb runs any comptime code. This
    # checker's state is not touched (the code generator changes the one it
    # is given), and each value is worked out once.

    COMPTIME_NOW_DEPTH = 4

    # The literal comptime gave for target (a ComptimeExpr as written, or a
    # constant's name), or nil after an error. at: where it is needed.
    def comptime_now(target, expected, at)
      key = target.is_a?(String) ? "const #{target}" : "#{@mod.prefix}|#{expected}|#{Marshal.dump(target)}"
      return @ct_now[key] if @ct_now.key?(key)
      lit = nil
      if @reload.nil?
        err("E160", "a comptime value is worked out here while the program is checked, which needs its source; this tool has none", at.line, at.col)
      elsif @ct_depth >= COMPTIME_NOW_DEPTH
        err("E160", "comptime values needed while checking nest more than #{COMPTIME_NOW_DEPTH} deep", at.line, at.col)
      else
        fresh = TypeChecker.new(@reload.call)
        fresh.reload = @reload
        fresh.ct_depth = @ct_depth + 1
        fresh.ct_pending = target.is_a?(String) ? @ct_pending + [target] : @ct_pending
        lit, diags = fresh.comptime_value(target, @mod.prefix, expected)
        diags.each { |d| @diagnostics << d unless @diagnostics.any? { |o| o.code == d.code && o.line == d.line && o.col == d.col && o.message == d.message } }
        if lit.nil? && diags.empty?
          err("E160", "this comptime value could not be worked out: the code it runs has errors", at.line, at.col)
        end
      end
      @ct_now[key] = lit
      lit
    end

    # The value of a literal comptime gave: an Integer (or digits), true or
    # false, the text, an enum member's name; nil for any other.
    def ct_lit_value(lit)
      case lit
      in IntLit[value:] then value
      in Unary[op: "-", operand: IntLit[value:]] then value.is_a?(String) ? "-#{value}" : -value
      in BoolLit[value:] then value
      in StrLit[value:] then value
      in EnumLit[name:] then name
      else nil
      end
    end

    public

    # For comptime_now, on a fresh checker: checks target and the code it
    # calls, then runs it. [literal, diagnostics]; [nil, []] when the code
    # has errors, which the program's own checker reports too.
    def comptime_value(target, mod, expected)
      begin
        collect
        @sigs_ready = true
        e = nil
        in_module(mod) do
          if target.is_a?(String)
            c = @consts[target]
            const_type(c)
            e = c.value
          else
            e = target
            check_expr(e, expected)
          end
        end
        until @queue.empty?
          check_body(@queue.shift)
        end
      rescue NeedsConst => x
        name = base_name(x.const)
        return [nil, [Diagnostic.new("E150", "the comptime code that works out #{name} needs #{name} itself (a function it calls, or a type it uses, has [#{name}]...)", target.is_a?(String) ? @consts[target].line : target.line, target.is_a?(String) ? @consts[target].col : target.col, @modules[mod]&.file)]]
      end
      cycle = @diagnostics.select { |d| d.code == "E150" && d.message.include?("itself") }
      return [nil, cycle] unless cycle.empty?
      return [nil, []] unless @diagnostics.empty?
      return [nil, []] unless OwnershipChecker.new(self).check.empty?
      diags = Comptime.new(@program, self).evaluate
      return [nil, diags] unless diags.empty?
      [e.info[:lit], []]
    end

    private

    # ---- comptime value parameters ------------------------------------------
    #
    # `comptime n: i64` takes a value known when compiling; each value makes
    # an instance of its own (repeat(3), Vec(3)), in which the value is put
    # in place of the name as a literal (cv_subst_func), in code and in types
    # ([N]u8), so the code after the checker sees only literals. The
    # literal's info[:ct_val] keeps the value: a comptime if decides on it,
    # and it may be passed on to another comptime parameter.

    COMPARE_OPS = %w[== != < <= > >=].freeze

    # The types a comptime value parameter may have.
    def cv_param_type?(t)
      INT_TYPES.include?(t) || t == "bool" || t == "str" || @types[t]&.kind == :enum
    end

    # The value as written in an instance's or a type's name: 3, true,
    # "id", .age. Equal values show alike, so it also keys the instances.
    def cv_show(v)
      return "\"#{cv_escape(v.val)}\"" if v.type == "str"
      return ".#{v.val}" if @types[v.type]&.kind == :enum
      v.val.to_s
    end

    def cv_escape(s)
      out = +""
      s.each_char do |c|
        out << case c
               when "\\" then "\\\\"
               when "\"" then "\\\""
               when "\n" then "\\n"
               when "\t" then "\\t"
               else c.ord < 0x20 ? "\\u{#{c.ord.to_s(16)}}" : c
               end
      end
      out
    end

    # The value in a C name: 3 (m3 for -3), true, age; text that is a short
    # plain name as itself, any other as s_ and a hash of its bytes.
    def cv_mangle(v)
      return(v.val.match?(/\A[A-Za-z0-9_]{1,16}\z/) ? v.val : "s_#{cv_hash(v.val)}") if v.type == "str"
      v.val.to_s.sub("-", "m")
    end

    # FNV-1a of the bytes, as 6 hex digits: the same in every run.
    def cv_hash(s)
      h = 2_166_136_261
      s.each_byte { |b| h = ((h ^ b) * 16_777_619) & 0xffff_ffff }
      h.to_s(16).rjust(8, "0")[0, 6]
    end

    # The value as a literal of its type (an integer one gets its type when
    # nothing else gives it one).
    def cv_literal(v, line, col)
      lit = if v.type == "bool" then BoolLit.new(v.val, line, col)
            elsif v.type == "str" then StrLit.new(v.val, line, col)
            elsif INT_TYPES.include?(v.type) then int_literal(v.val, line, col)
            else EnumLit.new(v.val, line, col)
            end
      lit.info = { ct_val: v }
      lit
    end

    def cv_of(e)
      return nil if e.nil? || e.is_a?(String) || e.is_a?(Integer) || e.info.nil?
      e.info[:ct_val]
    end

    # The type of comptime value parameter p of f (in the types its type
    # parameters were given), or nil after an error.
    def value_param_type(f, p, tenv)
      t = nil
      with_env(tenv, nil, f.mod) { t = resolve_type(p.type, p.line, p.col) }
      return nil if t == "error"
      return t if cv_param_type?(t)
      in_module(f.mod) do
        err("E125", "comptime value parameter '#{p.name}' must be an integer, bool, str or enum, found #{t}; pass a type, or an enum, instead", p.line, p.col)
      end
      nil
    end

    # The value of argument e for comptime parameter `name` of type t, or
    # nil after an error.
    def cv_value(e, t, name)
      before = @diagnostics.length
      # comptime f(...), or a constant that is one, is worked out now.
      c0 = const_ref(e)
      if e.is_a?(ComptimeExpr) || (!c0.nil? && c0.value.is_a?(ComptimeExpr))
        raise NeedsConst.new(c0.name) if !c0.nil? && @ct_pending.include?(c0.name)
        target = c0.nil? ? Egg.deep_copy(e) : c0.name
        got = check_expr(e, t)
        return nil if got == "error"
        expect_type(t, got, e)
        return nil if @diagnostics.length > before
        # Its value is wanted here, not in the program: nothing to run later.
        @comptimes.reject! { |x| x.equal?(e) }
        lit = comptime_now(target, t, e)
        return nil if lit.nil?
        val = ct_lit_value(lit)
        return CompVal.new(t, val) unless val.nil?
        err("E125", "comptime parameter '#{name}' takes an integer, bool, str or enum; this comptime value is not one", e.line, e.col)
        return nil
      end
      got = check_expr(e, t)
      return nil if got == "error"
      expect_type(t, got, e)
      return nil if @diagnostics.length > before
      v = cv_of(e)
      return CompVal.new(t, v.val) unless v.nil?
      lit = e
      c = const_ref(e)
      lit = c.lit unless c.nil? || c.lit.is_a?(ComptimeExpr)
      val = if INT_TYPES.include?(t)
              int_const?(lit) ? eval_int(lit) : nil
            elsif t == "bool"
              lit.is_a?(BoolLit) ? lit.value : nil
            elsif t == "str"
              lit.is_a?(StrLit) ? lit.value : nil
            elsif lit.is_a?(EnumLit) || (lit.is_a?(Field) && lit.obj.is_a?(Var))
              lit.name
            end
      if val.nil?
        err("E125", "comptime parameter '#{name}' takes a value known when compiling: a literal, a constant, integer arithmetic on those, a comptime parameter, or `comptime f(...)`", e.line, e.col)
        return nil
      end
      CompVal.new(t, val)
    end

    # The arguments of type function f: a type for a `comptime T: type`, a
    # CompVal for a value parameter. raw: expressions (Vec(3) in code) or
    # written types (Vec(3) as a type, where a plain name may be a
    # constant). nil after an error.
    def type_fn_args(f, raw, line, col, written)
      if f.params.length != raw.length || f.params.any? { |p| p.mode != "comptime" }
        err("E104", "'#{written}' takes #{f.params.length} comptime argument(s) but #{raw.length} were given", line, col)
        return nil
      end
      tenv = {}
      out = []
      f.params.each_with_index do |p, i|
        a = raw[i]
        if p.type == "type"
          t = type_node?(a) ? resolve_type(a, line, col) : type_arg(a)
          return nil if t == "error"
          tenv[p.name] = t
          out << t
        else
          pt = value_param_type(f, p, tenv)
          return nil if pt.nil?
          # A plain name is a constant or a comptime parameter, or else a type.
          a = Var.new(a, line, col) if a.is_a?(String) && (!const_ref(Var.new(a, line, col)).nil? || !lookup(a).nil?)
          if type_node?(a)
            err("E125", "comptime parameter '#{p.name}' of '#{written}' takes a value of type #{pt}, not a type", line, col)
            return nil
          end
          v = cv_value(a, pt, p.name)
          return nil if v.nil?
          out << v
        end
      end
      out
    end

    def type_node?(a)
      a.is_a?(String) || a.is_a?(ArrayType) || a.is_a?(SliceType) || a.is_a?(ErrType) || a.is_a?(OptType) ||
        a.is_a?(GenericType) || a.is_a?(ThisType) || a.is_a?(PtrType) || a.is_a?(FnType)
    end

    # An array type's length, an Integer, or nil after an error: a literal,
    # or a constant, a comptime parameter or integer arithmetic on those.
    def array_len(len, line, col)
      return len if len.is_a?(Integer)
      v = cv_of(len)
      return v.val if !v.nil? && v.val.is_a?(Integer)
      # const N = comptime f(): worked out now ([N]u8).
      c = const_ref(len)
      if !c.nil? && c.value.is_a?(ComptimeExpr)
        raise NeedsConst.new(c.name) if @ct_pending.include?(c.name)
        lit = comptime_now(c.name, nil, len)
        return nil if lit.nil?
        n = ct_lit_value(lit)
        return n if n.is_a?(Integer)
        err("E150", "an array length is an integer; the comptime constant #{base_name(c.name)} is not one", line, col)
        return nil
      end
      # [N * 2]u8: the comptime constants in it first, then the arithmetic.
      len = fold_comptime_consts(len, line, col)
      return nil if len.nil?
      unless int_const?(len)
        check_expr(len) if len.is_a?(Var) && !const_ref(len).nil?
        err("E150", "an array length is known when compiling: a literal, a constant, a comptime parameter, or integer arithmetic on those", line, col)
        return nil
      end
      n = eval_int(len)
      return nil if n.nil?
      if n.is_a?(String)
        err("E003", "array length #{n} does not fit in i64", line, col)
        return nil
      end
      n
    end

    # e with each comptime constant in it (const N = comptime f()) replaced
    # by its value, as a new expression; nil after an error.
    def fold_comptime_consts(e, line, col)
      case e
      in Unary[op:, operand:]
        x = fold_comptime_consts(operand, line, col)
        x.nil? ? nil : Unary.new(op, x, e.line, e.col)
      in Binary[op:, lhs:, rhs:]
        l = fold_comptime_consts(lhs, line, col)
        r = l.nil? ? nil : fold_comptime_consts(rhs, line, col)
        r.nil? ? nil : Binary.new(op, l, r, e.line, e.col)
      else
        c = const_ref(e)
        return e if c.nil? || !c.value.is_a?(ComptimeExpr)
        raise NeedsConst.new(c.name) if @ct_pending.include?(c.name)
        lit = comptime_now(c.name, nil, e)
        return nil if lit.nil?
        n = ct_lit_value(lit)
        unless n.is_a?(Integer)
          err("E150", "an array length is an integer; the comptime constant #{base_name(c.name)} is not one", line, col)
          return nil
        end
        int_literal(n, e.line, e.col)
      end
    end

    # Puts comptime value v in place of `name` in f: its body, and the
    # types of its parameters and result.
    def cv_subst_func(f, name, v)
      val = [:lit, v]
      f.params.each { |p| p.type = ct_subst_type(p.type, name, val) unless p.name == name }
      f.ret = ct_subst_type(f.ret, name, val)
      ct_subst_block(f.body, name, val) unless f.body.nil?
    end

    # The same in a type function's struct: its fields' types and methods.
    def cv_subst_struct(st, name, v)
      st.members.each { |m| m.type = ct_subst_type(m.type, name, [:lit, v]) }
      st.fns.each { |m| cv_subst_func(m, name, v) }
    end

    # Puts a comptime value in place of `name` in a written type: an array
    # length ([N]u8) or a type function's argument (Vec(N)).
    def ct_subst_type(t, name, val)
      return t unless val[0] == :lit
      case t
      when ArrayType
        t.len = ct_subst(t.len, name, val) unless t.len.nil? || t.len.is_a?(Integer)
        t.elem = ct_subst_type(t.elem, name, val)
      when SliceType then t.elem = ct_subst_type(t.elem, name, val)
      when ErrType then t.inner = ct_subst_type(t.inner, name, val)
      when OptType then t.inner = ct_subst_type(t.inner, name, val)
      when PtrType then t.inner = ct_subst_type(t.inner, name, val)
      when GenericType
        (0...t.args.length).each do |i|
          a = t.args[i]
          t.args[i] = if a == name
                        @ct_hits += 1
                        cv_literal(val[1], 0, 0)
                      elsif type_node?(a)
                        ct_subst_type(a, name, val)
                      else
                        ct_subst(a, name, val)
                      end
        end
      when FnType
        (0...t.params.length).each { |i| t.params[i] = ct_subst_type(t.params[i], name, val) }
        t.ret = ct_subst_type(t.ret, name, val)
      end
      t
    end

    # A comptime if's condition on values: a comparison with a comptime
    # value on one side (N > 4, name == "id", f == .age), or one that is a
    # bool (flag); nil for anything else.
    def cv_cond(e)
      case e
      in BoolLit[value:] then cv_of(e).nil? ? nil : value
      in Binary[op:, lhs:, rhs:]
        return nil unless COMPARE_OPS.include?(op) && (!cv_of(lhs).nil? || !cv_of(rhs).nil?)
        l = cv_scalar(lhs)
        r = cv_scalar(rhs)
        return nil if l.nil? || r.nil? || l[0] != r[0]
        if l[0] == :int
          c = int_cmp(l[1], r[1])
          case op
          when "==" then c.zero?
          when "!=" then !c.zero?
          when "<" then c.negative?
          when "<=" then c <= 0
          when ">" then c.positive?
          else c >= 0
          end
        else
          return nil unless op == "==" || op == "!="
          (l[1] == r[1]) == (op == "==")
        end
      else nil
      end
    end

    # [kind, value] of an operand known when compiling, or nil.
    def cv_scalar(e)
      v = cv_of(e)
      unless v.nil?
        return [:int, v.val] if INT_TYPES.include?(v.type)
        return [:bool, v.val] if v.type == "bool"
        return [:str, v.val] if v.type == "str"
        return [:enum, v.val]
      end
      c = const_ref(e)
      e = c.lit unless c.nil? || c.lit.nil?
      return [:int, eval_int(e)] if int_const?(e)
      case e
      in BoolLit[value:] then [:bool, value]
      in StrLit[value:] then [:str, value]
      in EnumLit[name:] then [:enum, name]
      else nil
      end
    end

    # ---- reflection: @typeInfo(T), inline for, @field ----------------------
    #
    # @typeInfo(T) is a union known only when compiling (a CtVal). Before a
    # statement is checked, ct_prepare reduces what it can: f.name to a
    # StrLit, f.type to a TypeExpr, @field(v, "x") to v.x. A const holding
    # such a value, an `inline for` over a list of them and a switch on one
    # are replaced by `if (true) { ... }` blocks with the value put in place
    # of the name, so the code after the checker sees only ordinary nodes.

    # The members of @typeInfo(T), and what each one's payload has.
    CT_TAGS = { "int" => %w[bits signed], "float" => %w[bits], "bool" => [], "str" => [], "void" => [],
                "noreturn" => [], "anyerror" => [], "array" => %w[len child], "slice" => %w[child],
                "optional" => %w[child], "pointer" => %w[child], "error_union" => %w[payload],
                "buf" => %w[child], "struct" => %w[fields], "enum" => %w[fields], "union" => %w[fields],
                "fn" => [], "opaque" => [] }.freeze

    # The member of @typeInfo(T) for the type t. A distinct type is its
    # base type's; built-in types other than those listed are opaque, as
    # they have no declarations (@hasDecl).
    def ct_tag(t)
      t = under(t)
      return "int" if INT_TYPES.include?(t)
      return "float" if FLOAT_TYPES.include?(t)
      return t if %w[bool str void noreturn anyerror].include?(t)
      info = @types[t]
      return "opaque" if info.nil?
      case info.kind
      when :array then "array"
      when :slice then "slice"
      when :opt then "optional"
      when :ptr then "pointer"
      when :err then "error_union"
      when :buf then "buf"
      when :fn, :closure then "fn"
      when :struct, :union, :enum then @decls.key?(t) || info.fn_line ? info.kind.to_s : "opaque"
      else "opaque"
      end
    end

    # [[name, type or nil], ...]: the fields of a struct, the members of a
    # union (void when it has no payload), the values of an enum (no type).
    def ct_fields(t)
      info = @types[t]
      return info.members.map { |m| [m, nil] } if info.kind == :enum
      info.fields.map { |f| [f[0], f[1] || "void"] }
    end

    # v.name for a value known when compiling: a CtVal, a literal, a
    # TypeExpr, or nil after reporting why not.
    def ct_member(v, name, line, col)
      case v[0]
      when :payload
        t = v[1]
        tag = ct_tag(t)
        unless CT_TAGS[tag].include?(name)
          err("E122", "the .#{tag} member of @typeInfo(#{t}) has no '#{name}'#{CT_TAGS[tag].empty? ? '' : " (it has #{CT_TAGS[tag].join(', ')})"}", line, col)
          return nil
        end
        info = @types[under(t)]
        case name
        when "bits" then cv_literal(CompVal.new("i64", tag == "int" ? int_bits(t) : under(t)[1..].to_i), line, col)
        when "signed" then cv_literal(CompVal.new("bool", signed?(under(t))), line, col)
        when "len" then cv_literal(CompVal.new("i64", info.len), line, col)
        when "child" then ct_type_expr(info.elem || info.inner, line, col)
        when "payload" then ct_type_expr(info.inner, line, col)
        else CtVal.new([:fields, t], line, col)
        end
      when :field
        fname, ftype = ct_fields(v[1])[v[2]]
        case name
        when "name" then cv_literal(CompVal.new("str", fname), line, col)
        when "type"
          return ct_type_expr(ftype, line, col) unless ftype.nil?
          err("E122", "an enum value has a name and no type", line, col)
          nil
        else
          err("E122", "a field from @typeInfo has 'name' and 'type', not '#{name}'", line, col)
          nil
        end
      when :info
        err("E122", "@typeInfo(#{v[1]}) is a union: switch on it to read its .#{ct_tag(v[1])} member", line, col)
        nil
      when :fields
        err("E122", "a list of fields has no '#{name}': walk it with inline for, or take @len of it", line, col)
        nil
      else nil
      end
    end

    def ct_type_expr(t, line, col)
      e = TypeExpr.new(t, line, col)
      e.info = { type: t, canon: true }
      e
    end

    # Reduces what is known when compiling in expression e (not in blocks
    # inside it, which are reduced when they are checked); returns e or
    # what replaces it.
    def ct_lower(e)
      case e
      in nil then nil
      in Builtin[name: "typeInfo", args: [a]]
        e.args[0] = ct_lower(a)
        t = comptime_type(e.args[0])
        t.nil? ? e : CtVal.new([:info, t], e.line, e.col)
      in Builtin[name: "field", args: [obj, n]]
        e.args[0] = ct_lower(obj)
        e.args[1] = ct_lower(n)
        return e unless e.args[1].is_a?(StrLit)
        Field.new(e.args[0], e.args[1].value, e.line, e.col)
      in Builtin[name: "len", args: [a]]
        e.args[0] = ct_lower(a)
        return cv_literal(CompVal.new("i64", ct_fields(e.args[0].val[1]).length), e.line, e.col) if e.args[0].is_a?(CtVal) && e.args[0].val[0] == :fields
        e
      in Builtin[args:]
        (0...args.length).each { |i| args[i] = ct_lower(args[i]) }
        e
      in Field[obj:, name:, line:, col:]
        e.obj = ct_lower(obj)
        return e unless e.obj.is_a?(CtVal)
        r = ct_member(e.obj.val, name, line, col)
        r.nil? ? CtVal.new([:error], line, col) : r
      in Unary[operand:]
        e.operand = ct_lower(operand)
        e
      in Binary[lhs:, rhs:]
        e.lhs = ct_lower(lhs)
        e.rhs = ct_lower(rhs)
        e
      in Call[args:]
        (0...args.length).each { |i| args[i] = ct_lower(args[i]) }
        e
      in MethodCall[obj:, args:]
        e.obj = ct_lower(obj)
        (0...args.length).each { |i| args[i] = ct_lower(args[i]) }
        e
      in Index[obj:, index:]
        e.obj = ct_lower(obj)
        e.index = ct_lower(index)
        e
      in SliceExpr[obj:, lo:, hi:]
        e.obj = ct_lower(obj)
        e.lo = ct_lower(lo)
        e.hi = ct_lower(hi)
        e
      in StructLit[fields:]
        fields.each { |f| f[1] = ct_lower(f[1]) }
        e
      in ArrayLit[items:]
        (0...items.length).each { |i| items[i] = ct_lower(items[i]) }
        e
      in AddrOf[expr:]
        e.expr = ct_lower(expr)
        e
      in Deref[expr:]
        e.expr = ct_lower(expr)
        e
      in Try[expr:]
        e.expr = ct_lower(expr)
        e
      in Catch[expr:, fallback:]
        e.expr = ct_lower(expr)
        e.fallback = ct_lower_fallback(fallback)
        e
      in Orelse[expr:, fallback:]
        e.expr = ct_lower(expr)
        e.fallback = ct_lower_fallback(fallback)
        e
      in IfExpr[cond:, then_expr:, else_expr:]
        e.cond = ct_lower(cond)
        e.then_expr = ct_lower(then_expr)
        e.else_expr = ct_lower(else_expr)
        e
      else e
      end
    end

    def ct_lower_fallback(f)
      case f
      in Block | Break | Continue then f
      in Return[value:]
        f.value = ct_lower(value)
        f
      else ct_lower(f)
      end
    end

    # ct_lower on the expressions of a statement (not its blocks).
    def ct_lower_stmt(stmt)
      case stmt
      in VarDecl[value:] then stmt.value = ct_lower(value)
      in Assign[value:, target:]
        stmt.value = ct_lower(value)
        stmt.target = ct_lower(target)
      in If[cond:, else_body:]
        stmt.cond = ct_lower(cond)
        ct_lower_stmt(else_body) if else_body.is_a?(If)
      in While[cond:] then stmt.cond = ct_lower(cond)
      in For[iter:] then stmt.iter = ct_lower(iter)
      in Switch[subject:, arms:]
        stmt.subject = ct_lower(subject)
        arms.each { |a| a.values&.each { |v| (0...v.length).each { |i| v[i] = ct_lower(v[i]) } } }
      in Select[arms:]
        arms.each do |a|
          a.chan = ct_lower(a.chan)
          a.call = ct_lower(a.call)
          a.value = ct_lower(a.value)
        end
      in Return[value:] then stmt.value = ct_lower(value)
      in ExprStmt[expr:] then stmt.expr = ct_lower(expr)
      in Defer[expr:] then stmt.expr = ct_lower(expr)
      else nil
      end
    end

    def ct_noop(line, col)
      If.new(BoolLit.new(true, line, col), Block.new([]), nil, line, col)
    end

    # Before stmts[i] is checked: reduce it, and replace a const holding a
    # value known only when compiling, an inline for and a switch on
    # @typeInfo(T) with what they stand for.
    def ct_prepare(stmts, i)
      stmt = stmts[i]
      ct_lower_stmt(stmt)
      case stmt
      in VarDecl[name:, mutable:, value: CtVal => v, line:, col:]
        return if v.val[0] == :error
        if mutable
          err("E161", "'#{name}' holds a value known only when compiling (#{ct_what(v.val)}); declare it with const", line, col)
          stmts[i] = ct_noop(line, col)
          return
        end
        @ct_hits = 0
        ((i + 1)...stmts.length).each { |j| ct_subst_stmt(stmts[j], name, v.val) }
        err("E110", "local variable '#{name}' is never used", line, col) if @ct_hits.zero? && name != "_"
        stmts[i] = ct_noop(line, col)
      in For[iter:, var:, index_var:, body:, line:, col:, inline: true]
        unless iter.is_a?(CtVal) && iter.val[0] == :fields
          unless iter.is_a?(CtVal) && iter.val[0] == :error
            check_expr(iter) unless iter.is_a?(CtVal)
            err("E161", "inline for walks a list known when compiling, such as info.fields of @typeInfo(T)#{iter.is_a?(CtVal) ? ", not #{ct_what(iter.val)}" : ''}", iter.line, iter.col)
          end
          stmts[i] = ct_noop(line, col)
          return
        end
        jump = ct_jump(body)
        unless jump.nil?
          err("E161", "#{jump.is_a?(Break) ? 'break' : 'continue'} cannot leave an inline for, which is unrolled when compiling", jump.line, jump.col)
          stmts[i] = ct_noop(line, col)
          return
        end
        t = iter.val[1]
        copies = (0...ct_fields(t).length).map do |k|
          copy = Egg.deep_copy(body)
          @ct_hits = 0
          ct_subst_block(copy, var, [:field, t, k]) unless var == "_"
          ct_subst_block(copy, index_var, [:lit, CompVal.new("i64", k)]) unless index_var.nil? || index_var == "_"
          If.new(BoolLit.new(true, line, col), copy, nil, line, col)
        end
        stmts[i] = If.new(BoolLit.new(true, line, col), Block.new(copies), nil, line, col)
      in Switch[subject: CtVal => v, arms:, line:, col:]
        stmts[i] = ct_noop(line, col)
        return if v.val[0] == :error
        unless v.val[0] == :info
          err("E161", "a switch on a value known only when compiling takes @typeInfo(T), found #{ct_what(v.val)}", v.line, v.col)
          return
        end
        tag = ct_tag(v.val[1])
        chosen = nil
        arms.each do |a|
          next if a.names.nil?
          bad = a.names.find { |n| !CT_TAGS.key?(n) }
          err("E122", "@typeInfo has no member .#{bad} (it has #{CT_TAGS.keys.map { |k| ".#{k}" }.join(', ')})", a.line, a.col) unless bad.nil?
          chosen ||= a if a.names.include?(tag)
        end
        chosen ||= arms.find { |a| a.names.nil? }
        arms.each { |a| @ct_arms[[@mod.prefix || "", a.line]] ||= !chosen.nil? && a.line == chosen.line && a.col == chosen.col }
        if chosen.nil?
          err("E127", "this switch on @typeInfo(#{v.val[1]}) has no arm for .#{tag}; add one, or else", line, col)
          return
        end
        unless chosen.capture.nil? || chosen.capture == "_"
          if CT_TAGS[tag].empty?
            err("E127", "the .#{tag} member of @typeInfo has no payload to capture", chosen.line, chosen.col)
          else
            ct_subst_block(chosen.body, chosen.capture, [:payload, v.val[1]])
          end
        end
        # The chosen arm's code is on its own line, as an arm of a switch is.
        arm = If.new(BoolLit.new(true, chosen.line, chosen.col), chosen.body, nil, chosen.line, chosen.col)
        stmts[i] = If.new(BoolLit.new(true, line, col), Block.new([arm]), nil, line, col)
      else nil
      end
    end

    def ct_what(val)
      case val[0]
      when :info then "@typeInfo(#{val[1]})"
      when :payload then "a member of @typeInfo(#{val[1]})"
      when :fields then "the fields of #{val[1]}"
      else "a field of #{val[1]}"
      end
    end

    # A break or continue that would leave the block's loop (not one of a
    # loop inside it), or nil.
    def ct_jump(block)
      block.stmts.each do |s|
        j = case s
            in Break | Continue then s
            in If[then_body:, else_body:]
              ct_jump(then_body) || (else_body.is_a?(Block) ? ct_jump(else_body) : else_body.is_a?(If) ? ct_jump(Block.new([else_body])) : nil)
            in Switch[arms:] then ct_jump_arms(arms)
            in Select[arms:] then ct_jump_arms(arms)
            else nil
            end
        return j unless j.nil?
      end
      nil
    end

    def ct_jump_arms(arms)
      arms.each do |a|
        j = ct_jump(a.body)
        return j unless j.nil?
      end
      nil
    end

    # Puts the value val in place of the variable `name` everywhere in the
    # code (val: a CtVal's, or [:int, n] for an index).
    def ct_subst_block(block, name, val)
      block.stmts.each { |s| ct_subst_stmt(s, name, val) }
    end

    def ct_subst_stmt(stmt, name, val)
      case stmt
      in VarDecl[value:, type:]
        stmt.type = ct_subst_type(type, name, val)
        stmt.value = ct_subst(value, name, val)
      in Assign[value:, target:]
        stmt.value = ct_subst(value, name, val)
        stmt.target = ct_subst(target, name, val)
      in If[cond:, then_body:, else_body:]
        stmt.cond = ct_subst(cond, name, val)
        ct_subst_block(then_body, name, val)
        case else_body
        in Block then ct_subst_block(else_body, name, val)
        in If then ct_subst_stmt(else_body, name, val)
        else nil
        end
      in While[cond:, body:]
        stmt.cond = ct_subst(cond, name, val)
        ct_subst_block(body, name, val)
      in For[iter:, body:]
        stmt.iter = ct_subst(iter, name, val)
        ct_subst_block(body, name, val)
      in Switch[subject:, arms:]
        stmt.subject = ct_subst(subject, name, val)
        arms.each do |a|
          a.values&.each { |v| (0...v.length).each { |i| v[i] = ct_subst(v[i], name, val) } }
          ct_subst_block(a.body, name, val)
        end
      in Select[arms:]
        arms.each do |a|
          a.chan = ct_subst(a.chan, name, val)
          a.call = ct_subst(a.call, name, val)
          a.value = ct_subst(a.value, name, val)
          ct_subst_block(a.body, name, val)
        end
      in Return[value:] then stmt.value = ct_subst(value, name, val)
      in ExprStmt[expr:] then stmt.expr = ct_subst(expr, name, val)
      in Defer[expr:] then stmt.expr = ct_subst(expr, name, val)
      else nil
      end
    end

    def ct_subst(e, name, val)
      case e
      in nil then nil
      in Var[name: n, line:, col:]
        return e unless n == name
        @ct_hits += 1
        val[0] == :lit ? cv_literal(val[1], line, col) : CtVal.new(val, line, col)
      in Unary[operand:]
        e.operand = ct_subst(operand, name, val)
        e
      in Binary[lhs:, rhs:]
        e.lhs = ct_subst(lhs, name, val)
        e.rhs = ct_subst(rhs, name, val)
        e
      in Call | Builtin
        (0...e.args.length).each { |i| e.args[i] = ct_subst(e.args[i], name, val) }
        e
      in MethodCall[obj:, args:]
        e.obj = ct_subst(obj, name, val)
        (0...args.length).each { |i| args[i] = ct_subst(args[i], name, val) }
        e
      in Field[obj:]
        e.obj = ct_subst(obj, name, val)
        e
      in Index[obj:, index:]
        e.obj = ct_subst(obj, name, val)
        e.index = ct_subst(index, name, val)
        e
      in SliceExpr[obj:, lo:, hi:]
        e.obj = ct_subst(obj, name, val)
        e.lo = ct_subst(lo, name, val)
        e.hi = ct_subst(hi, name, val)
        e
      in StructLit[fields:, type:]
        e.type = ct_subst_type(type, name, val)
        fields.each { |f| f[1] = ct_subst(f[1], name, val) }
        e
      in ArrayLit[items:, type:]
        e.type = ct_subst_type(type, name, val)
        (0...items.length).each { |i| items[i] = ct_subst(items[i], name, val) }
        e
      in TypeExpr[type:]
        e.type = ct_subst_type(type, name, val)
        e
      in AddrOf | Deref | Try | ComptimeExpr
        e.expr = ct_subst(e.expr, name, val)
        e
      in Catch | Orelse
        e.expr = ct_subst(e.expr, name, val)
        fallback = e.fallback
        e.fallback = case fallback
                     in Block
                       ct_subst_block(fallback, name, val)
                       fallback
                     in Return[value:]
                       fallback.value = ct_subst(value, name, val)
                       fallback
                     in Break | Continue then fallback
                     else ct_subst(fallback, name, val)
                     end
        e
      in IfExpr[cond:, then_expr:, else_expr:]
        e.cond = ct_subst(cond, name, val)
        e.then_expr = ct_subst(then_expr, name, val)
        e.else_expr = ct_subst(else_expr, name, val)
        e
      in FnLit[body:]
        e.params.each { |p| p.type = ct_subst_type(p.type, name, val) }
        e.ret = ct_subst_type(e.ret, name, val)
        ct_subst_block(body, name, val)
        e
      else e
      end
    end

    # `if (K == str) {...} else if (...) {...} else {...}` whose conditions
    # compare types is decided at compile time: the If becomes
    # `if (true) { chosen branch }` (an empty block when none is chosen),
    # so the other branches are never checked, which lets one generic
    # function do different things per type. Instances are copies, so
    # rewriting the AST is safe. Returns whether it folded.
    def fold_comptime_if(stmt)
      return false if comptime_cond(stmt.cond).nil?
      chosen = nil
      s = stmt
      while true
        c = comptime_cond(s.cond)
        if c.nil?
          # A runtime condition after comptime ones: keep it as it is.
          chosen = Block.new([s])
          break
        elsif c
          chosen = s.then_body
          break
        end
        case s.else_body
        in nil then break
        in Block
          chosen = s.else_body
          break
        in If then s = s.else_body
        end
      end
      stmt.cond = BoolLit.new(true, stmt.cond.line, stmt.cond.col)
      stmt.then_body = chosen || Block.new([])
      stmt.else_body = nil
      true
    end

    # true/false for a condition made of type comparisons (K == str,
    # K != i64, joined by and / or / !), nil for anything else.
    def comptime_cond(e)
      v = cv_cond(e)
      return v unless v.nil?
      case e
      # @typeInfo(T) == .struct: which member the union is.
      in Binary[op: ("==" | "!=") => op, lhs: CtVal[val: [:info, t]], rhs: EnumLit[name:]]
        return nil unless CT_TAGS.key?(name)
        op == "==" ? ct_tag(t) == name : ct_tag(t) != name
      in Binary[op: ("==" | "!=") => op, lhs:, rhs:]
        l = comptime_type(lhs)
        r = l.nil? ? nil : comptime_type(rhs)
        return nil if r.nil?
        op == "==" ? l == r : l != r
      in Binary[op: ("and" | "or") => op, lhs:, rhs:]
        l = comptime_cond(lhs)
        r = l.nil? ? nil : comptime_cond(rhs)
        return nil if r.nil?
        op == "and" ? (l && r) : (l || r)
      in Unary[op: "!", operand:]
        c = comptime_cond(operand)
        c.nil? ? nil : !c
      in Builtin[name: ("hasDecl" | "hasField") => name, args: [t, StrLit[value:]]]
        t = comptime_type(t)
        t.nil? ? nil : has_member?(name, t, value)
      else nil
      end
    end

    # @hasDecl(T, "m"): T is a struct or union declared in a program (or
    # made by a type function) with a method m. @hasField(T, "f"): such a
    # type with the field f (a union's member, an enum's value). Built-in
    # types have neither, so generic code cannot come to rely on how the
    # compiler provides theirs.
    def has_member?(name, t, member)
      info = @types[t]
      return false if info.nil? || !(@decls.key?(t) || info.fn_line)
      return @sigs.key?(method_key(t, member)) if name == "hasDecl"
      info.kind == :enum ? info.members.include?(member) : info.fields.any? { |f, _| f == member }
    end

    # The type an expression names (K, str, i64, Point, m.Point), or nil
    # when it is not a type; reports nothing.
    def comptime_type(e)
      # Buf(T) names a buffer type when T does (K == Buf(u8)); so do the
      # other built-in type constructors, with one or two types.
      arity = { "Buf" => 1, "MultiArrayList" => 1, "Shared" => 1, "ConcurrentMap" => 2, "MapEntry" => 2 }
      # A type function's instance names a type too (T == Pair(i64)), in
      # another module as well (T == m.Pair(i64)).
      # Errors in an instance are kept: it is made only once.
      if e.is_a?(MethodCall) && !module_ref(e.obj).nil? && @type_fns.key?(qualify("#{e.obj.name}.#{e.name}"))
        written = "#{e.obj.name}.#{e.name}"
        types = type_fn_args(@type_fns[qualify(written)], e.args, e.line, e.col, written)
        return nil if types.nil?
        t = instantiate_type_fn(qualify(written), types, e.line, e.col, written)
        return t == "error" ? nil : t
      end
      if e.is_a?(Call) && arity[e.name].nil? && @type_fns.key?(qualify(e.name))
        types = type_fn_args(@type_fns[qualify(e.name)], e.args, e.line, e.col, e.name)
        return nil if types.nil?
        t = instantiate_type_fn(qualify(e.name), types, e.line, e.col, e.name)
        return t == "error" ? nil : t
      end
      if e.is_a?(Call) && arity[e.name] == e.args.length
        types = e.args.map { |a| comptime_type(a) }
        return nil if types.include?(nil)
        before = @diagnostics.length
        t = case e.name
            when "Buf" then buf_type(types, e.line, e.col)
            when "MultiArrayList" then soa_type(types, e.line, e.col)
            when "Shared" then shared_type(types, e.line, e.col)
            when "ConcurrentMap" then cmap_type(types, e.line, e.col)
            else map_entry_of(types, e.line, e.col)
            end
        if @diagnostics.length > before || t == "error"
          @diagnostics.slice!(before..)
          return nil
        end
        return t
      end
      # ?T, *T, []T written in place (V == ?i64) resolve like a name.
      name = case e
             in TypeExpr[type:, info:]
               return type if !info.nil? && info[:canon]
               type
             in Var[name:] then name
             in Field[obj: Var[name: m], name:] then "#{m}.#{name}"
             else return nil
             end
      if name.is_a?(String)
        return @tenv[name] if @tenv.key?(name)
        return nil if lookup(name) # a variable
      end
      before = @diagnostics.length
      t = resolve_type(name, e.line, e.col)
      if @diagnostics.length > before || t == "error"
        @diagnostics.slice!(before..)
        return nil
      end
      t
    end

    def fallback_jump?(f)
      f.is_a?(Return) || f.is_a?(Break) || f.is_a?(Continue)
    end

    # Does every path through the block leave it by return, break or
    # continue?
    def block_leaves?(block)
      block.stmts.any? { |s| stmt_leaves?(s) }
    end

    def stmt_leaves?(stmt)
      case stmt
      in Return | Break | Continue then true
      in ExprStmt[expr: Builtin[name: "compileError"]] then true
      in ExprStmt[expr:] if expr.ty == "noreturn" then true
      in If[cond: BoolLit[value: true], then_body:, else_body: nil] then block_leaves?(then_body)
      in Switch[arms:] then arms.all? { |a| block_leaves?(a.body) }
      in Select[arms:] then arms.all? { |a| block_leaves?(a.body) }
      in If[then_body:, else_body:]
        case else_body
        in nil then false
        in Block then block_leaves?(then_body) && block_leaves?(else_body)
        in If then block_leaves?(then_body) && stmt_leaves?(else_body)
        end
      else false
      end
    end

    # Can this block leave the code around it (return, break, continue or
    # try anywhere in it)? Not allowed in a defer.
    def block_jumps?(block)
      block.stmts.any? do |s|
        case s
        in Return | Break | Continue then true
        in If[cond:, then_body:, else_body:]
          contains_try?(cond) || block_jumps?(then_body) || (!else_body.nil? && block_jumps?(else_body.is_a?(Block) ? else_body : Block.new([else_body])))
        in While[cond:, body:] then contains_try?(cond) || block_has_return?(body)
        in For[iter:, body:] then contains_try?(iter) || block_has_return?(body)
        in Switch[subject:, arms:] then contains_try?(subject) || arms.any? { |a| block_jumps?(a.body) }
        in Select[arms:] then arms.any? { |a| block_jumps?(a.body) }
        in VarDecl[value:] then contains_try?(value)
        in Assign[value:] then contains_try?(value)
        in ExprStmt[expr:] then contains_try?(expr)
        else false
        end
      end
    end

    # Inside a loop's own body break and continue stay inside it.
    def block_has_return?(block)
      block.stmts.any? do |s|
        case s
        in Return then true
        in If[cond:, then_body:, else_body:]
          contains_try?(cond, true) || block_has_return?(then_body) || (!else_body.nil? && block_has_return?(else_body.is_a?(Block) ? else_body : Block.new([else_body])))
        in While[cond:, body:] then contains_try?(cond, true) || block_has_return?(body)
        in For[iter:, body:] then contains_try?(iter, true) || block_has_return?(body)
        in Switch[subject:, arms:] then contains_try?(subject, true) || arms.any? { |a| block_has_return?(a.body) }
        in Select[arms:] then arms.any? { |a| block_has_return?(a.body) }
        in VarDecl[value:] then contains_try?(value, true)
        in Assign[value:] then contains_try?(value, true)
        in ExprStmt[expr:] then contains_try?(expr, true)
        else false
        end
      end
    end

    # The expression in an orelse fallback (a return's value), or nil. A
    # block in a value context always leaves, so the call it is in never
    # runs after it.
    def fallback_expr(f)
      case f
      in Return[value:] then value
      in Break | Continue | Block then nil
      else f
      end
    end

    def check_struct_lit(e, type, fields, line, col)
      t = resolve_type(type, line, col)
      return check_all_error(fields.map { |f| f[1] }) if t == "error"
      info = @types[t]
      if info.kind == :union
        if fields.length != 1
          err("E123", "a #{t} value sets exactly one member, found #{fields.length}", line, col)
          return check_all_error(fields.map { |f| f[1] })
        end
        fname, value, fl, fc = fields[0]
        idx = info.fields.index { |n, _| n == fname }
        if idx.nil?
          err("E123", "#{t} has no member '#{fname}'", fl, fc)
          check_expr(value)
          return t
        end
        payload = info.fields[idx][1]
        if payload == "void"
          err("E123", "'#{fname}' has no payload; write .#{fname} or #{t}.#{fname}", fl, fc)
          check_expr(value)
          return t
        end
        vt = check_expr(value, payload)
        expect_type(payload, vt, value)
        e.info[:union_tag] = idx
        e.info[:member] = fname
        return t
      end
      if info.kind != :struct
        err("E123", "#{t} is not a struct", line, col)
        return check_all_error(fields.map { |f| f[1] })
      end
      if info.resource && !own_type?(t)
        err("E142", "#{t} is an owned struct, so only its own file can build one; get one from its API", line, col)
      end
      seen = {}
      fields.each do |fname, value, fl, fc|
        decl = info.fields.find { |n, _| n == fname }
        if decl.nil?
          err("E123", "#{t} has no field '#{fname}'", fl, fc)
          check_expr(value)
          next
        end
        if seen[fname]
          err("E123", "field '#{fname}' is given twice", fl, fc)
        end
        seen[fname] = true
        vt = check_expr(value, decl[1])
        expect_type(decl[1], vt, value)
      end
      missing = info.fields.map(&:first).reject { |n| seen[n] }
      unless missing.empty?
        err("E123", "#{t} literal is missing #{missing.map { |m| "'#{m}'" }.join(', ')}", line, col)
      end
      t
    end

    def check_array_lit(type, items, _expected, line, col)
      slices_ok = @slice_array_ok
      @slice_array_ok = false
      elem = resolve_type(type.elem, line, col)
      return check_all_error(items) if elem == "error"
      return check_slice_array_lit(type, elem, items, line, col) if slices_ok && elem.start_with?("[]")
      return check_all_error(items) if value_type_error_if(elem, line, col)
      return check_all_error(items) if resource_elem_error(elem, "an array element", line, col)
      # An owned element is moved in, as into a struct literal; an owned
      # !T or ?T must be unwrapped first, as in an array type.
      if owned_err?(elem)
        owned_place_error(elem, "an array element", line, col)
        return check_all_error(items)
      end
      len = type.len.nil? ? items.length : array_len(type.len, line, col)
      return check_all_error(items) if len.nil?
      if len < 1
        err("E124", "an array needs at least one element", line, col)
        return "error"
      end
      if items.length != len
        err("E124", "[#{len}]#{elem} literal needs #{len} element(s), found #{items.length}", line, col)
      end
      items.each do |i|
        it = check_expr(i, elem)
        expect_type(elem, it, i)
      end
      canon = "[#{len}]#{elem}"
      info = register(canon, :array, line, col)
      info.elem = elem
      info.len = len
      canon
    end

    # An array literal of slices, sliced where it is made: each element is
    # checked as a slice argument.
    def check_slice_array_lit(type, elem, items, line, col)
      len = type.len.nil? ? items.length : array_len(type.len, line, col)
      return check_all_error(items) if len.nil?
      if len < 1
        err("E124", "an array needs at least one element", line, col)
        return "error"
      end
      if items.length != len
        err("E124", "[#{len}]#{elem} literal needs #{len} element(s), found #{items.length}", line, col)
      end
      items.each do |i|
        it = slice_expr?(i) ? check_slice_arg(i, elem) : check_expr(i, elem)
        expect_type(elem, it, i)
      end
      canon = "[#{len}]#{elem}"
      info = register(canon, :array, line, col)
      info.elem = elem
      info.len = len
      canon
    end

    def value_type_error_if(t, line, col)
      return false if storable?(t)
      value_type_error(t, "an array element", line, col)
      true
    end

    # ---- comptime -----------------------------------------------------

    # comptime e: e is checked as the body of a function of no parameters,
    # in the scope of the top level only (no locals, which have no value
    # yet), and that function is run when compiling (comptime.rb). Its
    # type is e's, unwrapped once if e is a !T (an error is a compile
    # error), and must be a value that can be written as a literal.
    def check_comptime(e, expected)
      if contains_try?(e.expr)
        # Its function would return from inside e: there is nothing to
        # return to, and comptime already turns an error into a compile
        # error.
        err("E118", "comptime gives the value of a !T itself, and an error is a compile error: write `comptime f()`, not `comptime (try f())` (nor a catch or orelse that returns)", e.line, e.col)
        return "error"
      end
      # Before e is checked: a constant e reads, evaluated then, sets it too.
      static = @static_const.equal?(e)
      @comptime_count = (@comptime_count || 0) + 1
      name = "comptime##{@comptime_count}"
      func = Func.new(name, [], nil, Block.new([]), e.line, e.col, nil, @mod.prefix)
      sig = new_sig(name, func, "egg_comptime_#{@comptime_count}", @tenv, @this, nil)
      sig.params = []
      # Its result type is known once e is checked; until then it returns
      # nothing, so that what asks (an errdefer in a catch block) has an
      # answer.
      sig.ret = "void"
      saved = [@current, @scopes, @loop_depth]
      @current = sig
      @scopes = [{}]
      @loop_depth = 0
      @in_comptime += 1
      begin
        inner = expected.nil? || expected == "error" ? nil : expected
        t = check_expr(e.expr, inner)
      ensure
        @in_comptime -= 1
        @current, @scopes, @loop_depth = saved
      end
      return "error" if t == "error"
      sig.ret = t
      func.body = Block.new([Return.new(e.expr, e.line, e.col)])
      @concrete << sig
      result = t.start_with?("!") ? @types[t].inner : t
      unless comptime_value?(result, true)
        err("E159", "a comptime value is a number, bool, str, enum, Buf, or a struct, union, array or optional of those (not #{result}): it must be written into the program as it is", e.line, e.col)
        return "error"
      end
      if !static && owned?(result)
        err("E159", "a comptime #{result} owns memory, so it can only be a top-level constant (const X = comptime f(...)): the program reads it as static data", e.line, e.col)
        return "error"
      end
      e.info[:sig] = sig
      @comptimes << e
      result
    end

    # Whether values of t can be written into the program: no slices but
    # str, pointers, functions or capabilities. owning: also buffers and
    # owned structs (a static constant's data), but none of the built-in
    # owned kinds that hold a handle (a channel's end, Shared, Atomic, a
    # ConcurrentMap, a file or socket) nor a MultiArrayList.
    def comptime_value?(t, owning = false, seen = {})
      return true if t == "void" && seen.any?
      # A type in itself (a tree: Node { kids: Buf(Node) }) is judged
      # where it was first met; the cycle goes through a buffer.
      return true if seen[t]
      info = @types[t]
      return false if info.nil?
      inner = seen.merge(t => true)
      case info.kind
      when :distinct then comptime_value?(under(t), owning, inner)
      when :prim then num?(t) || t == "bool" || t == "str"
      when :enum then true
      when :array then comptime_value?(info.elem, owning, inner)
      # An owned optional is unwrapped where it is made (E133).
      when :opt then !owned?(info.inner) && comptime_value?(info.inner, owning, inner)
      when :buf then owning && comptime_value?(info.elem, owning, inner)
      when :struct, :union
        return false if info.ext || chan_end?(t) || self_ending?(t) || FILE_TYPES.key?(t) || CAP_METHODS.key?(t)
        return false if info.resource && !owning
        (info.fields || []).all? { |_, ft, _| comptime_value?(ft, owning, inner) }
      else false
      end
    end

    # ---- builtins -----------------------------------------------------

    def check_builtin(e, name, args, expected, line, col)
      if name == "print"
        err("E112", "@print was removed: printing needs the io capability; write `uses io`, take `io: Io` in main and call io.print(x)", line, col)
        return check_all_error(args)
      end
      if name == "import"
        err("E129", "@import is only allowed as a top-level `const name = @import(\"file.egg\")`", line, col)
        return check_all_error(args)
      end
      unless BUILTINS.include?(name) && (!STD_BUILTINS.include?(name) || @mod.root == STD_ROOT)
        err("E112", "unknown builtin '@#{name}' (builtins: #{(BUILTINS - STD_BUILTINS).map { |b| "@#{b}" }.join(', ')}, and @This, @import)", line, col)
        return check_all_error(args)
      end
      if name == "comptimeAllocator" && @in_comptime.zero?
        err("E158", "@comptimeAllocator() is the Allocator of comptime code: only inside a comptime expression", line, col)
        return "error"
      end
      arity = BUILTIN_ARITY[name]
      if args.length != arity
        err("E104", "'@#{name}' takes #{arity} argument(s) but #{args.length} were given", line, col)
        return check_all_error(args)
      end
      a = args[0]
      if UNSAFE_BUILTINS.include?(name) && !require_unsafe("@#{name}", line, col)
        return check_all_error(args)
      end
      case name
      when "ptrAdd"
        # @ptrAdd(p, n): p moved by n elements (n may be negative)
        t = check_expr(a)
        expect_type("i64", check_expr(args[1], "i64"), args[1])
        return "error" if t == "error"
        return t unless pointee(t).nil?
        err("E103", "@ptrAdd needs a pointer, found #{t}", a.line, a.col)
        "error"
      when "ptrCast"
        # @ptrCast(*U, p): the same address as a pointer to U
        t = type_arg(a)
        pt = check_expr(args[1])
        return "error" if t == "error" || pt == "error"
        if pointee(t).nil? || pointee(pt).nil?
          err("E103", "@ptrCast converts a pointer to another pointer type, found #{pointee(t).nil? ? t : pt}", line, col)
          return "error"
        end
        t
      when "parseF64"
        # @parseF64(t): the decimal number that is all of the text t,
        # rounded to the nearest f64 (inf when too big), or null.
        t = slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a, "str")
        unless t == "error" || t == "str" || t == "[]u8" || t == "Buf(u8)"
          err("E103", "@parseF64 needs text (a str, a []u8 or a Buf(u8)), found #{t}", a.line, a.col)
        end
        check_borrowed(a, t)
        opt_type("f64")
      when "strPtr"
        # @strPtr(t): a pointer to the bytes of the text t, for C (not
        # 0-terminated): a str, a []u8 or a Buf(u8).
        t = slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a, "str")
        unless t == "error" || t == "str" || t == "[]u8" || t == "Buf(u8)"
          err("E103", "@strPtr needs text (a str, a []u8 or a Buf(u8)), found #{t}", a.line, a.col)
        end
        check_borrowed(a, t)
        ptr_type("u8")
      when "bufPtr"
        # @bufPtr(b): a pointer to the elements of the buffer b, which C may
        # write.
        t = check_expr(a)
        check_borrowed(a, t)
        return "error" if t == "error"
        unless @types[t]&.kind == :buf
          err("E103", "@bufPtr needs a buffer (Buf(T)), found #{t}", a.line, a.col)
          return "error"
        end
        ptr_type(@types[t].elem)
      when "sliceFromPtr"
        # @sliceFromPtr(p, n): the n elements at p as a slice, where a slice
        # may be: an argument, or a local slice.
        t = check_expr(a)
        expect_type("i64", check_expr(args[1], "i64"), args[1])
        return "error" if t == "error"
        elem = pointee(t)
        if elem.nil?
          err("E103", "@sliceFromPtr needs a pointer, found #{t}", a.line, a.col)
          return "error"
        end
        unless @slice_ok
          err("E116", "@sliceFromPtr can only be passed directly as an argument or make a local slice; slices exist only as parameters and local slices", line, col)
          return "error"
        end
        canon = "[]#{elem}"
        register(canon, :slice, line, col).elem = elem
        canon
      when "intFromPtr"
        t = check_expr(a)
        err("E103", "@intFromPtr needs a pointer, found #{t}", a.line, a.col) unless t == "error" || !pointee(t).nil?
        "usize"
      when "ptrFromInt"
        t = type_arg(a)
        expect_type("usize", check_expr(args[1], "usize"), args[1])
        return "error" if t == "error"
        if pointee(t).nil?
          err("E103", "@ptrFromInt makes a pointer, not a #{t}", a.line, a.col)
          return "error"
        end
        t
      when "as"
        # @as(T, x): the number x converted to the number type T; panics at
        # run time if the value does not fit an integer T (a literal is
        # checked now). Floats round to the nearest value.
        t = type_arg(a)
        x = args[1]
        if t != "error" && !num?(t) && distinct?(t)
          # A distinct bool or str from its base, or from one of the same base.
          xt = check_expr(x, t)
          if xt != "error" && under(xt) != under(t)
            err("E103", "@as makes a #{t} from a #{under(t)}, found #{xt}", x.line, x.col)
            return "error"
          end
          return t
        end
        if %w[bool str].include?(t)
          # A distinct bool or str to the type it is made from.
          xt = check_expr(x)
          return t if xt == "error" || (distinct?(xt) && under(xt) == t)
          err("E103", "@as makes a #{t} only from a distinct type made from one, found #{xt}", x.line, x.col)
          return "error"
        end
        if t != "error" && !num?(t)
          err("E103", "@as converts between number types, not to #{t}", line, col)
          check_expr(x)
          return "error"
        end
        # Only literals take T from here (@as(u8, 300) is checked now, and
        # @as(f64, 1 / 2) divides as f64); any other operand keeps its own
        # type, which is then converted: @as(u8, if (c) x - 1 else x) with
        # an i64 x.
        xt = check_expr(x, t == "error" || !literal_math?(x) ? nil : t)
        if xt != "error" && !num?(xt)
          err("E103", "@as converts a number, found #{xt}", x.line, x.col)
          return "error"
        end
        t
      when "len"
        t = slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a)
        check_borrowed(a, t)
        if t != "error" && !str_like?(t) && !%i[array slice buf].include?(@types[t]&.kind)
          err("E103", "'@len' needs an array, a slice, a Buf or a str, found #{t}", line, col)
        end
        e.info[:len] = @types[t]&.len
        "i64"
      when "comptimeAllocator"
        "Allocator"
      when "mulWide"
        # @mulWide(a, b): the whole 128-bit product of two u64, as
        # [2]u64{ low half, high half }; for bignum and field arithmetic.
        args.each do |x|
          t = check_expr(x, "u64")
          err("E103", "@mulWide multiplies two u64, found #{t}", x.line, x.col) unless t == "u64" || t == "error"
        end
        info = register("[2]u64", :array, line, col)
        info.elem = "u64"
        info.len = 2
        "[2]u64"
      when "sizeOf"
        t = type_arg(a)
        e.info[:type] = t
        if t != "error" && !storable?(t) && !t.start_with?("!")
          err("E125", "@sizeOf needs a type with values, found #{t}", line, col)
        end
        "i64"
      when "typeName"
        e.info[:type] = type_arg(a)
        "str"
      when "typeInfo"
        # Reached only when T is not a type (a type gives a CtVal first).
        type_arg(a)
        "error"
      when "field"
        # Reached only when the name is not known when compiling.
        check_expr(a)
        err("E103", "@field needs the field name as a string known when compiling: a literal, or f.name of a field from @typeInfo", args[1].line, args[1].col)
        "error"
      when "hasDecl", "hasField"
        # Reached only when the if around it is not decided at compile
        # time; say what is wrong with it.
        if type_arg(a) == "error"
          nil
        elsif args[1].is_a?(StrLit)
          err("E103", "@#{name} is used only in an if condition, which is decided at compile time: if (@#{name}(T, \"x\")) { ... }", line, col)
        else
          err("E103", "@#{name} needs the name as a string literal", args[1].line, args[1].col)
        end
        "bool"
      when "panic"
        # @panic(msg): ends the program as a runtime panic does. Its type,
        # noreturn, fits anywhere and ends the path it is on.
        t = slice_expr?(a) ? check_slice_arg(a, nil) : check_expr(a)
        unless t == "error" || text?(t) || str_like?(t)
          err("E103", "@panic takes its message as text (a str, []u8 or Buf(u8)), found #{t}", a.line, a.col)
        end
        # A temporary message (a.concat(...)) is fine: nothing runs after
        # it that could free it.
        "noreturn"
      when "compileError"
        # Reached only in a branch that is checked: a comptime if keeps
        # just the branch its types choose.
        if a.is_a?(StrLit)
          err("E146", a.value, line, col)
        else
          err("E146", "@compileError needs a string literal", a.line, a.col)
        end
        "void"
      when "errorName"
        t = check_expr(a)
        err("E103", "@errorName needs an anyerror (error.X, or e in catch |e|), found #{t}", a.line, a.col) unless t == "anyerror" || t == "error"
        "str"
      when "splat"
        # The array beneath any ! and ? levels; the value is wrapped after.
        target = value_target(expected)
        info = target.nil? ? nil : @types[target]
        if info.nil? || info.kind != :array
          err("E115", "cannot infer the array type for @splat; give the variable a type such as [8]i64", line, col) unless expected == "error"
          check_expr(a)
          return "error"
        end
        vt = check_expr(a, info.elem)
        expect_type(info.elem, vt, a)
        check_empty_fill(a, "@splat") if vt == info.elem
        target
      when "replace", "take"
        check_swap(name, args, line, col)
      when "secureZero"
        check_secure_zero(a)
      when "hashSeed"
        # @hashSeed(): a new map's seed; with the process's random key (or
        # EGG_HASH_SEED's) it keys the map's SipHash.
        "i64"
      when "clockNow", "clockMonotonic"
        # Nanoseconds: since 1970-01-01 UTC, or since an unspecified start.
        "i64"
      when "errno"
        # @errno(): the C library's errno on this thread.
        "i32"
      when "randomFill"
        check_random_fill(a)
      when "hash"
        # @hash(seed, k): the SipHash-1-3 of the key k's canonical bytes
        # (see key_error) under seed.
        expect_type("i64", check_expr(a, "i64"), a)
        key_arg(args[1])
        # Neither operand may change what the other reads.
        check_nested_writes(args)
        "i64"
      when "eql"
        # @eql(x, y): are two keys the same, as their canonical bytes are?
        t = key_arg(a)
        u = key_arg(args[1])
        err("E103", "@eql compares two keys of one type, found #{t} and #{u}", line, col) unless t == "error" || u == "error" || t == u || (text_type?(t) && text_type?(u))
        # As for ==: neither operand may change what the other reads.
        check_nested_writes(args)
        "bool"
      when "keyBytes"
        # @keyBytes(a, k): the canonical bytes of the key k.
        expect_type("Allocator", check_expr(a), a)
        @current.direct["alloc"] ||= [line, col, "@keyBytes"]
        key_arg(args[1])
        resolve_type(GenericType.new("Buf", ["u8"]), line, col)
      when "checkKey"
        # @checkKey(K): E157 now if K cannot be a map key, before any key
        # is hashed (std/map's init).
        t = type_arg(a)
        unless t == "error"
          why = key_error(t)
          err("E157", why, line, col) unless why.nil?
        end
        "void"
      when "floatBits"
        # @floatBits(x): the IEEE 754 bits of a float, as an unsigned
        # integer of its width (to key a map by a float, for one).
        t = check_expr(a)
        unless t == "error" || FLOAT_TYPES.include?(t)
          err("E103", "@floatBits takes an f32 or an f64, found #{t}", a.line, a.col)
          return "error"
        end
        t == "f32" ? "u32" : "u64"
      when "swap"
        check_elem_swap(args, line, col)
      when "forget"
        check_drop(a)
      end
    end

    # @forget(v): ends an owned struct without running anything, in the file
    # that declares it (its API's way to say the resource is released).
    def check_drop(a)
      t = check_expr(a)
      return "void" if t == "error"
      unless @types[t]&.resource
        err("E103", "@forget ends an owned struct, found #{t}#{owned?(t) ? '; free buffers with a.free' : ''}", a.line, a.col)
        return "void"
      end
      unless own_type?(t)
        err("E142", "#{t} is an owned struct, so only its own file can @forget one; end it with its API", a.line, a.col)
        return "void"
      end
      unless a.is_a?(Var) || a.is_a?(Field)
        err("E133", "@forget needs a variable or a field of one, not a temporary #{t}", a.line, a.col)
      end
      "void"
    end

    # @swap(&xs, i, j): exchanges two elements, so nothing is copied or lost
    # and it works on elements that own buffers. Checked as the places
    # xs[i] and xs[j], which codegen and the ownership pass then use.
    def check_elem_swap(args, line, col)
      a = args[0]
      unless a.is_a?(AddrOf)
        err("E121", "'@swap' changes a container: pass it as &xs", a.line, a.col)
        check_all_error(args)
        return "error"
      end
      places = args[1..].map { |i| Index.new(a.expr, i, i.line, i.col) }
      places.each { |p| check_lvalue(p, "swap") }
      mark_root_used(a.expr)
      a.ty = a.expr.ty
      a.info = { places: places }
      # Reading the container is fine (@len(xs) - 1), changing it is not.
      root = root_name(a.expr)
      args[1..].each do |i|
        next if root.nil? || inout_writes(i).none? { |w| w.is_a?(Symbol) || w == root || w.start_with?("#{root}.") }
        err("E117", "'#{root}' is changed by an index of this @swap; compute the index into a local first", i.line, i.col)
      end
      "void"
    end

    # @replace(&place, v): puts v in the place and gives back what was
    # there; @take(&place) puts Buf(T).empty there. The way to get an owned
    # value out of an array or buffer element.
    def check_swap(name, args, line, col)
      a = args[0]
      unless a.is_a?(AddrOf)
        err("E121", "'@#{name}' changes a place: pass it as &x", a.line, a.col)
        check_all_error(args)
        return "error"
      end
      a.info = {}
      t = check_lvalue(a.expr, name)
      mark_root_used(a.expr)
      a.ty = t
      if name == "take"
        return "error" if t == "error"
        unless @types[t]&.kind == :buf
          err("E103", "'@take' needs a Buf, found #{t}; use @replace(&x, v) and give the value to put back", a.line, a.col)
          return "error"
        end
        return t
      end
      v = args[1]
      vt = check_expr(v, t == "error" ? nil : t)
      expect_type(t, vt, v)
      root = root_name(a.expr)
      if !root.nil? && mentions?(v, root)
        err("E117", "'#{root}' is changed by this @replace and also used by its value; compute the value into a local first", v.line, v.col)
      end
      t
    end

    # @secureZero(&x) or @secureZero(&b[lo..hi]): every byte of a place, or
    # of a writable slice, set to zero by stores the C compiler must keep,
    # for keys and other secrets. Nothing owned: zeroing a Buf would lose
    # its memory, so free that instead.
    def check_secure_zero(a)
      unless a.is_a?(AddrOf)
        err("E121", "'@secureZero' changes a place: pass it as &x, or a part as &x[lo..hi]", a.line, a.col)
        check_expr(a)
        return "void"
      end
      a.info = {}
      if a.expr.is_a?(SliceExpr)
        t = check_mut_slice(a.expr)
        a.ty = t
        held = t == "error" ? nil : @types[t].elem
      else
        t = check_lvalue(a.expr, "zero")
        mark_root_used(a.expr)
        a.ty = t
        held = t == "error" ? nil : t
      end
      if !held.nil? && owned?(held)
        err("E103", "'@secureZero' zeros values that own nothing; #{held} owns memory, so free it (zero its bytes first with @secureZero(&b[0..]))", a.line, a.col)
      end
      "void"
    end

    # @randomFill(&x[lo..hi]): random bytes into a writable []u8.
    def check_random_fill(a)
      unless a.is_a?(AddrOf) && a.expr.is_a?(SliceExpr)
        err("E121", "'@randomFill' writes to a writable []u8: pass it as &x[lo..hi]", a.line, a.col)
        check_expr(a)
        return "void"
      end
      a.info = {}
      a.ty = check_mut_slice(a.expr)
      if a.ty != "error" && a.ty != "[]u8"
        err("E103", "'@randomFill' writes random bytes to a []u8, found #{a.ty}", a.line, a.col)
      end
      "void"
    end

    # ---- helpers ------------------------------------------------------

    # Does a value of type `got` fit where `want` is expected? T fits !T,
    # and an error.X literal fits any !T.
    def fits?(want, got)
      return true if got == "error" || want == "error" || want.nil? || want == got
      # An expression that never produces a value fits wherever one is wanted.
      return true if got == "noreturn"
      # Text is lent to a []u8 parameter: a str's bytes, or a Buf(u8)'s.
      return true if want == "[]u8" && (got == "str" || bytes_buf?(got))
      if want.start_with?("!")
        return true if got == "anyerror"
        inner = @types[want].inner
        return true if inner == got
        # A plain value fits a !?T, as in Zig.
        return true if opt_wraps?(inner, got)
      end
      opt_wraps?(want, got)
    end

    # Is want an optional of got, maybe nested (i64 fits ?i64 and ??i64)?
    def opt_wraps?(want, got)
      while want.start_with?("?")
        want = @types[want].inner
        return true if want == got
      end
      false
    end

    # A condition: a bool, or a distinct type made from one.
    def expect_bool(got, node)
      return if under(got) == "bool"
      expect_type("bool", got, node)
    end

    def expect_type(want, got, node)
      return if fits?(want, got)
      if closure?(got)
        param = node.is_a?(Var) && @scopes.any? { |sc| sc[node.name]&.param }
        if param
          err("E116", "parameter '#{node.name}' only borrows its function, which may be a closure; to keep it, declare it `sink #{node.name}: #{@types[got].inner}` (which takes a named function)", node.line, node.col)
        else
          err("E116", "a closure cannot be kept as a #{want}: it is only called, passed to a function parameter (which borrows it), or named by a local const", node.line, node.col)
        end
        return
      end
      err("E103", "expected #{want}, found #{got}", node.line, node.col)
    end

    def error_id(name)
      i = @error_names.index(name)
      return i + 1 unless i.nil?
      @error_names << name
      @error_names.length
    end

    def block_returns?(block)
      block.stmts.any? { |s| stmt_returns?(s) }
    end

    def stmt_returns?(stmt)
      case stmt
      in Return then true
      in ExprStmt[expr: Builtin[name: "compileError"]] then true
      in ExprStmt[expr:] if expr.ty == "noreturn" then true
      in If[cond: BoolLit[value: true], then_body:, else_body: nil] then block_returns?(then_body)
      in Switch[arms:] then arms.all? { |a| block_returns?(a.body) }
      in Select[arms:] then arms.all? { |a| block_returns?(a.body) }
      in If[then_body:, else_body:]
        case else_body
        in nil then false
        in Block then block_returns?(then_body) && block_returns?(else_body)
        in If then block_returns?(then_body) && stmt_returns?(else_body)
        end
      else false
      end
    end

    def declare(name, info)
      # Only this module's own functions and types are visible here (the
      # root module's names are unqualified, but other modules do not see
      # them).
      q = qualify(name)
      own = @mod.names.include?(name) && (@sigs.key?(q) || @generic_fns.key?(q) || @type_fns.key?(q) || @decls.key?(q) || @consts.key?(q))
      if @frames.empty?
        shadows = lookup(name)
      else
        frames = @frames
        @frames = []
        shadows = lookup(name)
        @frames = frames
      end
      if shadows || own || @mod.aliases.key?(name)
        err("E106", "'#{name}' shadows an existing declaration", info.line, info.col)
      end
      @scopes.last[name] = info
    end

    def lookup(name)
      i = @scopes.length - 1
      while i >= 0
        info = @scopes[i][name]
        unless info.nil?
          note_capture(name, info, i) unless @frames.empty?
          return info
        end
        i -= 1
      end
      nil
    end

    # A name found in scope i, outside a closure being checked, is one the
    # closure captures (and so does each closure around it inside i).
    def note_capture(name, info, i)
      return if @frames.empty? || info.type == "type"
      @frames.each { |f| f[:caps][name] ||= [info, false] if i < f[:base] }
    end

    # x is assigned or written through: a closure that captures it writes
    # it, all of it (true) or only elements (:elem).
    def mark_mutated(name, info)
      info.mutated = true
      how = @elem_write ? :elem : true
      @frames.each do |f|
        next unless f[:caps].key?(name)
        f[:caps][name][1] = how unless f[:caps][name][1] == true
      end
    end

    # A closure value used inside the closure being checked: what it
    # captures is captured by this one too, so a use of this one checks it.
    def inherit_caps(caps)
      return if @frames.empty? || caps.nil?
      caps.each do |n, _, written|
        info = lookup(n)
        next if info.nil? || !written
        saved = @elem_write
        @elem_write = written == :elem
        mark_mutated(n, info)
        @elem_write = saved
      end
    end

    def err(code, msg, line, col)
      # An alias a struct reaches through itself is resolved twice.
      last = @diagnostics.last
      return if !last.nil? && last.code == code && last.message == msg && last.line == line && last.col == col && last.file == @mod&.file
      @diagnostics << Diagnostic.new(code, msg, line, col, @mod&.file)
    end
  end
end
