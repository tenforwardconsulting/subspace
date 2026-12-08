require 'fileutils'
require 'yaml'
require 'subspace/upgrade/module_manifest'
module Subspace
  module Upgrade
    module ModuleHistory
      def self.dir(template)
        File.expand_path "../../../terraform/module_history/#{template}", __dir__
      end

      def self.content(template, sha)
        path = File.join dir(template), "files", sha
        File.read path if File.exist? path
      end

      def self.versions(template)
        path = File.join dir(template), "versions.yml"
        File.exist?(path) ? YAML.load_file(path) : {}
      end

      def self.record(template, label)
        bundled_dir = ModuleManifest.bundled_dir template
        checksums = ModuleManifest.checksums bundled_dir
        FileUtils.mkdir_p File.join(dir(template), "files")
        checksums.each do |file, sha|
          FileUtils.cp File.join(bundled_dir, file), File.join(dir(template), "files", sha)
        end
        File.write File.join(dir(template), "versions.yml"), YAML.dump(versions(template).merge(label => checksums))
      end
    end
  end
end
