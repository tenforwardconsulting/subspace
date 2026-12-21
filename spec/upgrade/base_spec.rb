require 'spec_helper'
require 'subspace/upgrade'
require 'subspace/upgrade/module_history'
require 'tmpdir'

describe Subspace::Upgrade::Workhorse do
  around do |example|
    Dir.mktmpdir do |dir|
      Dir.chdir dir do
        FileUtils.mkdir_p "config/subspace/terraform/production"
        example.run
      end
    end
  end

  let(:module_block) do
    <<~HCL
      module workhorse {
        source = "./modules/workhorse"
        project_name = "test_project"
        instance_user = "ubuntu"

        instances = {
          "1" = {
            hostname      = "production-app1"
            ami           = "ami-0abc"
            instance_type = "t3.medium"
            volume_size   = 20
          }
          "2" = {
            hostname      = "production-app2"
            ami           = "ami-0def"
            instance_type = "t3.medium"
            volume_size   = 20
          }
        }
        active_instance = "1"
        allow_instance_ssh = true
      }
    HCL
  end

  let(:main_tf) do
    <<~HCL
      #{module_block}
      output "workhorse" {
        value = module.workhorse
      }
    HCL
  end

  let(:options) { double }

  subject { described_class.new "production", options }

  before do
    File.write "config/subspace/terraform/production/main.tf", main_tf
    allow(subject).to receive(:say)
  end

  def sha(content)
    Digest::SHA256.hexdigest content
  end

  def fake_bundled_module!
    FileUtils.mkdir_p "bundled"
    File.write "bundled/a.tf", "a\n"
    File.write "bundled/b.tf", "b\n"
    allow(Subspace::Upgrade::ModuleManifest).to receive(:bundled_dir).and_return File.expand_path("bundled")
  end

  def vendor_module!
    FileUtils.mkdir_p File.dirname(module_dir)
    Subspace::Upgrade::ModuleManifest.vendor "workhorse", module_dir
  end

  def write_files_manifest(files, version = Subspace::VERSION)
    File.write File.join(module_dir, "module.yml"), YAML.dump("template" => "workhorse", "version" => version, "files" => files)
  end

  def module_files
    Subspace::Upgrade::ModuleManifest.read(module_dir)["files"]
  end

  describe "#apply!" do
    let(:terraform) { double discard_plan: nil, apply_plan: nil }

    let(:expected_changes) do
      [{ "address" => "module.workhorse.aws_security_group.single", "change" => { "actions" => ["update"] } }]
    end

    let(:close_changes) { expected_changes }

    before do
      allow(subject).to receive(:terraform).and_return terraform
      allow(subject).to receive(:ask).and_return "y"
      allow(terraform).to receive(:plan_changes).and_return changes
    end

    context "when the plan toggles the rule on the server group in place" do
      let(:changes) { expected_changes }

      it "applies the saved plan", :aggregate_failures do
        expect { subject.send :open_instance_ssh! }.not_to raise_error
        expect(terraform).to have_received :apply_plan
        expect(terraform).not_to have_received :discard_plan
      end
    end

    context "when closing the window the copy opened" do
      let(:changes) { close_changes }

      it "applies the saved plan", :aggregate_failures do
        expect { subject.close_instance_ssh }.not_to raise_error
        expect(terraform).to have_received :apply_plan
        expect(terraform).not_to have_received :discard_plan
      end
    end

    context "when the plan also does something the step did not ask for" do
      let(:changes) do
        expected_changes + [
          { "address" => "module.workhorse.aws_eip.single", "change" => { "actions" => ["delete"] } }
        ]
      end

      it "refuses, discards the plan and puts main.tf back", :aggregate_failures do
        expect { subject.send :open_instance_ssh! }.to raise_error SystemExit
        expect(terraform).to have_received :discard_plan
        expect(terraform).not_to have_received :apply_plan
        expect(File.read(subject.config.path)).to eq main_tf
      end
    end

    context "when the plan replaces the server group the step only asked to update" do
      let(:changes) do
        [{ "address" => "module.workhorse.aws_security_group.single", "change" => { "actions" => %w[delete create] } }]
      end

      it "refuses and discards the plan", :aggregate_failures do
        expect { subject.send :open_instance_ssh! }.to raise_error SystemExit
        expect(terraform).to have_received :discard_plan
        expect(terraform).not_to have_received :apply_plan
      end
    end

    context "when the prompt hits end of input" do
      let(:changes) { expected_changes }

      before { allow(subject).to receive(:ask).and_raise EOFError }

      it "puts main.tf back", :aggregate_failures do
        expect { subject.send :open_instance_ssh! }.to raise_error EOFError
        expect(terraform).not_to have_received :apply_plan
        expect(File.read(subject.config.path)).to eq main_tf
      end
    end

    context "when the plan replaces a resource the step permits every action on" do
      let(:changes) do
        [{ "address" => "module.workhorse.aws_eip_association.eip_assoc", "change" => { "actions" => %w[delete create] } }]
      end

      before do
        Subspace::Upgrade::State.create("production", "phase" => "copied").save
      end

      it "applies the saved plan" do
        subject.send :flip_active_instance!, "2"
        expect(terraform).to have_received :apply_plan
      end
    end

    context "when the step records the phase terraform is applying" do
      let(:changes) do
        [{ "address" => "module.workhorse.aws_eip_association.eip_assoc", "change" => { "actions" => ["update"] } }]
      end

      before do
        Subspace::Upgrade::State.create("production", "phase" => "copied").save
        allow(terraform).to receive(:apply_plan) { abort "terraform apply failed" }
      end

      it "records it before terraform applies anything" do
        expect { subject.send :flip_active_instance!, "2" }.to raise_error SystemExit
        expect(Subspace::Upgrade::State.read("production").phase).to eq "cutting_over"
      end

      context "when the plan is declined" do
        before { allow(subject).to receive(:ask).and_return "n" }

        it "does not record it" do
          expect { subject.send :flip_active_instance!, "2" }.to raise_error SystemExit
          expect(Subspace::Upgrade::State.read("production").phase).to eq "copied"
        end
      end
    end

    context "when the plan leaves out an address the step permits" do
      let(:changes) { expected_changes }

      it "applies the saved plan" do
        subject.send :apply!, subject.send(:instance_ssh_change).merge(subject.send(:address, "aws_eip.single") => ["create"])
        expect(terraform).to have_received :apply_plan
      end
    end

    context "when the operator declines the plan" do
      let(:changes) { close_changes }

      before { allow(subject).to receive(:ask).and_return "n" }

      it "discards the plan and puts main.tf back", :aggregate_failures do
        expect { subject.close_instance_ssh }.to raise_error SystemExit
        expect(terraform).to have_received :discard_plan
        expect(terraform).not_to have_received :apply_plan
        expect(File.read(subject.config.path)).to eq main_tf
        expect(subject.config.allow_instance_ssh).to eq true
      end
    end

    context "when terraform plan fails" do
      let(:changes) { nil }

      before { allow(terraform).to receive(:plan_changes) { abort "terraform plan failed" } }

      it "puts main.tf back" do
        expect { subject.close_instance_ssh }.to raise_error SystemExit
        expect(File.read(subject.config.path)).to eq main_tf
      end
    end

    context "when an earlier step in the same run was applied" do
      let(:changes) { nil }

      before { allow(terraform).to receive(:plan_changes).and_return close_changes, expected_changes }

      it "puts main.tf back to what was last applied, not to what was first read", :aggregate_failures do
        subject.close_instance_ssh
        applied = File.read subject.config.path

        allow(subject).to receive(:ask).and_return "n"
        expect { subject.send :open_instance_ssh! }.to raise_error SystemExit
        expect(File.read(subject.config.path)).to eq applied
        expect(subject.config.allow_instance_ssh).to eq false
      end
    end
  end

  describe "#check!" do
    before do
      allow(subject).to receive(:check_instance_ssh!)
      allow(subject).to receive(:check_module_version!)
      allow(subject).to receive(:check_module_files!)
      allow(subject).to receive(:check_module_variables!)
      allow(subject).to receive(:check_root_outputs!)
      allow(subject).to receive(:check_state_fingerprint!)
      allow(subject).to receive(:check_clean_plan!)
    end

    it "checks the module files right after the module version" do
      subject.check!

      expect(subject).to have_received(:check_module_version!).ordered
      expect(subject).to have_received(:check_module_files!).ordered
      expect(subject).to have_received(:check_module_variables!).ordered
    end
  end

  describe "#check" do
    let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

    before do
      fake_bundled_module!
      vendor_module!
      allow(subject).to receive(:check!)
      allow(subject).to receive(:check_remote_storage!)
      allow(subject).to receive(:check_tailscale!)
    end

    it "prints the module file table before the ready line" do
      subject.check

      expect(subject).to have_received(:say).with("Module files (config/subspace/terraform/production/modules/workhorse):").ordered
      expect(subject).to have_received(:say).with(/ready for `subspace upgrade`/).ordered
    end
  end

  describe "#status" do
    context "with no upgrade in progress" do
      it "says how to start one" do
        subject.status

        expect(subject).to have_received(:say).with(/No upgrade in progress for production/)
      end

      context "with a vendored module" do
        let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

        before do
          fake_bundled_module!
          vendor_module!
        end

        it "prints the module file table, then how to start one" do
          subject.status

          expect(subject).to have_received(:say).with("Module files (config/subspace/terraform/production/modules/workhorse):").ordered
          expect(subject).to have_received(:say).with(/No upgrade in progress/).ordered
        end
      end
    end

    context "without a vendored module" do
      it "prints no table", :aggregate_failures do
        expect { subject.status }.not_to raise_error
        expect(subject).not_to have_received(:say).with(/Module files/)
      end
    end

    context "with a repo/ref manifest" do
      let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

      before do
        FileUtils.mkdir_p module_dir
        File.write File.join(module_dir, "module.yml"), YAML.dump(
          "template" => "workhorse",
          "repo" => "github.com/tenforwardconsulting/terraform-subspace-workhorse",
          "ref" => "v2.0.0"
        )
      end

      it "prints no table", :aggregate_failures do
        expect { subject.status }.not_to raise_error
        expect(subject).not_to have_received(:say).with(/Module files/)
      end
    end

    context "during an upgrade" do
      let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

      before do
        fake_bundled_module!
        vendor_module!
        Subspace::Upgrade::State.create("production", "phase" => "launched").save
      end

      it "prints the module file table before the upgrade's status" do
        subject.status

        expect(subject).to have_received(:say).with("Module files (config/subspace/terraform/production/modules/workhorse):").ordered
        expect(subject).to have_received(:say).with(/Template:/).ordered
      end
    end

    context "with the maintenance window open" do
      before do
        Subspace::Upgrade::State.create("production",
          "template" => "workhorse",
          "phase" => "prepared",
          "window_open" => true,
          "from_hostname" => "production-app1",
          "to_hostname" => "production-app2").save
      end

      it "reports the window and that the servers can ssh to each other", :aggregate_failures do
        subject.status

        expect(subject).to have_received(:say).with(/maintenance window is OPEN: production-app1/)
        expect(subject).to have_received(:say).with(/can ssh to each other until --finalize/)
      end
    end

    context "with allow_instance_ssh left on before --launch" do
      before { Subspace::Upgrade::State.create("production", "template" => "workhorse", "phase" => "initialized").save }

      it "warns and says how to close it", :aggregate_failures do
        subject.status

        expect(subject).to have_received(:say).with(/WARNING: allow_instance_ssh is still true/)
        expect(subject).to have_received(:say).with(/--close-instance-ssh/)
      end
    end
  end

  describe "#check_root_outputs!" do
    context "when the root file only re-exports the whole module" do
      it "aborts naming every output the upgrade reads" do
        expect { subject.send :check_root_outputs! }
          .to raise_error SystemExit, /inventory, instances, active_instance, allow_instance_ssh/
      end
    end

    context "when the root file re-exports each one" do
      let(:main_tf) do
        <<~HCL
          #{module_block}
          output "inventory" {
            value = module.workhorse.inventory
          }

          output "instances" {
            value = module.workhorse.instances
          }

          output "active_instance" {
            value = module.workhorse.active_instance
          }

          output "allow_instance_ssh" {
            value = module.workhorse.allow_instance_ssh
          }
        HCL
      end

      it "returns without aborting" do
        expect { subject.send :check_root_outputs! }.not_to raise_error
      end
    end
  end

  describe "#check_module_version!" do
    let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

    def write_manifest(template: "workhorse")
      FileUtils.mkdir_p module_dir
      File.write File.join(module_dir, "module.yml"), YAML.dump("template" => template, "version" => Subspace::VERSION, "files" => {})
    end

    context "when the vendored module is for this template" do
      before { write_manifest }

      it "returns without aborting" do
        expect { subject.send :check_module_version! }.not_to raise_error
      end
    end

    context "when the vendored module is for another template" do
      before { write_manifest template: "oxenwagen" }

      it "aborts" do
        expect { subject.send :check_module_version! }.to raise_error SystemExit, /is a oxenwagen module, not workhorse/
      end
    end

    context "when the vendored module has no manifest" do
      it "aborts with the migration instructions" do
        expect { subject.send :check_module_version! }.to raise_error SystemExit, /no module\.yml.*To migrate production/m
      end
    end

    context "when main.tf references the module by git URL" do
      let(:module_block) do
        <<~HCL
          module workhorse {
            source = "github.com/tenforwardconsulting/terraform-subspace-workhorse?ref=v2.0.0"
          }
        HCL
      end

      it "aborts with the migration instructions" do
        expect { subject.send :check_module_version! }.to raise_error SystemExit, /no module\.yml.*To migrate production/m
      end
    end

    context "with a repo/ref manifest" do
      before do
        FileUtils.mkdir_p module_dir
        File.write File.join(module_dir, "module.yml"), YAML.dump(
          "template" => "workhorse",
          "repo" => "github.com/tenforwardconsulting/terraform-subspace-workhorse",
          "ref" => "v2.0.0"
        )
      end

      it "aborts saying it predates per-file module management" do
        expect { subject.send :check_module_version! }.to raise_error SystemExit, /predates per-file module management/
      end
    end
  end

  describe "#check_module_files!" do
    let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

    before do
      fake_bundled_module!
      vendor_module!
    end

    context "with every file managed" do
      it "returns without aborting" do
        expect { subject.send :check_module_files! }.not_to raise_error
      end
    end

    context "with a managed file edited" do
      before { File.write File.join(module_dir, "a.tf"), "edit\n" }

      it "aborts with the --own fix" do
        expect { subject.send :check_module_files! }.to raise_error SystemExit, /--own FILE/
      end

      it "prints the table first" do
        expect { subject.send :check_module_files! }.to raise_error SystemExit

        expect(subject).to have_received(:say).with("  #{"a.tf".ljust 28} #{"drifted".ljust 24} restore it, or --own a.tf")
      end
    end

    context "with only owned_upstream_changed and upstream_added files" do
      before do
        write_files_manifest "a.tf" => { "base" => sha("a\n"), "owned" => true }, "b.tf" => { "base" => sha("b\n") }
        File.write "bundled/a.tf", "a2\n"
        File.write "bundled/c.tf", "c\n"
      end

      it "returns without aborting" do
        expect { subject.send :check_module_files! }.not_to raise_error
      end
    end
  end

  describe "#module_files_table" do
    let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

    before do
      fake_bundled_module!
      vendor_module!
      write_files_manifest "a.tf" => { "base" => sha("a\n"), "owned" => true }, "b.tf" => { "base" => sha("b\n") }
    end

    context "with a managed, an owned_upstream_changed and an upstream_added file" do
      before do
        File.write "bundled/a.tf", "a2\n"
        File.write "bundled/c.tf", "c\n"
      end

      it "lists a header and one row per file with its status and note" do
        expect(subject.send(:module_files_table)).to eq [
          "Module files (config/subspace/terraform/production/modules/workhorse):",
          "  #{"a.tf".ljust 28} #{"owned_upstream_changed".ljust 24} --revendor shows the change; --own a.tf once it's brought across",
          "  #{"b.tf".ljust 28} managed",
          "  #{"c.tf".ljust 28} #{"upstream_added".ljust 24} copy it in to take it, or --own c.tf to decline it",
        ]
      end
    end

    context "with an owned file deleted from disk" do
      before { FileUtils.rm File.join(module_dir, "a.tf") }

      it "notes an owned file with no file on disk" do
        expect(subject.send(:module_files_table)[1]).to eq "  #{"a.tf".ljust 28} #{"owned".ljust 24} no file"
      end
    end
  end

  describe "#check_module_variables!" do
    let(:variables) { %w[instances active_instance allow_instance_ssh] }

    before do
      FileUtils.mkdir_p module_dir
      File.write File.join(module_dir, "variables.tf"), variables.map { |name| %(variable "#{name}" {}\n) }.join
    end

    context "with a vendored module that declares every variable" do
      let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

      it "returns without aborting" do
        expect { subject.send :check_module_variables! }.not_to raise_error
      end

      context "but is missing one" do
        let(:variables) { %w[instances active_instance] }

        before do
          File.write File.join(module_dir, "module.yml"), YAML.dump("template" => "workhorse", "version" => Subspace::VERSION)
        end

        it "aborts naming it" do
          expect { subject.send :check_module_variables! }.to raise_error SystemExit, /does not declare allow_instance_ssh/
        end
      end
    end

    context "with a module terraform init downloaded" do
      let(:module_dir) { "config/subspace/terraform/production/.terraform/modules/workhorse" }

      it "reads that one" do
        expect { subject.send :check_module_variables! }.not_to raise_error
      end
    end

    context "with no module on disk" do
      let(:module_dir) { "tmp/elsewhere" }

      it "aborts asking for terraform init" do
        expect { subject.send :check_module_variables! }.to raise_error SystemExit, /Run `terraform init`/
      end
    end
  end

  describe "#check_instance_ssh!" do
    context "with no upgrade in progress" do
      it "aborts while the servers can ssh to each other" do
        expect { subject.send :check_instance_ssh! }.to raise_error SystemExit, /only be open from --launch until --finalize/
      end
    end

    %w[launching launched prepared copied cutting_over cutover stopping stopped aborting].each do |phase|
      context "when #{phase}" do
        before { Subspace::Upgrade::State.create("production", "phase" => phase).save }

        it "lets the servers ssh to each other" do
          expect { subject.send :check_instance_ssh! }.not_to raise_error
        end
      end
    end

    %w[initialized finalizing finalized].each do |phase|
      context "when #{phase}" do
        before { Subspace::Upgrade::State.create("production", "phase" => phase).save }

        it "aborts while the servers can ssh to each other" do
          expect { subject.send :check_instance_ssh! }.to raise_error SystemExit
        end
      end
    end
  end

  describe "#check_subspace_key!" do
    let(:terraform) { instance_double Subspace::Upgrade::Terraform, key_pair_public_key: authorized }
    let(:pem) { "config/subspace/subspace.pem" }

    before do
      system "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "pem", "-f", pem, exception: true
      allow(subject).to receive(:terraform).and_return terraform
    end

    context "when state holds the pem's public key" do
      let(:authorized) { File.read("#{pem}.pub").sub("pem", "another comment") }

      it "returns without aborting" do
        expect { subject.send :check_subspace_key! }.not_to raise_error
      end
    end

    context "when state holds a different key" do
      let(:authorized) do
        system "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", "other", exception: true
        File.read "other.pub"
      end

      it "aborts with how to fix it" do
        expect { subject.send :check_subspace_key! }.to raise_error SystemExit, /not the public half.*ssh-keygen -y/m
      end
    end

    context "when the pem has a passphrase" do
      let(:authorized) { File.read "#{pem}.pub" }

      before { system "ssh-keygen", "-q", "-p", "-P", "", "-N", "secret", "-f", pem, exception: true }

      # Without -P, ssh-keygen asks for the passphrase on the terminal, so stub that run.
      before do
        allow(Open3).to receive(:capture3).and_call_original
        allow(Open3).to receive(:capture3).with("ssh-keygen", "-y", "-f", pem).and_return prompted
      end

      context "and the user enters it" do
        let(:prompted) { [authorized, "", instance_double(Process::Status, success?: true)] }

        it "lets ssh-keygen ask for it" do
          expect { subject.send :check_subspace_key! }.not_to raise_error
        end
      end

      context "and the user gets it wrong" do
        let(:prompted) { ["", "incorrect passphrase supplied to decrypt private key\n", instance_double(Process::Status, success?: false)] }

        it "aborts with ssh-keygen's reason" do
          expect { subject.send :check_subspace_key! }.to raise_error SystemExit, /Could not read a public key from #{pem}: incorrect passphrase/
        end
      end
    end

    context "when state has no key pair" do
      let(:authorized) { nil }

      it "aborts" do
        expect { subject.send :check_subspace_key! }.to raise_error SystemExit, /No aws_key_pair/
      end
    end
  end

  describe "#check_state_fingerprint!" do
    let(:terraform) { instance_double Subspace::Upgrade::Terraform, state_list: addresses }

    before { allow(subject).to receive(:terraform).and_return terraform }

    context "with keyed instance slots" do
      let(:addresses) { [%(module.workhorse.aws_instance.single["1"]), "module.workhorse.aws_eip.single"] }

      it "returns without aborting" do
        expect { subject.send :check_state_fingerprint! }.not_to raise_error
      end
    end

    context "with an unkeyed instance" do
      let(:addresses) { ["module.workhorse.aws_instance.single", "module.workhorse.aws_eip.single"] }

      it "aborts with the migration instructions" do
        expect { subject.send :check_state_fingerprint! }.to raise_error SystemExit, /unkeyed aws_instance\.single.*To migrate production/m
      end
    end

    context "with a count-indexed instance" do
      let(:addresses) { ["module.workhorse.aws_instance.single[0]", "module.workhorse.aws_eip.single"] }

      it "aborts with the migration instructions" do
        expect { subject.send :check_state_fingerprint! }.to raise_error SystemExit, /unkeyed aws_instance\.single/
      end
    end

    context "with a resource another template uses" do
      let(:addresses) { [%(module.workhorse.aws_instance.single["1"]), "module.workhorse.aws_lb.web"] }

      it "aborts naming it" do
        expect { subject.send :check_state_fingerprint! }.to raise_error SystemExit, /present but forbidden: aws_lb/
      end
    end

    context "without an instance" do
      let(:addresses) { ["module.workhorse.aws_eip.single"] }

      it "aborts naming it" do
        expect { subject.send :check_state_fingerprint! }.to raise_error SystemExit, /expected but missing:  aws_instance\.single/
      end
    end

    context "with no state" do
      let(:addresses) { [] }

      it "aborts" do
        expect { subject.send :check_state_fingerprint! }.to raise_error SystemExit, /Has it been applied\?/
      end
    end
  end

  describe "#check_clean_plan!" do
    let(:terraform) { instance_double Subspace::Upgrade::Terraform, plan_exit_status: status }

    before { allow(subject).to receive(:terraform).and_return terraform }

    context "when the plan is empty" do
      let(:status) { 0 }

      it "returns without aborting" do
        expect { subject.send :check_clean_plan! }.not_to raise_error
      end
    end

    context "when the plan has changes" do
      let(:status) { 2 }

      it "aborts" do
        expect { subject.send :check_clean_plan! }.to raise_error SystemExit, /is not empty/
      end
    end

    context "when terraform plan fails" do
      let(:status) { 1 }

      it "aborts with the exit status" do
        expect { subject.send :check_clean_plan! }.to raise_error SystemExit, /failed \(exit 1\)/
      end
    end
  end

  describe "#fail_check" do
    it "aborts with the message boxed like the next step" do
      expect { subject.fail_check "Something is wrong.\n" }.to raise_error(SystemExit) { |error|
        expect(error.message).to match(/━━ subspace upgrade · production · check failed ━+.*\nSomething is wrong\.\n.*━{80}/m)
      }
    end
  end

  describe "#check_tailscale!" do
    let(:roles) { "      - common\n      - tailscale\n" }
    let(:app1_address) { "100.67.24.117" }

    before do
      File.write "config/subspace/production.yml", "---\n- hosts: production\n  roles:\n#{roles}"
      File.write "config/subspace/inventory.yml", <<~YML
        all:
          hosts:
            production-app1:
              ansible_host: #{app1_address}
            staging-app1:
              ansible_host: 203.0.113.7
          children:
            production:
              hosts:
                production-app1:
            staging:
              hosts:
                staging-app1:
      YML
    end

    it "returns when every server in the environment is on the tailnet" do
      expect { subject.send :check_tailscale! }.not_to raise_error
    end

    context "when the playbook names the tailscale role with role:" do
      let(:roles) { "      - common\n      - role: tailscale\n" }

      it "returns" do
        expect { subject.send :check_tailscale! }.not_to raise_error
      end
    end

    context "when the playbook does not include the tailscale role" do
      let(:roles) { "      - common\n" }

      it "aborts" do
        expect { subject.send :check_tailscale! }.to raise_error SystemExit, /does not include the tailscale role/
      end
    end

    context "when a server is addressed by its public IP" do
      let(:app1_address) { "203.0.113.1" }

      it "aborts naming it" do
        expect { subject.send :check_tailscale! }.to raise_error SystemExit, /production-app1 is not addressed by tailscale IP/
      end
    end
  end

  describe "#check_remote_storage!" do
    before do
      allow(subject).to receive(:playbook).and_return true
      FileUtils.mkdir_p "config/environments"
      File.write "config/environments/production.rb", "  config.active_storage.service = :#{service}\n"
      File.write "config/storage.yml", <<~YAML
        local:
          service: Disk
          root: <%= Rails.root.join("storage") %>

        amazon:
          service: S3
          bucket: <%= ENV["BUCKET"] %>
      YAML
    end

    context "when the environment uses a Disk service" do
      let(:service) { "local" }

      it "aborts" do
        expect { subject.send :check_remote_storage! }.to raise_error SystemExit, /local disk \(:local\)/
      end
    end

    context "when the environment uses S3" do
      let(:service) { "amazon" }

      it "returns without aborting" do
        expect { subject.send :check_remote_storage! }.not_to raise_error
      end
    end

    context "without active storage" do
      let(:service) { "local" }

      before { File.delete "config/storage.yml" }

      it "returns without aborting" do
        expect { subject.send :check_remote_storage! }.not_to raise_error
      end
    end
  end

  describe "#assert_clean_git_tree!" do
    before do
      system "git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", exception: true
    end

    context "when only the upgrade state file has changed" do
      before { File.write "config/subspace/terraform/production/upgrade.yml", "phase: initialized\n" }

      it "returns without aborting" do
        expect { subject.send :assert_clean_git_tree! }.not_to raise_error
      end
    end

    context "when main.tf has changed" do
      before { File.write "config/subspace/terraform/production/main.tf", "#{main_tf}\n# edited\n" }

      it "aborts" do
        expect { subject.send :assert_clean_git_tree! }.to raise_error SystemExit, /working tree is dirty/
      end
    end
  end

  describe "#update_gitignore!" do
    let(:path) { "config/subspace/terraform/.gitignore" }

    context "when the project predates the upgrade entries" do
      before { File.write path, "credentials.auto.tfvars\n.subspace-tf-modules\n" }

      it "appends only the missing entries" do
        subject.send :update_gitignore!

        expect(File.read(path)).to eq "credentials.auto.tfvars\n.subspace-tf-modules\nsubspace-upgrade.tfplan\n"
      end
    end

    context "when it already has every entry" do
      before { File.write path, "credentials.auto.tfvars\n.subspace-tf-modules\nsubspace-upgrade.tfplan\n# local\n" }

      it "leaves it alone" do
        expect { subject.send :update_gitignore! }.not_to(change { File.read path })
      end
    end
  end

  describe "#revendor" do
    let(:module_block) do
      <<~HCL
        module workhorse {
          source = "github.com/tenforwardconsulting/terraform-subspace-workhorse?ref=v1.0.0"
          instance_hostname = "production-app1"
        }
      HCL
    end

    let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }

    it "points main.tf at the vendored module" do
      subject.revendor

      expect(File.read("config/subspace/terraform/production/main.tf")).to include 'source = "./modules/workhorse"'
    end

    it "copies the bundled module with a manifest", :aggregate_failures do
      subject.revendor

      expect(File.read(File.join(module_dir, "main.tf"))).to eq File.read(File.expand_path("../../terraform/modules/workhorse/main.tf", __dir__))
      expect(Subspace::Upgrade::ModuleManifest.read(module_dir)["version"]).to eq Subspace::VERSION
    end

    it "prints the migration instructions" do
      subject.revendor

      expect(subject).to have_received(:say).with(/To migrate production/)
    end

    context "when the vendored module was edited since it was vendored" do
      before do
        FileUtils.mkdir_p File.dirname(module_dir)
        Subspace::Upgrade::ModuleManifest.vendor "workhorse", module_dir
        File.write File.join(module_dir, "variables.tf"), File.read(File.join(module_dir, "variables.tf")) + "# local\n"
      end

      it "aborts with the --own fix and leaves the file in place", :aggregate_failures do
        expect { subject.revendor }.to raise_error SystemExit, /--own FILE/
        expect(File.read(File.join(module_dir, "variables.tf"))).to end_with "# local\n"
      end
    end

    context "when an upgrade is under way" do
      before { Subspace::Upgrade::State.create("production", "phase" => "launched").save }

      it "aborts without touching the module", :aggregate_failures do
        expect { subject.revendor }.to raise_error SystemExit, /under way.*--abort/
        expect(File.read("config/subspace/terraform/production/main.tf")).to include "?ref=v1.0.0"
      end
    end

    context "when an untouched module is already vendored" do
      before do
        FileUtils.mkdir_p File.dirname(module_dir)
        Subspace::Upgrade::ModuleManifest.vendor "workhorse", module_dir
      end

      it "updates it in place without a .bak", :aggregate_failures do
        subject.revendor

        expect(Dir.exist?("#{module_dir}.bak")).to be false
        expect(Subspace::Upgrade::ModuleManifest.statuses("workhorse", module_dir).values.uniq).to eq [:managed]
      end

      it "does not print the migration instructions" do
        subject.revendor

        expect(subject).not_to have_received(:say).with(/To migrate production/)
      end
    end

    context "with a repo/ref manifest" do
      before do
        FileUtils.mkdir_p module_dir
        File.write File.join(module_dir, "module.yml"), YAML.dump(
          "template" => "workhorse",
          "repo" => "github.com/tenforwardconsulting/terraform-subspace-workhorse",
          "ref" => "v2.0.0"
        )
      end

      it "aborts saying it predates per-file module management" do
        expect { subject.revendor }.to raise_error SystemExit, /predates per-file module management/
      end
    end

    context "with a module directory but no manifest" do
      before do
        FileUtils.mkdir_p module_dir
        File.write File.join(module_dir, "main.tf"), "# mine\n"
      end

      it "aborts without touching it", :aggregate_failures do
        expect { subject.revendor }.to raise_error SystemExit, /has no module\.yml/
        expect(File.read(File.join(module_dir, "main.tf"))).to eq "# mine\n"
      end
    end

    context "when the gem's module changed since it was vendored" do
      before do
        fake_bundled_module!
        vendor_module!
      end

      context "with a managed file changed upstream" do
        before do
          write_files_manifest({ "a.tf" => { "base" => sha("a\n") }, "b.tf" => { "base" => sha("b\n") } }, "3.0.0")
          File.write "bundled/a.tf", "a2\n"
        end

        it "overwrites it and records the new base", :aggregate_failures do
          subject.revendor

          expect(File.read(File.join(module_dir, "a.tf"))).to eq "a2\n"
          expect(module_files["a.tf"]).to eq({ "base" => sha("a2\n") })
          expect(Subspace::Upgrade::ModuleManifest.read(module_dir)["version"]).to eq Subspace::VERSION
        end

        it "says it updated the file" do
          subject.revendor

          expect(subject).to have_received(:say).with("  updated a.tf")
        end
      end

      context "with an owned file changed upstream" do
        before do
          write_files_manifest "a.tf" => { "base" => sha("a\n"), "owned" => true }, "b.tf" => { "base" => sha("b\n") }
          File.write File.join(module_dir, "a.tf"), "mine\n"
          File.write "bundled/a.tf", "a2\n"
          allow(Subspace::Upgrade::ModuleHistory).to receive(:content).with("workhorse", sha("a\n")).and_return "a\n"
        end

        it "keeps the project's file" do
          subject.revendor

          expect(File.read(File.join(module_dir, "a.tf"))).to eq "mine\n"
        end

        it "prints a unified diff from its base to the gem's copy" do
          subject.revendor

          expect(subject).to have_received(:say).with("--- a/a.tf\n+++ b/a.tf\n@@ -1 +1 @@\n-a\n+a2\n")
        end

        it "keeps the old base" do
          subject.revendor

          expect(module_files["a.tf"]).to eq({ "base" => sha("a\n"), "owned" => true })
        end
      end

      context "with an owned file whose base is not in the history" do
        before do
          write_files_manifest "a.tf" => { "base" => sha("a\n"), "owned" => true }, "b.tf" => { "base" => sha("b\n") }
          File.write "bundled/a.tf", "a2\n"
          allow(Subspace::Upgrade::ModuleHistory).to receive(:content).and_return nil
        end

        it "aborts naming the sha" do
          expect { subject.revendor }.to raise_error SystemExit, /#{sha("a\n")}/
        end
      end

      context "with an owned file the gem dropped" do
        before do
          write_files_manifest "a.tf" => { "base" => sha("a\n"), "owned" => true }, "b.tf" => { "base" => sha("b\n") }
          FileUtils.rm "bundled/a.tf"
          allow(Subspace::Upgrade::ModuleHistory).to receive(:content).with("workhorse", sha("a\n")).and_return "a\n"
        end

        it "diffs it against nothing" do
          subject.revendor

          expect(subject).to have_received(:say).with("--- a/a.tf\n+++ b/a.tf\n@@ -1 +0,0 @@\n-a\n")
        end
      end

      context "with an owned file the project added that the gem now ships" do
        before do
          write_files_manifest "a.tf" => { "base" => sha("a\n") }, "b.tf" => { "base" => sha("b\n") }, "c.tf" => { "owned" => true }
          File.write File.join(module_dir, "c.tf"), "mine\n"
          File.write "bundled/c.tf", "c\n"
        end

        it "diffs it against nothing" do
          subject.revendor

          expect(subject).to have_received(:say).with("--- a/c.tf\n+++ b/c.tf\n@@ -0,0 +1 @@\n+c\n")
        end
      end

      context "with a file the gem added" do
        before { File.write "bundled/c.tf", "c\n" }

        it "leaves it out and reports it", :aggregate_failures do
          subject.revendor

          expect(File.exist?(File.join(module_dir, "c.tf"))).to be false
          expect(subject).to have_received(:say).with("  #{"c.tf".ljust 28} #{"upstream_added".ljust 24} copy it in to take it, or --own c.tf to decline it")
        end
      end

      context "with a managed file the gem removed" do
        before { FileUtils.rm "bundled/a.tf" }

        it "keeps it and reports it", :aggregate_failures do
          subject.revendor

          expect(File.exist?(File.join(module_dir, "a.tf"))).to be true
          expect(subject).to have_received(:say).with("  #{"a.tf".ljust 28} #{"upstream_removed".ljust 24} delete it to drop it, or --own a.tf to keep it")
        end
      end

      context "with a gem-added file copied in" do
        before do
          File.write "bundled/c.tf", "c\n"
          File.write File.join(module_dir, "c.tf"), "c\n"
        end

        it "records it as managed without saying it updated it", :aggregate_failures do
          subject.revendor

          expect(module_files["c.tf"]).to eq({ "base" => sha("c\n") })
          expect(subject).not_to have_received(:say).with("  updated c.tf")
        end
      end

      context "with a managed file the gem removed and the project deleted" do
        before do
          FileUtils.rm "bundled/a.tf"
          FileUtils.rm File.join(module_dir, "a.tf")
        end

        it "drops it from the manifest" do
          subject.revendor

          expect(module_files).not_to have_key "a.tf"
        end
      end

      context "with a checksums manifest" do
        before do
          File.write File.join(module_dir, "module.yml"), YAML.dump(
            "template" => "workhorse", "version" => Subspace::VERSION,
            "checksums" => { "a.tf" => sha("a\n"), "b.tf" => sha("b\n") }
          )
        end

        it "rewrites it in the files format", :aggregate_failures do
          subject.revendor

          raw = YAML.load_file File.join(module_dir, "module.yml")
          expect(raw).to have_key "files"
          expect(raw).not_to have_key "checksums"
        end
      end
    end
  end

  describe "#own" do
    let(:module_dir) { "config/subspace/terraform/production/modules/workhorse" }
    let(:file) { "a.tf" }
    let(:options) { double own: file }

    before do
      fake_bundled_module!
      vendor_module!
    end

    context "with a managed file" do
      it "marks it owned and keeps its base" do
        subject.own

        expect(module_files["a.tf"]).to eq({ "base" => sha("a\n"), "owned" => true })
      end
    end

    context "with a managed file the gem changed since it was vendored" do
      before { File.write "bundled/a.tf", "a2\n" }

      it "says it is owned_upstream_changed" do
        subject.own

        expect(subject).to have_received(:say).with("a.tf is owned_upstream_changed.")
      end
    end

    context "with an owned file the gem changed" do
      before do
        write_files_manifest "a.tf" => { "base" => sha("a\n"), "owned" => true }, "b.tf" => { "base" => sha("b\n") }
        File.write "bundled/a.tf", "a2\n"
      end

      it "moves its base to the gem's copy" do
        subject.own

        expect(module_files["a.tf"]).to eq({ "base" => sha("a2\n"), "owned" => true })
      end
    end

    context "with an owned file the gem dropped" do
      before do
        write_files_manifest "a.tf" => { "base" => sha("a\n"), "owned" => true }, "b.tf" => { "base" => sha("b\n") }
        FileUtils.rm "bundled/a.tf"
      end

      it "drops its base" do
        subject.own

        expect(module_files["a.tf"]).to eq({ "owned" => true })
      end
    end

    context "with a file the gem added" do
      let(:file) { "c.tf" }

      before { File.write "bundled/c.tf", "c\n" }

      it "records the gem's sha without copying it", :aggregate_failures do
        subject.own

        expect(module_files["c.tf"]).to eq({ "base" => sha("c\n"), "owned" => true })
        expect(File.exist?(File.join(module_dir, "c.tf"))).to be false
      end
    end

    context "with a file only on disk" do
      let(:file) { "c.tf" }

      before { File.write File.join(module_dir, "c.tf"), "c\n" }

      it "marks it owned with no base" do
        subject.own

        expect(module_files["c.tf"]).to eq({ "owned" => true })
      end
    end

    context "with a file nowhere" do
      let(:file) { "z.tf" }

      it "aborts and leaves the manifest alone", :aggregate_failures do
        expect { subject.own }.to raise_error SystemExit, /is not in/
        expect(Subspace::Upgrade::ModuleManifest.read(module_dir)).to eq({
          "template" => "workhorse",
          "version" => Subspace::VERSION,
          "files" => { "a.tf" => { "base" => sha("a\n") }, "b.tf" => { "base" => sha("b\n") } }
        })
      end
    end

    context "with another file drifted" do
      before { File.write File.join(module_dir, "b.tf"), "edit\n" }

      it "still owns the file", :aggregate_failures do
        expect { subject.own }.not_to raise_error
        expect(module_files["a.tf"]).to eq({ "base" => sha("a\n"), "owned" => true })
      end
    end

    context "during an upgrade" do
      before { Subspace::Upgrade::State.create("production", "phase" => "launched").save }

      it "still owns the file", :aggregate_failures do
        expect { subject.own }.not_to raise_error
        expect(module_files["a.tf"]).to eq({ "base" => sha("a\n"), "owned" => true })
      end
    end

    context "with a manifest from an older subspace" do
      before { write_files_manifest({ "a.tf" => { "base" => sha("a\n") }, "b.tf" => { "base" => sha("b\n") } }, "3.0.0") }

      it "keeps the manifest's version" do
        subject.own

        expect(Subspace::Upgrade::ModuleManifest.read(module_dir)["version"]).to eq "3.0.0"
      end
    end
  end

  describe "the shipped workhorse template" do
    let(:template) do
      File.read File.expand_path("../../template/subspace/terraform/template/main-workhorse.tf.erb", __dir__)
    end

    it "re-exports every required root output", :aggregate_failures do
      described_class::REQUIRED_ROOT_OUTPUTS.each do |name|
        expect(template).to match(/^output\s+"#{name}"\s*\{/)
      end
    end
  end

  describe "the bundled workhorse module" do
    let(:sources) { Dir[File.expand_path("../../terraform/modules/workhorse/*.tf", __dir__)].map { |file| File.read file }.join }

    it "declares every required module variable", :aggregate_failures do
      described_class::REQUIRED_MODULE_VARIABLES.each do |name|
        expect(sources).to match(/^variable\s+"?#{name}"?\s/)
      end
    end

    it "outputs everything the root re-exports", :aggregate_failures do
      described_class::REQUIRED_ROOT_OUTPUTS.each do |name|
        expect(sources).to match(/^output\s+"#{name}"\s*\{/)
      end
    end
  end

  describe "#playbook" do
    before { allow(subject).to receive(:ansible_playbook) }

    it "limits the run to the host it asserts against" do
      subject.send :playbook, "upgrade_verify", "production-app2", upgrade_host: "production-app2"

      expect(subject).to have_received(:ansible_playbook).with(
        %r{ansible/playbooks/upgrade_verify\.yml\z},
        "--limit", "production-app2",
        "-e", '{"upgrade_host":"production-app2"}'
      )
    end

    context "with several hosts" do
      it "joins them into one limit" do
        subject.send :playbook, "upgrade_verify", %w[production-app1 production-app2], a: "b"

        expect(subject).to have_received(:ansible_playbook).with(
          anything,
          "--limit", "production-app1,production-app2",
          "-e", '{"a":"b"}'
        )
      end
    end
  end
end
