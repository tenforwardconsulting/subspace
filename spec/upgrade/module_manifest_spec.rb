require 'spec_helper'
require 'subspace/upgrade/module_manifest'
require 'tmpdir'
require 'digest'

describe Subspace::Upgrade::ModuleManifest do
  around do |example|
    Dir.mktmpdir do |dir|
      Dir.chdir dir do
        example.run
      end
    end
  end

  let(:module_dir) { File.join Dir.pwd, "workhorse" }
  let(:bundled_dir) { described_class.bundled_dir("workhorse") }

  describe ".vendor" do
    it "copies every bundled file" do
      described_class.vendor "workhorse", module_dir

      expect(Dir.glob("**/*", base: module_dir).sort).to eq(
        (Dir.glob("**/*", base: bundled_dir) + ["module.yml"]).sort
      )
    end

    it "writes the template, subspace version and a base per file" do
      described_class.vendor "workhorse", module_dir

      expected_files = Dir.glob("*", base: bundled_dir).sort.to_h do |file|
        [file, { "base" => Digest::SHA256.file(File.join(bundled_dir, file)).hexdigest }]
      end

      expect(described_class.read(module_dir)).to eq({
        "template" => "workhorse",
        "version" => Subspace::VERSION,
        "files" => expected_files
      })
    end
  end

  describe ".read" do
    context "with a checksums manifest" do
      before do
        FileUtils.mkdir_p module_dir
        File.write File.join(module_dir, "module.yml"),
          YAML.dump("template" => "workhorse", "version" => "3.0.0", "checksums" => { "a.tf" => "abc123" })
      end

      it "converts each checksum to a managed entry" do
        expect(described_class.read(module_dir)).to eq({
          "template" => "workhorse",
          "version" => "3.0.0",
          "files" => { "a.tf" => { "base" => "abc123" } }
        })
      end
    end
  end

  describe ".write" do
    before { FileUtils.mkdir_p module_dir }

    it "writes files sorted by name", :aggregate_failures do
      described_class.write module_dir, "template" => "workhorse", "version" => "3.0.0",
        "files" => { "b.tf" => { "base" => "bbb" }, "a.tf" => { "base" => "aaa" } }

      raw = YAML.load_file File.join(module_dir, "module.yml")
      expect(raw["files"].keys).to eq %w[a.tf b.tf]
      expect(raw["version"]).to eq "3.0.0"
    end
  end

  describe ".statuses" do
    let(:fake_bundled_dir) { File.expand_path "bundled" }
    let(:statuses) { described_class.statuses "workhorse", module_dir }

    def sha(content)
      Digest::SHA256.hexdigest content
    end

    def set_entry(file, entry)
      manifest = described_class.read module_dir
      manifest["files"][file] = entry
      described_class.write module_dir, manifest
    end

    before do
      FileUtils.mkdir_p fake_bundled_dir
      File.write File.join(fake_bundled_dir, "a.tf"), "a\n"
      File.write File.join(fake_bundled_dir, "b.tf"), "b\n"
      allow(described_class).to receive(:bundled_dir).and_return fake_bundled_dir
      described_class.vendor "workhorse", module_dir
    end

    context "with an untouched module" do
      it "is all managed" do
        expect(statuses).to eq({ "a.tf" => :managed, "b.tf" => :managed })
      end
    end

    context "with a managed file edited" do
      before { File.write File.join(module_dir, "a.tf"), "edit\n" }

      it "is drifted" do
        expect(statuses["a.tf"]).to eq :drifted
      end
    end

    context "with a managed file deleted that the gem still ships" do
      before { FileUtils.rm File.join(module_dir, "a.tf") }

      it "is drifted" do
        expect(statuses["a.tf"]).to eq :drifted
      end
    end

    context "with a managed file deleted that the gem also dropped" do
      before do
        FileUtils.rm File.join(module_dir, "a.tf")
        FileUtils.rm File.join(fake_bundled_dir, "a.tf")
      end

      it "leaves it out" do
        expect(statuses).to eq({ "b.tf" => :managed })
      end
    end

    context "with a managed file the gem dropped" do
      before { FileUtils.rm File.join(fake_bundled_dir, "a.tf") }

      it "is upstream_removed" do
        expect(statuses["a.tf"]).to eq :upstream_removed
      end
    end

    context "with a managed file edited that the gem dropped" do
      before do
        File.write File.join(module_dir, "a.tf"), "edit\n"
        FileUtils.rm File.join(fake_bundled_dir, "a.tf")
      end

      it "is drifted" do
        expect(statuses["a.tf"]).to eq :drifted
      end
    end

    context "with a managed file the gem changed" do
      before { File.write File.join(fake_bundled_dir, "a.tf"), "a2\n" }

      it "is managed" do
        expect(statuses["a.tf"]).to eq :managed
      end
    end

    context "with an unlisted file on disk" do
      before { File.write File.join(module_dir, "c.tf"), "c\n" }

      it "is drifted" do
        expect(statuses["c.tf"]).to eq :drifted
      end
    end

    context "with a gem-added file copied in unchanged" do
      before do
        File.write File.join(fake_bundled_dir, "c.tf"), "c\n"
        File.write File.join(module_dir, "c.tf"), "c\n"
      end

      it "is managed" do
        expect(statuses["c.tf"]).to eq :managed
      end
    end

    context "with a gem-added file on disk that differs from the gem's" do
      before do
        File.write File.join(fake_bundled_dir, "c.tf"), "c\n"
        File.write File.join(module_dir, "c.tf"), "other\n"
      end

      it "is drifted" do
        expect(statuses["c.tf"]).to eq :drifted
      end
    end

    context "with a file the gem added" do
      before { File.write File.join(fake_bundled_dir, "c.tf"), "c\n" }

      it "is upstream_added" do
        expect(statuses["c.tf"]).to eq :upstream_added
      end
    end

    context "with an owned, edited file the gem didn't change" do
      before do
        set_entry "a.tf", "base" => sha("a\n"), "owned" => true
        File.write File.join(module_dir, "a.tf"), "edit\n"
      end

      it "is owned" do
        expect(statuses["a.tf"]).to eq :owned
      end
    end

    context "with an owned file the gem changed" do
      before do
        set_entry "a.tf", "base" => sha("a\n"), "owned" => true
        File.write File.join(fake_bundled_dir, "a.tf"), "a2\n"
      end

      it "is owned_upstream_changed" do
        expect(statuses["a.tf"]).to eq :owned_upstream_changed
      end
    end

    context "with an owned file deleted from disk" do
      before do
        set_entry "a.tf", "base" => sha("a\n"), "owned" => true
        FileUtils.rm File.join(module_dir, "a.tf")
      end

      it "is owned" do
        expect(statuses["a.tf"]).to eq :owned
      end
    end

    context "with an owned file the gem dropped" do
      before do
        set_entry "a.tf", "base" => sha("a\n"), "owned" => true
        FileUtils.rm File.join(fake_bundled_dir, "a.tf")
      end

      it "is owned_upstream_changed" do
        expect(statuses["a.tf"]).to eq :owned_upstream_changed
      end
    end

    context "with an owned file the project added" do
      before do
        set_entry "c.tf", "owned" => true
        File.write File.join(module_dir, "c.tf"), "c\n"
      end

      it "is owned" do
        expect(statuses["c.tf"]).to eq :owned
      end
    end

    context "with an owned file the project added that the gem now ships" do
      before do
        set_entry "c.tf", "owned" => true
        File.write File.join(module_dir, "c.tf"), "c\n"
        File.write File.join(fake_bundled_dir, "c.tf"), "c\n"
      end

      it "is owned_upstream_changed" do
        expect(statuses["c.tf"]).to eq :owned_upstream_changed
      end
    end

    context "with a checksums manifest" do
      before do
        File.write File.join(module_dir, "module.yml"), YAML.dump(
          "template" => "workhorse", "version" => "3.0.0",
          "checksums" => { "a.tf" => sha("a\n"), "b.tf" => sha("b\n") }
        )
      end

      it "is all managed" do
        expect(statuses).to eq({ "a.tf" => :managed, "b.tf" => :managed })
      end
    end
  end
end
