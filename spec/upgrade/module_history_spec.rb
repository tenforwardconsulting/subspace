require 'spec_helper'
require 'subspace/upgrade'
require 'subspace/upgrade/module_history'
require 'tmpdir'
require 'digest'

describe Subspace::Upgrade::ModuleHistory do
  context "with a temporary store" do
    around do |example|
      Dir.mktmpdir do |dir|
        Dir.chdir dir do
          example.run
        end
      end
    end

    let(:store_root) { Dir.pwd }
    let(:bundled_dir) { Subspace::Upgrade::ModuleManifest.bundled_dir "oxenwagen" }
    let(:store_dir) { File.join store_root, "oxenwagen" }

    before { allow(described_class).to receive(:dir) { |template| File.join store_root, template } }

    describe ".content" do
      let(:sha) { Digest::SHA256.hexdigest "output \"a\" {}\n" }

      it "returns the stored file's content" do
        FileUtils.mkdir_p File.join(store_dir, "files")
        File.write File.join(store_dir, "files", sha), "output \"a\" {}\n"

        expect(described_class.content("oxenwagen", sha)).to eq "output \"a\" {}\n"
      end

      it "returns nil for an unknown sha" do
        expect(described_class.content("oxenwagen", sha)).to be_nil
      end
    end

    describe ".versions" do
      it "reads versions.yml" do
        FileUtils.mkdir_p store_dir
        File.write File.join(store_dir, "versions.yml"), YAML.dump("0aa1360" => { "main.tf" => "abc" })

        expect(described_class.versions("oxenwagen")).to eq("0aa1360" => { "main.tf" => "abc" })
      end

      it "is empty without versions.yml" do
        expect(described_class.versions("oxenwagen")).to eq({})
      end
    end

    describe ".record" do
      let(:checksums) { Subspace::Upgrade::ModuleManifest.checksums bundled_dir }

      it "stores every bundled file under its sha", :aggregate_failures do
        described_class.record "oxenwagen", "3.2.0"

        expect(Dir.children(File.join(store_dir, "files")).sort).to eq checksums.values.uniq.sort
        checksums.each do |file, sha|
          expect(described_class.content("oxenwagen", sha)).to eq File.read(File.join(bundled_dir, file))
        end
      end

      it "adds the label with the bundled checksums and keeps earlier versions" do
        FileUtils.mkdir_p store_dir
        File.write File.join(store_dir, "versions.yml"), YAML.dump("old" => { "main.tf" => "abc" })

        described_class.record "oxenwagen", "3.2.0"

        expect(described_class.versions("oxenwagen")).to eq(
          "old" => { "main.tf" => "abc" },
          "3.2.0" => checksums
        )
      end
    end
  end

  describe "the bundled store" do
    Subspace::Upgrade::STRATEGIES.each_key do |template|
      context template do
        it "holds every file of every version", :aggregate_failures do
          described_class.versions(template).each_value do |checksums|
            checksums.each_value do |sha|
              content = described_class.content(template, sha)

              expect(content).not_to be_nil
              expect(Digest::SHA256.hexdigest(content.to_s)).to eq sha
            end
          end
        end

        it "has the bundled module as a version" do
          bundled = Subspace::Upgrade::ModuleManifest.checksums(Subspace::Upgrade::ModuleManifest.bundled_dir(template))

          expect(described_class.versions(template).values).to include(bundled),
            "#{template}'s bundled module is not in the history store.  Run rake module_history:record[#{template},<label>]"
        end
      end
    end
  end
end
