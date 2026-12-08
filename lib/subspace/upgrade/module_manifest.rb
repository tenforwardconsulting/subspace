require 'digest'
require 'fileutils'
require 'yaml'
require 'subspace/version'
module Subspace
  module Upgrade
    module ModuleManifest
      FILENAME = "module.yml"

      def self.bundled_dir(template)
        File.expand_path "../../../terraform/modules/#{template}", __dir__
      end

      def self.vendor(template, module_dir)
        FileUtils.cp_r bundled_dir(template), module_dir
        write module_dir, "template" => template, "version" => Subspace::VERSION,
          "files" => checksums(module_dir).transform_values { |sha| { "base" => sha } }
      end

      def self.read(module_dir)
        path = File.join module_dir, FILENAME
        return unless File.exist? path

        manifest = YAML.load_file path
        if manifest.key? "checksums"
          manifest["files"] = manifest.delete("checksums").transform_values { |sha| { "base" => sha } }
        end
        manifest
      end

      def self.write(module_dir, manifest)
        File.write File.join(module_dir, FILENAME), YAML.dump(manifest.merge("files" => manifest["files"].sort.to_h))
      end

      def self.statuses(template, module_dir)
        files = read(module_dir)["files"]
        on_disk = checksums module_dir
        bundled = checksums bundled_dir(template)
        (files.keys | on_disk.keys | bundled.keys).sort.filter_map do |file|
          status = status_for files[file], on_disk[file], bundled[file]
          [file, status] if status
        end.to_h
      end

      # nil: a managed file the gem dropped and the project deleted too, which is an accepted removal
      def self.status_for(entry, on_disk, bundled)
        if entry.nil?
          if on_disk.nil? then :upstream_added
          elsif on_disk == bundled then :managed
          else :drifted
          end
        elsif entry["owned"]
          entry["base"] == bundled ? :owned : :owned_upstream_changed
        elsif on_disk.nil?
          :drifted unless bundled.nil?
        elsif on_disk != entry["base"]
          :drifted
        elsif bundled.nil?
          :upstream_removed
        else
          :managed
        end
      end
      private_class_method :status_for

      def self.checksums(module_dir)
        Dir.glob("**/*", base: module_dir)
          .reject { |file| file == FILENAME || File.directory?(File.join(module_dir, file)) }
          .sort
          .to_h { |file| [file, Digest::SHA256.file(File.join(module_dir, file)).hexdigest] }
      end
    end
  end
end
