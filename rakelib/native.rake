# frozen_string_literal: true

require "rubygems/package"

# Ruby minors a precompiled gem carries; the fat loader in
# lib/protovalidate/native.rb picks the matching directory at require time.
NATIVE_RUBY_MINORS = %w[3.3 3.4 4.0].freeze

desc "Compile the extension against a shared library of the C++ code, which precompiled gems carry once for all Rubies"
task "compile:shared" do
  # rb-sys-dock images name the platform they cross-compile for in RUST_TARGET.
  # Naming a target also keeps RUSTFLAGS below off build scripts.
  target = ENV["CARGO_BUILD_TARGET"] ||= ENV["RUST_TARGET"] || `rustc --print host-tuple`.chomp
  rm_rf "tmp/shared"
  sh "cargo build --release --locked --manifest-path ext/protovalidate/sys/Cargo.toml --target-dir tmp/shared"
  archives = Dir["tmp/shared/**/out/lib*.a"]
  File.write("tmp/shared/exports.map", "{ global: pv_*; local: *; };")
  gnu_flags = "-Wl,-u,pv_engine_new,--version-script=tmp/shared/exports.map,--gc-sections,-s,--start-group,#{archives.join(",")},--end-group"
  case target
  when /darwin/
    lib = "libprotovalidate_cc.dylib"
    rpath = "-C link-arg=-Wl,-rpath,@loader_path/.."
    flags = "#{archives.join(" ")} -Wl,-install_name,@rpath/#{lib},-u,_pv_engine_new,-exported_symbol,_pv_*,-dead_strip,-x -framework CoreFoundation"
  when /windows/
    lib = "protovalidate_cc.dll" # found through lib/protovalidate/native.rb
    flags = "#{gnu_flags} -static -ladvapi32 -ldbghelp"
  else
    lib = "libprotovalidate_cc.so"
    rpath = "-C link-arg=-Wl,-rpath,$$ORIGIN/.." # $ escaped for make
    flags = "#{gnu_flags} -Wl,-soname,#{lib}"
    # Not installed by default, as in sys/build.rs.
    flags << " -static-libstdc++ -static-libgcc" if target.include?("musl")
    flags << " -l:libatomic.a" if target.start_with?("arm-")
  end
  cxx = ENV["CXX_#{target.tr("-", "_")}"] || ENV["CXX"] || "c++"
  sh "#{cxx} -shared -o lib/protovalidate/#{lib} #{flags}"

  ENV["PROTOVALIDATE_SKIP_CPP"] = "1"
  # RUSTFLAGS replaces the flags the images set for the target, so carry them over.
  ENV["RUSTFLAGS"] = "#{ENV["CARGO_TARGET_#{target.upcase.tr("-", "_")}_RUSTFLAGS"]} -L #{File.expand_path("lib/protovalidate")} -C link-arg=-lprotovalidate_cc #{rpath}"
  Rake::Task["compile"].invoke
end

namespace :gem do
  desc "Build a precompiled gem for PLATFORM from lib/protovalidate/<X.Y>/ extensions"
  task :native, [:platform] do |_, args|
    platform = args.fetch(:platform) { abort "usage: rake 'gem:native[x86_64-linux-gnu]'" }
    binaries = NATIVE_RUBY_MINORS.flat_map do |minor|
      Dir["lib/protovalidate/#{minor}/protovalidate_native.{so,bundle}"]
    end
    missing = NATIVE_RUBY_MINORS.reject { |minor| binaries.any? { |b| b.include?("/#{minor}/") } }
    abort "missing extensions for Ruby #{missing.join(", ")}" unless missing.empty?

    # Built alike for every Ruby, so any one of them will do.
    cp Dir["lib/protovalidate/*/*protovalidate_cc.*"].first, "lib/protovalidate"
    binaries += Dir["lib/protovalidate/*protovalidate_cc.*"]

    licenses = bundle_third_party_licenses

    spec = GEMSPEC.dup
    spec.platform = Gem::Platform.new(platform)
    spec.files = spec.files.reject { |f| f.start_with?("ext/") } + binaries + licenses
    spec.extensions = []
    spec.dependencies.delete_if { |dependency| dependency.name == "rb_sys" }
    # Newer Ruby minors have no binary here and fall back to the source gem.
    last = NATIVE_RUBY_MINORS.last.split(".").map(&:to_i)
    spec.required_ruby_version = [">= #{NATIVE_RUBY_MINORS.first}", "< #{last[0]}.#{last[1] + 1}.dev"]

    mkdir_p "pkg"
    path = Gem::Package.build(spec)
    mv path, "pkg/#{path}"
    puts "built pkg/#{path}"
  end
end

# Precompiled gems drop ext/, so the licenses of the compiled-in third-party
# code travel under licenses/ instead.
def bundle_third_party_licenses
  rm_rf "licenses"
  mkdir_p "licenses"
  Dir["ext/protovalidate/sys/third_party/*/LICENSE*"].sort.map do |source|
    project = File.basename(File.dirname(source))
    target = "licenses/#{project}-#{File.basename(source)}"
    cp source, target
    target
  end
end

# bundler's release task pushes only the source gem; precompiled gems staged
# in pkg/ by the release workflow are pushed alongside it.
Rake::Task["release:rubygem_push"].enhance do
  Dir["pkg/#{GEMSPEC.name}-#{GEMSPEC.version}-*.gem"].sort.each do |gem|
    sh "gem", "push", gem
  end
end
