require_relative "egg/ints"
require_relative "egg/home"
require_relative "egg/version"
require_relative "egg/diagnostic"
require_relative "egg/lexer"
require_relative "egg/ast"
require_relative "egg/parser"
require_relative "egg/loader"
require_relative "egg/typecheck"
require_relative "egg/caps"
require_relative "egg/own"
require_relative "egg/codegen_c"
require_relative "egg/comptime"

module Egg
  # Result of compiling one source file to C.
  # Exactly one of c_source / diagnostics is meaningful. links: the C
  # libraries the program's files name with `link`, each once, to pass
  # to the C compiler as -l<name>.
  # skipped: [module, line] of each function checked but not emitted as C,
  # since nothing reaches it from main, and of each arm of a switch on
  # @typeInfo(T) that no T chose (the debug build's #line check leaves
  # those out)
  CompileResult = Struct.new(:c_source, :diagnostics, :links, :skipped)

  # Result of checking: the checker (for codegen and tools), the capability
  # check, and every diagnostic.
  CheckResult = Struct.new(:program, :checker, :caps, :diagnostics)

  # Load src (the file at path; imports are found relative to it, or to the
  # current directory when path is nil), type-check it and check its
  # capabilities and who owns each buffer. Raises CompileError on a lexing, parsing or import error.
  # root: src already parsed, for tools that read the annotated AST.
  # pkgs: package name -> directory, as eggc's --pkg gives them.
  def self.check(src, path = nil, root = nil, pkgs = {})
    # A parsed root is changed by checking: a fresh load copies it first.
    pristine = root.nil? ? nil : Marshal.dump(root)
    program = Loader.new(src, path, root, pkgs).load
    checker = TypeChecker.new(program)
    # A comptime value an instance needs is worked out while checking, by
    # a checker of its own over a fresh load (comptime_now).
    checker.reload = -> { Loader.new(src, path, pristine.nil? ? nil : Marshal.load(pristine), pkgs).load }
    diags = checker.check
    caps = CapChecker.new(checker)
    # Capabilities and ownership are checked only on a well-typed program.
    diags = caps.check + OwnershipChecker.new(checker).check if diags.empty?
    # comptime expressions are run only once all of that holds.
    diags = Comptime.new(program, checker).evaluate if diags.empty?
    CheckResult.new(program, checker, caps, diags)
  end

  # With debug, the C carries #line directives pointing at the .egg files
  # (for debug builds); it needs the path, and is ignored without one.
  def self.compile_to_c(src, path = nil, debug: false, pkgs: {})
    r = check(src, path, nil, pkgs)
    return CompileResult.new(nil, r.diagnostics) unless r.diagnostics.empty?
    gen = CodegenC.new(r.program, r.checker, debug && !path.nil? ? File.expand_path(path) : nil)
    c = gen.generate
    CompileResult.new(c, [], links(r.program, gen.uses_net?, gen.uses_threads?, gen.uses_random?), gen.skipped)
  rescue CompileError => e
    CompileResult.new(nil, [e.diagnostic])
  end

  # The libraries every loaded file links, in load order, each once.
  def self.links(program, uses_net = false, uses_threads = false, uses_random = false)
    names = []
    program.modules.each_value do |m|
      m.links.each { |l| names << l.name unless names.include?(l.name) }
    end
    # Sockets on Windows live in their own library.
    names << "ws2_32" if Gem.win_platform? && uses_net && !names.include?("ws2_32")
    names << "pthread" if !Gem.win_platform? && uses_threads && !names.include?("pthread")
    # Random bytes on Windows come from BCryptGenRandom.
    names << "bcrypt" if Gem.win_platform? && uses_random && !names.include?("bcrypt")
    names
  end

  # The directory for files the C compiler is given. On Windows, TEMP as
  # Windows names it: a native eggc built by Spinel otherwise gets /tmp,
  # which its own runtime maps to the temporary directory but cc, given
  # that path, cannot open.
  def self.temp_dir
    if Gem.win_platform?
      %w[TEMP TMP].each do |name|
        t = ENV[name]
        return t unless t.nil? || t.empty? || t.start_with?("/")
      end
    end
    Dir.tmpdir
  end
end
