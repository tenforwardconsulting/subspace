require 'yaml'

def lines(content)
  content.b.lines.map { |line| line.gsub(/\s+/, "") }.reject(&:empty?).tally
end

def changed_lines(a, b)
  (a.keys | b.keys).sum { |line| (a.fetch(line, 0) - b.fetch(line, 0)).abs }
end

split = ARGV.index "--"
abort "usage: ruby scan.rb <upstream checkout>... -- <module directory>..." if split.nil?
upstreams = ARGV[0...split]
module_dirs = ARGV[(split + 1)..]

versions = {}
upstreams.each do |repo|
  template = File.basename(repo).sub("terraform-subspace-", "")
  on_main = `git -C #{repo} rev-list origin/main`.split
  `git -C #{repo} rev-list --all`.split.each do |commit|
    files = `git -C #{repo} ls-tree -r --name-only #{commit}`.split("\n")
    versions["#{template}@#{commit[0, 7]}"] = {
      branch_only: !on_main.include?(commit),
      files: files.to_h { |file| [file, lines(`git -C #{repo} show #{commit}:#{file}`)] },
    }
  end
end

Dir[File.expand_path("../../../terraform/module_history/*/versions.yml", __dir__)].each do |index|
  template = File.basename File.dirname(index)
  YAML.load_file(index).each do |label, checksums|
    versions["#{template}@subspace-#{label}"] = {
      branch_only: false,
      files: checksums.transform_values { |sha| lines(File.binread(File.join(File.dirname(index), "files", sha))) },
    }
  end
end

module_dirs.each do |dir|
  module_files = Dir.glob("**/*", base: dir)
    .reject { |file| file == "module.yml" || File.directory?(File.join(dir, file)) }
    .to_h { |file| [file, lines(File.binread(File.join(dir, file)))] }
  next puts("#{dir}: no .tf files") if module_files.keys.none? { |file| file.end_with? ".tf" }

  ranked = versions.map do |label, version|
    tf = (module_files.keys | version[:files].keys).select { |file| file.end_with? ".tf" }
    changed = tf.sum { |file| changed_lines(module_files.fetch(file, {}), version[:files].fetch(file, {})) }
    matched = module_files.keys.select { |file| version[:files][file] == module_files[file] }
    [label, version, changed, matched]
  end.sort_by { |label, version, changed, _| [changed, version[:branch_only] ? 1 : 0, label] }

  label, version, _, matched = ranked.first
  next puts("#{dir}: no file matches any version") if ranked.all? { |*, matched_files| matched_files.empty? }

  puts "#{dir}: closest #{label}"
  ranked.first(5).each do |candidate, candidate_version, changed, candidate_matched|
    puts "  #{candidate}: #{changed} .tf lines differ, #{candidate_matched.size} of #{module_files.size} files match#{", branch only" if candidate_version[:branch_only]}"
  end
  puts "  differ:  #{(module_files.keys & version[:files].keys - matched).join(", ")}"
  puts "  extra:   #{(module_files.keys - version[:files].keys).join(", ")}"
  puts "  missing: #{(version[:files].keys - module_files.keys).join(", ")}"
end
