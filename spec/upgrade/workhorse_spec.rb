require 'spec_helper'
require 'subspace/upgrade'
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

  let(:main_tf) do
    <<~HCL
      module workhorse {
        source = "./modules/workhorse"
        aws_region = "us-west-2"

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
        allow_instance_ssh = false
      }
    HCL
  end

  let(:options) { double }
  let(:roles) { "      - postgresql\n" }

  subject { described_class.new "production", options }

  before do
    File.write "config/subspace/terraform/production/main.tf", main_tf
    File.write "config/subspace/production.yml", "---\n- hosts: production\n  roles:\n#{roles}"
    Subspace::Upgrade::State.create("production",
      "template" => "workhorse",
      "phase" => "prepared",
      "from_hostname" => "production-app1",
      "to_hostname" => "production-app2").save

    allow(subject).to receive(:say)
    allow(subject).to receive(:ask).and_return "y"
    allow(subject).to receive(:check!)
    allow(subject).to receive(:verify_deployed!)
    allow(subject).to receive(:record_site_response!)
    allow(subject).to receive(:maintenance_mode!)
    allow(subject).to receive(:verify_maintenance_page!)
    allow(subject).to receive(:stop_application!)
    allow(subject).to receive(:stop_workers!)
    allow(subject).to receive(:open_instance_ssh!)
    allow(subject).to receive(:close_instance_ssh)
    allow(subject).to receive(:check_db_copy!)
    allow(subject).to receive(:check_same_release!)
    allow(subject).to receive(:db_copy!)
    allow(subject).to receive(:next_step_for)
    allow(subject).to receive(:record_worker_units!)
    allow(subject).to receive(:warn_missing_workers!)
  end

  def reread_phase
    Subspace::Upgrade::State.read("production").phase
  end

  describe "#copy_letsencrypt!" do
    let(:archive) { File.expand_path "tmp/subspace/production-letsencrypt.tar.gz" }

    before do
      allow(subject).to receive(:playbook) do
        FileUtils.touch archive
        true
      end
    end

    it "limits each run to the one host it acts on" do
      subject.send :copy_letsencrypt!

      expect(subject).to have_received(:playbook).with(
        "upgrade_fetch_letsencrypt",
        "production-app1",
        upgrade_host: "production-app1",
        letsencrypt_archive: archive
      )
      expect(subject).to have_received(:playbook).with(
        "upgrade_push_letsencrypt",
        "production-app2",
        upgrade_host: "production-app2",
        letsencrypt_archive: archive
      )
    end

    it "does not push when the fetch fails" do
      allow(subject).to receive(:playbook).and_return(false)

      expect { subject.send :copy_letsencrypt! }.to raise_error(SystemExit)
      expect(subject).not_to have_received(:playbook).with("upgrade_push_letsencrypt", any_args)
    end

    it "does not leave the private keys on this machine" do
      subject.send :copy_letsencrypt!

      expect(File).not_to exist archive
    end
  end

  describe "#migrate" do
    it "tells the operator workhorse migrates by hand" do
      expect { subject.migrate }.to raise_error SystemExit, /migrate by hand.*To migrate production/m
    end
  end

  describe "#migration_instructions" do
    let(:instructions) { subject.send(:migration_instructions) }

    it "tells the operator to upgrade providers on init" do
      expect(instructions).to include "terraform init -upgrade"
    end

    it "doesn't promise a .bak" do
      expect(instructions).not_to include ".bak"
    end
  end

  describe "#stop" do
    before do
      Subspace::Upgrade::State.read("production").tap do |state|
        state["phase"] = "cutover"
        state["from_slot"] = "1"
      end.save
      allow(subject).to receive(:from_instance_id).and_return "i-0app1"
      allow(subject).to receive(:backup_database!)
      allow(Subspace::Ec2).to receive(:stop_instances)
      allow(subject).to receive(:terraform).and_return terraform
    end

    let(:terraform) { double refresh_state: nil }

    it "refreshes the state before checking for a clean plan" do
      subject.stop

      expect(terraform).to have_received(:refresh_state).ordered
      expect(subject).to have_received(:check!).with(no_args).ordered
    end

    it "dumps the old server's database, then stops it and records stopped", :aggregate_failures do
      subject.stop

      expect(subject).to have_received(:backup_database!).with("production-app1").ordered
      expect(Subspace::Ec2).to have_received(:stop_instances)
        .with(["i-0app1"], profile: a_string_starting_with("subspace-"), region: "us-west-2").ordered
      expect(reread_phase).to eq "stopped"
    end

    it "warns about missing workers before asking", :aggregate_failures do
      subject.stop

      expect(subject).to have_received(:warn_missing_workers!).ordered
      expect(subject).to have_received(:ask).with("Continue? [no] ").ordered
    end

    it "names the old server's instance before asking", :aggregate_failures do
      subject.stop

      expect(subject).to have_received(:say)
        .with("This dumps production-app1's database, then stops production-app1 (i-0app1) without").ordered
      expect(subject).to have_received(:ask).ordered
    end

    it "says nothing about redis" do
      subject.stop

      expect(subject).not_to have_received(:say).with(a_string_matching(/Redis is not copied/))
    end

    context "when the server runs redis" do
      let(:roles) { "      - postgresql\n      - redis\n" }

      it "warns that jobs left in the old server's redis are lost, before asking", :aggregate_failures do
        subject.stop

        expect(subject).to have_received(:say)
          .with(a_string_matching(/Jobs still queued, scheduled or retrying\s+in redis on production-app1/)).ordered
        expect(subject).to have_received(:ask).ordered
      end
    end

    context "when the operator does not confirm" do
      before { allow(subject).to receive(:ask).and_return "" }

      it "dumps and stops nothing", :aggregate_failures do
        expect { subject.stop }.to raise_error SystemExit, /Aborted/
        expect(subject).not_to have_received :backup_database!
        expect(Subspace::Ec2).not_to have_received :stop_instances
        expect(reread_phase).to eq "cutover"
      end
    end

    context "when the backup fails" do
      before { allow(subject).to receive(:backup_database!) { abort "empty" } }

      it "does not stop the old server", :aggregate_failures do
        expect { subject.stop }.to raise_error SystemExit
        expect(Subspace::Ec2).not_to have_received :stop_instances
        expect(reread_phase).to eq "cutover"
      end
    end

    context "when stopping the instance fails" do
      before { allow(Subspace::Ec2).to receive(:stop_instances) { abort "stop failed" } }

      it "records that the dump was taken", :aggregate_failures do
        expect { subject.stop }.to raise_error SystemExit
        expect(subject).to have_received :backup_database!
        expect(reread_phase).to eq "stopping"
      end
    end

    context "when a previous stop did not finish" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "stopping" }.save }

      it "only stops the old server", :aggregate_failures do
        subject.stop

        expect(subject).to have_received(:check!).with(clean_plan: false)
        expect(terraform).not_to have_received :refresh_state
        expect(subject).not_to have_received :warn_missing_workers!
        expect(subject).not_to have_received :ask
        expect(subject).not_to have_received :backup_database!
        expect(Subspace::Ec2).to have_received(:stop_instances)
          .with(["i-0app1"], profile: a_string_starting_with("subspace-"), region: "us-west-2")
        expect(reread_phase).to eq "stopped"
      end
    end

    context "before the cutover" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "copied" }.save }

      it "refuses", :aggregate_failures do
        expect { subject.stop }.to raise_error SystemExit, /requires cutover/
        expect(subject).not_to have_received :backup_database!
      end
    end
  end

  describe "#launch" do
    let(:options) { double ami: "ami-0new", ubuntu_release: "noble" }

    let(:main_tf) do
      <<~HCL
        module workhorse {
          source = "./modules/workhorse"
          aws_region = "us-west-2"

          instances = {
            "1" = {
              hostname      = "production-app1"
              ami           = "ami-0abc"
              instance_type = "t3.medium"
              volume_size   = 20
            }
          }
          active_instance = "1"
          allow_instance_ssh = false
        }
      HCL
    end

    before do
      Subspace::Upgrade::State.create("production", "template" => "workhorse", "phase" => "initialized").save
      allow(subject).to receive(:check_subspace_key!)
      allow(subject).to receive(:assert_clean_git_tree!)
      allow(subject).to receive(:confirm_database_backup!)
      allow(subject).to receive(:apply!)
      allow(subject).to receive(:update_inventory!)
      allow(subject).to receive(:add_to_group!)
    end

    it "records launching before terraform creates the new slot", :aggregate_failures do
      subject.launch

      expect(subject).to have_received(:check_subspace_key!)
      expect(subject).to have_received(:apply!).with({
        %(module.workhorse.aws_instance.single["2"]) => ["create"],
        "module.workhorse.aws_security_group.single" => ["update"]
      }, starting: "launching")
      expect(reread_phase).to eq "launched"
    end

    it "checks the git tree and subspace key before the terraform checks" do
      expect(subject).to receive(:assert_clean_git_tree!).ordered
      expect(subject).to receive(:check_subspace_key!).ordered
      expect(subject).to receive(:check!).ordered

      subject.launch
    end

    it "opens ssh between the servers in the same apply, so copy_db does not have to" do
      subject.launch

      expect(subject.config.allow_instance_ssh).to eq true
    end

    it "adds the new slot with the old slot's size and the target ami" do
      subject.launch

      expect(subject.config.instances["2"]).to eq(
        "hostname" => %("production-app2"),
        "ami" => %("ami-0new"),
        "instance_type" => %("t3.medium"),
        "volume_size" => "20"
      )
    end

    it "records both slots before terraform runs", :aggregate_failures do
      subject.launch

      state = Subspace::Upgrade::State.read "production"
      expect(state["from_slot"]).to eq "1"
      expect(state["to_slot"]).to eq "2"
      expect(state["from_hostname"]).to eq "production-app1"
      expect(state["to_hostname"]).to eq "production-app2"
      expect(state["from_ami"]).to eq "ami-0abc"
      expect(state["to_ami"]).to eq "ami-0new"
      expect(state["ubuntu_release"]).to eq "noble"
    end

    context "when the slot keys have gaps" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"

            instances = {
              "3" = {
                hostname      = "production-app1"
                ami           = "ami-0abc"
                instance_type = "t3.medium"
                volume_size   = 20
              }
            }
            active_instance = "3"
            allow_instance_ssh = false
          }
        HCL
      end

      it "takes the slot after the highest key, and names the host from the active one", :aggregate_failures do
        subject.launch

        state = Subspace::Upgrade::State.read "production"
        expect(state["to_slot"]).to eq "4"
        expect(state["to_hostname"]).to eq "production-app2"
      end
    end

    context "when the next hostname is already taken" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"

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
            allow_instance_ssh = false
          }
        HCL
      end

      it "refuses before recording anything", :aggregate_failures do
        expect { subject.launch }.to raise_error SystemExit, /Could not derive a free hostname/
        expect(Subspace::Upgrade::State.read("production")["to_slot"]).to be_nil
        expect(subject).not_to have_received :apply!
      end
    end

    context "when the active hostname does not end in a number" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"

            instances = {
              "1" = {
                hostname      = "production-app"
                ami           = "ami-0abc"
                instance_type = "t3.medium"
                volume_size   = 20
              }
            }
            active_instance = "1"
            allow_instance_ssh = false
          }
        HCL
      end

      it "refuses" do
        expect { subject.launch }.to raise_error SystemExit, /Could not derive a free hostname/
      end
    end

    context "when the active hostname is interpolated" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"

            instances = {
              "1" = {
                hostname      = "${var.project_environment}-app1"
                ami           = "ami-0abc"
                instance_type = "t3.medium"
                volume_size   = 20
              }
            }
            active_instance = "1"
            allow_instance_ssh = false
          }
        HCL
      end

      it "refuses before recording anything", :aggregate_failures do
        expect { subject.launch }.to raise_error SystemExit, /hostname is '\$\{var.project_environment\}-app1'/
        expect(Subspace::Upgrade::State.read("production")["to_slot"]).to be_nil
        expect(subject).not_to have_received :apply!
      end
    end

    context "without --ami" do
      let(:options) { double ami: nil, ubuntu_release: "noble" }

      before do
        allow(subject).to receive(:project_name).and_return "test_project"
        allow(Subspace::Ami).to receive(:latest).and_return "ami-0latest"
      end

      it "launches the latest ami for the release", :aggregate_failures do
        subject.launch

        expect(Subspace::Ami).to have_received(:latest).with(release: "noble", profile: "subspace-test_project", region: "us-west-2")
        expect(Subspace::Upgrade::State.read("production")["to_ami"]).to eq "ami-0latest"
      end

      context "or --ubuntu-release" do
        let(:options) { double ami: nil, ubuntu_release: nil }

        it "refuses before recording anything", :aggregate_failures do
          expect { subject.launch }.to raise_error SystemExit, /--ubuntu-release/
          expect(Subspace::Upgrade::State.read("production")["to_slot"]).to be_nil
          expect(subject).not_to have_received :apply!
        end
      end
    end

    context "with --ami and no --ubuntu-release" do
      let(:options) { double ami: "ami-0new", ubuntu_release: nil }

      it "does not claim a release it cannot know", :aggregate_failures do
        subject.launch

        expect(Subspace::Upgrade::State.read("production")["ubuntu_release"]).to be_nil
        expect(Subspace::Upgrade::State.read("production")["to_ami"]).to eq "ami-0new"
      end
    end

    context "when a previous launch did not finish" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"

            instances = {
              "1" = {
                hostname      = "production-app1"
                ami           = "ami-0abc"
                instance_type = "t3.medium"
                volume_size   = 20
              }
              "2" = {
                hostname      = "production-app2"
                ami           = "ami-0new"
                instance_type = "t3.medium"
                volume_size   = 20
              }
            }
            active_instance = "1"
            allow_instance_ssh = false
          }
        HCL
      end

      before do
        Subspace::Upgrade::State.create("production",
          "template" => "workhorse",
          "phase" => "launching",
          "from_hostname" => "production-app1",
          "to_slot" => "2",
          "to_hostname" => "production-app2").save
      end

      it "finishes creating the slot it already picked", :aggregate_failures do
        subject.launch

        expect(subject).to have_received(:check!).with(clean_plan: false)
        expect(subject).not_to have_received :confirm_database_backup!
        expect(subject).not_to have_received :check_subspace_key!
        expect(subject).to have_received(:apply!).with({
          %(module.workhorse.aws_instance.single["2"]) => ["create"],
          "module.workhorse.aws_security_group.single" => ["update"]
        }, starting: "launching")
        expect(subject).to have_received(:add_to_group!).with("production-app2", "upgrade")
        expect(reread_phase).to eq "launched"
      end
    end
  end

  describe "#provision" do
    before do
      Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "launched" }.save
      allow(Subspace::Commands::Bootstrap).to receive(:new)
      allow(subject).to receive(:copy_letsencrypt!)
      allow(subject).to receive(:provision!)
      allow(subject).to receive(:copy_schema!)
      allow(subject).to receive(:mask_cron!)
      allow(subject).to receive(:join_tailnet!)
      allow(subject).to receive(:write_capistrano_stage!)
      allow(subject).to receive(:with_key_in_agent).and_yield
    end

    it "provisions, copies the schema and joins the tailnet with subspace.pem in the ssh agent", :aggregate_failures do
      in_agent = false
      allow(subject).to receive(:with_key_in_agent) { |&block| in_agent = true; block.call; in_agent = false }
      allow(subject).to receive(:provision!) { expect(in_agent).to be true }
      allow(subject).to receive(:copy_schema!) { expect(in_agent).to be true }
      allow(subject).to receive(:join_tailnet!) { expect(in_agent).to be true }

      subject.provision

      expect(subject).to have_received(:copy_schema!)
      expect(subject).to have_received(:join_tailnet!)
    end

    it "advances to prepared" do
      subject.provision

      expect(reread_phase).to eq "prepared"
    end

    it "masks cron on the new server once provisioned, so it does not run beside the old one", :aggregate_failures do
      subject.provision

      expect(subject).to have_received(:provision!).with("production-app2").ordered
      expect(subject).to have_received(:mask_cron!).with("production-app2").ordered
    end

    it "copies the old server's schema once provisioned, before masking cron", :aggregate_failures do
      subject.provision

      expect(subject).to have_received(:provision!).with("production-app2").ordered
      expect(subject).to have_received(:copy_schema!).with("production-app1", "production-app2").ordered
      expect(subject).to have_received(:mask_cron!).with("production-app2").ordered
    end

    it "opens ssh between the servers before copying the schema when it has been closed since --launch", :aggregate_failures do
      subject.provision

      expect(subject).to have_received(:open_instance_ssh!).ordered
      expect(subject).to have_received(:copy_schema!).ordered
    end

    context "when --launch left ssh between the servers open" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"
            aws_region = "us-west-2"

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

      it "copies the schema without an apply" do
        subject.provision

        expect(subject).not_to have_received :open_instance_ssh!
      end
    end

    it "joins the tailnet before writing the stage, so the stage gets the tailscale address", :aggregate_failures do
      subject.provision

      expect(subject).to have_received(:provision!).with("production-app2").ordered
      expect(subject).to have_received(:join_tailnet!).with("production-app2").ordered
      expect(subject).to have_received(:write_capistrano_stage!).ordered
    end

    context "when provisioning fails" do
      before { allow(subject).to receive(:provision!) { abort "Provisioning failed." } }

      it "stays launched, so it can be run again", :aggregate_failures do
        expect { subject.provision }.to raise_error SystemExit
        expect(reread_phase).to eq "launched"
      end
    end

    context "when the schema copy fails" do
      before { allow(subject).to receive(:copy_schema!) { abort "db_copy from production-app1 to production-app2 failed." } }

      it "stays launched, so it can be run again", :aggregate_failures do
        expect { subject.provision }.to raise_error SystemExit
        expect(reread_phase).to eq "launched"
      end
    end

    context "when already prepared" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "prepared" }.save }

      it "provisions and copies the schema again", :aggregate_failures do
        subject.provision

        expect(subject).to have_received(:provision!).with("production-app2")
        expect(subject).to have_received(:copy_schema!).with("production-app1", "production-app2")
      end
    end
  end

  describe "#copy_schema!" do
    it "copies with DbCopy in schema-only mode" do
      allow(Subspace::Commands::DbCopy).to receive(:new)

      subject.send :copy_schema!, "production-app1", "production-app2"

      expect(Subspace::Commands::DbCopy).to have_received(:new).with(["production-app1", "production-app2"], options, schema_only: true)
    end
  end

  describe "#write_capistrano_stage!" do
    let(:base_stage) do
      <<~RUBY
        # Tailscale IP:
        server '100.80.6.11', user: 'deploy', roles: %w{web app db}, ssh_options: { forward_agent: true }
        # server '3.137.61.218', user: 'deploy', roles: %w{web app db}
        set :rails_env, "production"
        set :branch, "production"
      RUBY
    end

    before do
      File.write "config/subspace/inventory.yml", <<~YML
        all:
          hosts:
            production-app2:
              ansible_host: 203.0.113.2
          children:
            upgrade:
              hosts:
                production-app2:
      YML
      FileUtils.mkdir_p "config/deploy"
      File.write "config/deploy/production.rb", base_stage
    end

    it "copies the base stage as the base stage, pointing its server at the new host" do
      subject.send :write_capistrano_stage!

      expect(File.read("config/deploy/production_upgrade.rb")).to eq <<~RUBY
        # Generated by Subspace from config/deploy/production.rb
        set :stage, :production
        # Tailscale IP:
        server '203.0.113.2', user: 'deploy', roles: %w{web app db}, ssh_options: { forward_agent: true }
        # server '3.137.61.218', user: 'deploy', roles: %w{web app db}
        set :rails_env, "production"
        set :branch, "production"
      RUBY
    end

    context "when the base stage has no server line" do
      let(:base_stage) { %(set :branch, "production"\n) }

      it "refuses, so the stage cannot deploy to the old server", :aggregate_failures do
        expect { subject.send :write_capistrano_stage! }.to raise_error SystemExit
        expect(File).not_to exist "config/deploy/production_upgrade.rb"
      end
    end

    describe "#promote_capistrano_stage!" do
      let(:promoted) do
        <<~RUBY
          # Tailscale IP:
          server '203.0.113.2', user: 'deploy', roles: %w{web app db}, ssh_options: { forward_agent: true }
          # server '3.137.61.218', user: 'deploy', roles: %w{web app db}
          set :rails_env, "production"
          set :branch, "production"
        RUBY
      end

      before { subject.send :write_capistrano_stage! }

      it "points the base stage at the new host and drops the upgrade stage", :aggregate_failures do
        subject.send :promote_capistrano_stage!

        expect(File.read("config/deploy/production.rb")).to eq promoted
        expect(File).not_to exist "config/deploy/production_upgrade.rb"
      end

      it "can be run again by an unfinished cutover" do
        2.times { subject.send :promote_capistrano_stage! }

        expect(File.read("config/deploy/production.rb")).to eq promoted
      end
    end
  end

  describe "#cutover" do
    before do
      Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "copied" }.save
      allow(subject).to receive(:to_public_ip).and_return "203.0.113.2"
      allow(subject).to receive(:flip_active_instance!)
      allow(subject).to receive(:promote_capistrano_stage!)
      allow(subject).to receive(:start_application!)
      allow(subject).to receive(:unmask_cron!)
      allow(subject).to receive(:serves_domain?).and_return true
      allow(subject).to receive(:assert_not_in_maintenance_mode!)
    end

    it "starts the new server's workers and cron once the elastic IP has moved", :aggregate_failures do
      subject.cutover

      expect(subject).to have_received(:flip_active_instance!).ordered
      expect(subject).to have_received(:start_application!).with("production-app2").ordered
      expect(subject).to have_received(:unmask_cron!).with("production-app2").ordered
    end

    it "checks the new server on its own address before moving the elastic IP", :aggregate_failures do
      subject.cutover

      expect(subject).to have_received(:serves_domain?).with("203.0.113.2").ordered
      expect(subject).to have_received(:flip_active_instance!).ordered
      expect(subject).to have_received(:promote_capistrano_stage!).ordered
      expect(reread_phase).to eq "cutover"
    end

    it "warns about missing workers once the new server is live", :aggregate_failures do
      subject.cutover

      expect(subject).to have_received(:assert_not_in_maintenance_mode!).with("production-app2").ordered
      expect(subject).to have_received(:warn_missing_workers!).ordered
      expect(subject).to have_received(:next_step_for).with("cutover").ordered
    end

    context "when the new server does not serve the domain" do
      before { allow(subject).to receive(:serves_domain?).with("203.0.113.2").and_return false }

      it "does not move the elastic IP", :aggregate_failures do
        expect { subject.cutover }.to raise_error SystemExit
        expect(subject).not_to have_received :flip_active_instance!
        expect(subject).not_to have_received :warn_missing_workers!
        expect(reread_phase).to eq "copied"
      end
    end

    context "when a previous cutover did not finish" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "cutting_over" }.save }

      it "finishes moving the elastic IP", :aggregate_failures do
        subject.cutover

        expect(subject).to have_received(:check!).with(clean_plan: false)
        expect(subject).not_to have_received(:serves_domain?).with("203.0.113.2")
        expect(subject).to have_received(:flip_active_instance!)
        expect(subject).to have_received :warn_missing_workers!
        expect(reread_phase).to eq "cutover"
      end
    end
  end

  describe "#join_tailnet!" do
    before do
      File.write "config/subspace/inventory.yml", <<~YML
        all:
          hosts:
            production-app2:
              ansible_host: 203.0.113.2
          children:
            production:
              hosts:
                production-app2:
      YML
      allow(subject).to receive(:ansible_playbook).and_return true
      allow(subject).to receive(:learn_host_key!)
    end

    def reread_address
      Subspace::Inventory.read("config/subspace/inventory.yml").hosts["production-app2"].vars["ansible_host"]
    end

    context "when the server has not joined yet" do
      before { allow(subject).to receive(:tailscale_ip).and_return nil, "100.80.224.44" }

      it "joins, then addresses it by its tailscale IP", :aggregate_failures do
        subject.send :join_tailnet!, "production-app2"

        expect(subject).to have_received(:ansible_playbook)
          .with("production.yml", "--limit", "production-app2", "--tags", "tailscale_reauth")
        expect(reread_address).to eq "100.80.224.44"
        expect(subject).to have_received(:learn_host_key!).with("100.80.224.44")
      end
    end

    context "when the server is already on the tailnet" do
      before { allow(subject).to receive(:tailscale_ip).and_return "100.80.224.44" }

      it "does not reauth, which could hand out a new address", :aggregate_failures do
        subject.send :join_tailnet!, "production-app2"

        expect(subject).not_to have_received :ansible_playbook
        expect(reread_address).to eq "100.80.224.44"
      end
    end

    context "when joining fails" do
      before do
        allow(subject).to receive(:tailscale_ip).and_return nil
        allow(subject).to receive(:ansible_playbook).and_return false
      end

      it "aborts, leaving the public address", :aggregate_failures do
        expect { subject.send :join_tailnet!, "production-app2" }.to raise_error SystemExit, /tailnet failed/
        expect(reread_address).to eq "203.0.113.2"
      end
    end
  end

  describe "#tailscale_ip" do
    it "reads the address from ansible's one-line output" do
      allow(Open3).to receive(:capture3).and_return [
        "production-app2 | CHANGED | rc=0 | (stdout) 100.80.224.44\n", "", instance_double(Process::Status, success?: true)
      ]

      expect(subject.send(:tailscale_ip, "production-app2")).to eq "100.80.224.44"
    end

    it "is nil when tailscale is not up" do
      allow(Open3).to receive(:capture3).and_return [
        "production-app2 | FAILED | rc=1 | (stdout) \n", "", instance_double(Process::Status, success?: false)
      ]

      expect(subject.send(:tailscale_ip, "production-app2")).to be_nil
    end
  end

  describe "#flip_active_instance!" do
    let(:inventory) do
      <<~YML
        all:
          hosts:
            production-app1:
              ansible_host: 100.64.0.1
            production-app2:
              ansible_host: 100.64.0.2
          children:
            production:
              hosts:
                production-app1:
                production-app2:
      YML
    end

    before do
      File.write "config/subspace/inventory.yml", inventory
      allow(subject).to receive(:apply!)
    end

    it "leaves the inventory on the tailscale addresses" do
      subject.send :flip_active_instance!, "2"

      expect(File.read("config/subspace/inventory.yml")).to eq inventory
    end

    it "records cutting_over before terraform moves the elastic IP" do
      subject.send :flip_active_instance!, "2"

      expect(subject).to have_received(:apply!)
        .with({ "module.workhorse.aws_eip_association.eip_assoc" => %w[create update delete] }, starting: "cutting_over")
    end
  end

  describe "#abort_upgrade" do
    before do
      Subspace::Upgrade::State.read("production").tap do |state|
        state["phase"] = "copied"
        state["window_open"] = true
        state["to_slot"] = "2"
      end.save
      allow(subject).to receive(:ask).and_return "production"
      allow(subject).to receive(:start_application!)
      allow(subject).to receive(:assert_not_in_maintenance_mode!)
      allow(subject).to receive(:remove_host!)
      allow(subject).to receive(:apply!)
    end

    it "puts the old server back and destroys the new slot", :aggregate_failures do
      subject.abort_upgrade

      expect(subject).to have_received(:check!).with(clean_plan: false)
      expect(subject).to have_received(:start_application!).with("production-app1")
      expect(subject).to have_received(:maintenance_mode!).with(:off, "production-app1")
      expect(subject).to have_received(:assert_not_in_maintenance_mode!).with("production-app1")
      expect(subject).to have_received(:apply!)
      expect(Subspace::Upgrade::State).not_to be_exist "production"
    end

    it "closes ssh between the servers in the same apply that destroys the new slot", :aggregate_failures do
      subject.abort_upgrade

      expect(subject).to have_received(:apply!).with({
        %(module.workhorse.aws_instance.single["2"]) => ["delete"],
        "module.workhorse.aws_security_group.single" => ["update"]
      }, starting: "aborting")
      expect(subject.config.allow_instance_ssh).to eq false
    end

    context "when the old server does not come back" do
      before { allow(subject).to receive(:assert_not_in_maintenance_mode!) { abort "production-app1 is serving traffic but did not pass its post-cutover check." } }

      it "keeps the new server and leaves the window open for a retry", :aggregate_failures do
        expect { subject.abort_upgrade }.to raise_error SystemExit
        expect(subject).not_to have_received :apply!
        expect(Subspace::Upgrade::State.read("production")["window_open"]).to be true
      end
    end

    context "when the destroy is declined" do
      before { allow(subject).to receive(:apply!) { abort "Aborted." } }

      it "records that the old server is live again, so nothing can cut over", :aggregate_failures do
        expect { subject.abort_upgrade }.to raise_error SystemExit
        expect(reread_phase).to eq "aborting"
        expect(Subspace::Upgrade::State.read("production")["window_open"]).to be false
      end

      it "still takes the new server out of the inventory" do
        expect { subject.abort_upgrade }.to raise_error SystemExit
        expect(subject).to have_received(:remove_host!).with("production-app2")
      end

      it "does not restart the old server when run again" do
        expect { subject.abort_upgrade }.to raise_error SystemExit
        described_class.new("production", options).tap do |retry_upgrade|
          allow(retry_upgrade).to receive_messages(say: nil, ask: "production", check!: nil, remove_host!: nil, apply!: nil)
          allow(retry_upgrade).to receive(:start_application!)
          retry_upgrade.abort_upgrade

          expect(retry_upgrade).not_to have_received :start_application!
        end
      end
    end

    context "when a previous launch did not finish" do
      before do
        Subspace::Upgrade::State.read("production").tap do |state|
          state["phase"] = "launching"
          state["window_open"] = nil
        end.save
      end

      it "destroys the new slot without touching the old server", :aggregate_failures do
        subject.abort_upgrade

        expect(subject).to have_received(:check!).with(clean_plan: false)
        expect(subject).not_to have_received :start_application!
        expect(subject).to have_received(:apply!)
        expect(Subspace::Upgrade::State).not_to be_exist "production"
      end
    end

    context "when a previous abort's terraform apply failed after main.tf was saved" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"
            aws_region = "us-west-2"

            instances = {
              "1" = {
                hostname      = "production-app1"
                ami           = "ami-0abc"
                instance_type = "t3.medium"
                volume_size   = 20
              }
            }
            active_instance = "1"
            allow_instance_ssh = false
          }
        HCL
      end

      before do
        Subspace::Upgrade::State.read("production").tap do |state|
          state["phase"] = "aborting"
          state["window_open"] = false
        end.save
      end

      it "destroys the new slot again", :aggregate_failures do
        subject.abort_upgrade

        expect(subject).to have_received(:apply!).with({
          %(module.workhorse.aws_instance.single["2"]) => ["delete"],
          "module.workhorse.aws_security_group.single" => ["update"]
        }, starting: "aborting")
        expect(Subspace::Upgrade::State).not_to be_exist "production"
      end
    end

    context "when a previous cutover did not finish" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "cutting_over" }.save }

      it "refuses, since the new server may already be live", :aggregate_failures do
        expect { subject.abort_upgrade }.to raise_error SystemExit
        expect(subject).not_to have_received :start_application!
        expect(subject).not_to have_received :apply!
      end
    end
  end

  describe "#finalize" do
    before do
      Subspace::Upgrade::State.read("production").tap do |state|
        state["phase"] = "stopped"
        state["from_slot"] = "1"
        state["backup_path"] = "db/backups/production-app1-20261208T000000Z.dump"
      end.save
      allow(subject).to receive(:ask).and_return "production-app1"
      allow(subject).to receive(:backup_database!)
      allow(subject).to receive(:apply!)
      allow(subject).to receive(:remove_host!)
      allow(subject).to receive(:remove_from_group!)
      allow(subject).to receive(:terraform).and_return terraform
    end

    let(:terraform) { double refresh_state: nil }

    it "refreshes the state before checking for a clean plan" do
      subject.finalize

      expect(terraform).to have_received(:refresh_state).ordered
      expect(subject).to have_received(:check!).with(no_args).ordered
    end

    it "records finalizing before terraform destroys the old slot", :aggregate_failures do
      subject.finalize

      expect(subject).not_to have_received :backup_database!
      expect(subject).to have_received(:apply!).with({
        %(module.workhorse.aws_instance.single["1"]) => ["delete"],
        "module.workhorse.aws_security_group.single" => ["update"]
      }, starting: "finalizing")
      expect(reread_phase).to eq "finalized"
    end

    it "names the dump --stop took before asking", :aggregate_failures do
      subject.finalize

      expect(subject).to have_received(:say)
        .with(a_string_matching(/only the dump --stop took \(db\/backups\/production-app1-20261208T000000Z\.dump\)/)).ordered
      expect(subject).to have_received(:ask).ordered
    end

    context "when the server runs redis" do
      let(:roles) { "      - postgresql\n      - redis\n" }

      it "leaves the redis warning to --stop" do
        subject.finalize

        expect(subject).not_to have_received(:say).with(a_string_matching(/Redis is not copied/))
      end
    end

    it "closes ssh between the servers in the same apply that destroys the old slot" do
      subject.finalize

      expect(subject.config.allow_instance_ssh).to eq false
    end

    it "drops the old slot and takes the new host out of the upgrade group", :aggregate_failures do
      subject.finalize

      expect(subject.config.instances.keys).to eq ["2"]
      expect(subject).to have_received(:remove_host!).with("production-app1")
      expect(subject).to have_received(:remove_from_group!).with("production-app2", "upgrade")
    end

    context "when the confirmation is not the old hostname" do
      before { allow(subject).to receive(:ask).and_return "y" }

      it "refuses before destroying anything", :aggregate_failures do
        expect { subject.finalize }.to raise_error SystemExit
        expect(subject).not_to have_received :apply!
        expect(reread_phase).to eq "stopped"
      end
    end

    context "right after the cutover" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["phase"] = "cutover" }.save }

      it "refuses until --stop", :aggregate_failures do
        expect { subject.finalize }.to raise_error SystemExit, /requires stopped or finalizing/
        expect(subject).not_to have_received :apply!
      end
    end

    context "when a previous finalize did not finish" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"

            instances = {
              "2" = {
                hostname      = "production-app2"
                ami           = "ami-0def"
                instance_type = "t3.medium"
                volume_size   = 20
              }
            }
            active_instance = "2"
            allow_instance_ssh = false
          }
        HCL
      end

      before do
        Subspace::Upgrade::State.read("production").tap do |state|
          state["phase"] = "finalizing"
          state["backup_path"] = "tmp/subspace/production-app1.dump"
        end.save
      end

      it "finishes destroying the old slot without backing it up again", :aggregate_failures do
        subject.finalize

        expect(subject).to have_received(:check!).with(clean_plan: false)
        expect(terraform).not_to have_received :refresh_state
        expect(subject).not_to have_received :backup_database!
        expect(subject).to have_received(:apply!).with({
          %(module.workhorse.aws_instance.single["1"]) => ["delete"],
          "module.workhorse.aws_security_group.single" => ["update"]
        }, starting: "finalizing")
        expect(subject).to have_received(:remove_host!).with("production-app1")
        expect(reread_phase).to eq "finalized"
      end
    end
  end

  describe "#check_remote_storage!" do
    let(:found_none) { true }

    before { allow(subject).to receive(:playbook).and_return found_none }

    it "looks for files under shared on the active server" do
      subject.send :check_remote_storage!

      expect(subject).to have_received(:playbook)
        .with("upgrade_local_files", "production-app1", upgrade_host: "production-app1")
    end

    context "when the active server holds files the upgrade does not copy" do
      let(:found_none) { false }

      it "aborts" do
        expect { subject.send :check_remote_storage! }.to raise_error SystemExit, /upgrade_local_files failed on production-app1/
      end
    end
  end

  describe "#stop_workers!" do
    before do
      allow(subject).to receive(:stop_workers!).and_call_original
      allow(subject).to receive(:playbook).and_return true
    end

    it "quiesces the workers only, leaving puma serving" do
      subject.send :stop_workers!, "production-app2"

      expect(subject).to have_received(:playbook)
        .with("upgrade_quiesce", "production-app2", upgrade_host: "production-app2", quiesce_units: "'sidekiq*' 'resque*' 'delayed_job*'")
    end
  end

  describe "#next_step_for" do
    before do
      File.write "config/subspace/inventory.yml", "all:\n  hosts:\n    production-app2:\n      ansible_host: 100.64.0.2\n  children: {}\n"
      allow(subject).to receive(:next_step_for).and_call_original
      allow(subject).to receive(:to_public_ip).and_return "203.0.113.2"
    end

    it "points verification at the new server's public address, not its tailscale address" do
      %w[prepared copied].each do |phase|
        text = subject.send(:next_step_for, phase)
        expect(text).to include "https://203.0.113.2/"
        expect(text).not_to include "https://100.64.0.2/"
      end
    end

    it "warns against deploying to the new server before cutover" do
      expect(subject.send(:next_step_for, "copied")).to include "Don't deploy to production_upgrade until --cutover"
    end

    it "tells the operator not to push to the deploy branch until --copy-db once prepared" do
      expect(subject.send(:next_step_for, "prepared")).to include "Don't push to the branch production deploys from until --copy-db is done"
    end

    it "says nothing about redis after the copy" do
      expect(subject.send(:next_step_for, "copied")).not_to include "Redis is not copied"
    end

    it "points to --stop after the cutover", :aggregate_failures do
      text = subject.send(:next_step_for, "cutover")
      expect(text).to include "subspace upgrade production --stop"
      expect(text).not_to include "--finalize"
    end

    it "points back to --stop when a stop did not finish", :aggregate_failures do
      Subspace::Upgrade::State.read("production").tap { |state| state["backup_path"] = "db/backups/production-app1.dump" }.save

      text = subject.send(:next_step_for, "stopping")
      expect(text).to include "subspace upgrade production --stop"
      expect(text).to include "db/backups/production-app1.dump"
    end

    it "points to --finalize once stopped and names the dump", :aggregate_failures do
      Subspace::Upgrade::State.read("production").tap { |state| state["backup_path"] = "db/backups/production-app1.dump" }.save

      text = subject.send(:next_step_for, "stopped")
      expect(text).to include "subspace upgrade production --finalize"
      expect(text).to include "db/backups/production-app1.dump"
    end

    context "when the server runs redis" do
      let(:roles) { "      - postgresql\n      - redis\n" }

      it "warns after the copy that jobs left in the old server's redis are lost" do
        expect(subject.send(:next_step_for, "copied"))
          .to match(/Redis is not copied to the new server\.  Jobs still queued, scheduled or retrying\n\s*in redis on production-app1 are lost at --finalize/)
      end

      it "warns after the cutover that jobs left in the old server's redis are lost" do
        expect(subject.send(:next_step_for, "cutover")).to match(/Redis is not copied to the new server/)
      end
    end
  end

  describe "#backup_database!" do
    let(:dump) { "pg_dump output" }

    before do
      allow(subject).to receive(:playbook) do |*, db_dump_dest:, **|
        File.write db_dump_dest, dump
        true
      end
    end

    it "dumps the old server's database locally and records it", :aggregate_failures do
      subject.send :backup_database!, "production-app1"

      state = Subspace::Upgrade::State.read "production"
      expect(subject).to have_received(:playbook)
        .with("db_dump", "production-app1", upgrade_host: "production-app1", db_dump_dest: File.expand_path(state["backup_path"]),
          db_dump_key: File.expand_path("config/subspace/subspace.pem"))
      expect(state["backup_path"]).to match %r{\Adb/backups/production-app1-\d{8}T\d{6}Z\.dump\z}
      expect(state["backup_bytes"]).to eq dump.bytesize
      expect(state["backup_sha256"]).to eq Digest::SHA256.hexdigest(dump)
    end

    context "when the dump is empty" do
      let(:dump) { "" }

      it "refuses to continue", :aggregate_failures do
        expect { subject.send :backup_database!, "production-app1" }.to raise_error SystemExit, /missing or empty/
        expect(Subspace::Upgrade::State.read("production")["backup_path"]).to be_nil
      end
    end

    context "when the dump playbook fails" do
      before { allow(subject).to receive(:playbook).and_return false }

      it "refuses to continue" do
        expect { subject.send :backup_database!, "production-app1" }.to raise_error SystemExit, /db_dump failed/
      end
    end
  end

  describe "#record_site_response!" do
    let(:path) { File.expand_path "tmp/subspace/production-site-response" }

    before do
      allow(subject).to receive(:record_site_response!).and_call_original
      allow(subject).to receive(:playbook) do |*, site_response_file:, **|
        File.write site_response_file, "302 https://example.com/users/sign_in\n"
        true
      end
    end

    it "records how the old server answers, for the new one to match", :aggregate_failures do
      subject.send :record_site_response!

      expect(subject).to have_received(:playbook)
        .with("upgrade_verify_tls", "production-app1", upgrade_host: "production-app1", site_response_file: path)
      expect(Subspace::Upgrade::State.read("production")["site_response"]).to eq "302 https://example.com/users/sign_in"
      expect(File).not_to exist path
    end

    context "when a previous attempt recorded it" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["site_response"] = "200" }.save }

      it "keeps it, since the old server may be showing the maintenance page now", :aggregate_failures do
        subject.send :record_site_response!

        expect(subject).not_to have_received :playbook
        expect(Subspace::Upgrade::State.read("production")["site_response"]).to eq "200"
      end
    end
  end

  describe "#record_worker_units!" do
    let(:path) { File.expand_path "tmp/subspace/production-worker-units" }
    let(:listing) { "delayed_job_default0.service\nsidekiq.service\n" }

    before do
      allow(subject).to receive(:record_worker_units!).and_call_original
      allow(subject).to receive(:playbook) do |*, worker_units_file:, **|
        File.write worker_units_file, listing
        true
      end
    end

    it "records the workers running on the old server", :aggregate_failures do
      subject.send :record_worker_units!

      expect(subject).to have_received(:playbook)
        .with("upgrade_worker_units", "production-app1", upgrade_host: "production-app1", worker_units_file: path)
      expect(Subspace::Upgrade::State.read("production")["worker_units"]).to eq ["delayed_job_default0.service", "sidekiq.service"]
      expect(File).not_to exist path
    end

    context "when the old server runs no workers" do
      let(:listing) { "" }

      it "records an empty list" do
        subject.send :record_worker_units!

        expect(Subspace::Upgrade::State.read("production")["worker_units"]).to eq []
      end
    end

    context "when a previous attempt recorded them" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["worker_units"] = ["sidekiq.service"] }.save }

      it "keeps them, since the old server's workers may be stopped now", :aggregate_failures do
        subject.send :record_worker_units!

        expect(subject).not_to have_received :playbook
        expect(Subspace::Upgrade::State.read("production")["worker_units"]).to eq ["sidekiq.service"]
      end
    end

    context "when the listing fails" do
      before { allow(subject).to receive(:playbook).and_return false }

      it "aborts without recording", :aggregate_failures do
        expect { subject.send :record_worker_units! }.to raise_error SystemExit, /Could not list the workers running on production-app1/
        expect(Subspace::Upgrade::State.read("production").data).not_to have_key "worker_units"
      end
    end
  end

  describe "#warn_missing_workers!" do
    before do
      allow(subject).to receive(:warn_missing_workers!).and_call_original
      Subspace::Upgrade::State.read("production").tap do |state|
        state["worker_units"] = worker_units
      end.save
      allow(subject).to receive(:worker_units).with("production-app2").and_return running
    end

    let(:worker_units) { ["delayed_job_ai1.service", "delayed_job_default0.service"] }

    context "when the new server runs every worker the old one did" do
      let(:running) { ["delayed_job_ai1.service", "delayed_job_default0.service", "sidekiq.service"] }

      it "says nothing" do
        subject.send :warn_missing_workers!

        expect(subject).not_to have_received :say
      end
    end

    context "when a worker is missing" do
      let(:running) { ["delayed_job_ai1.service"] }

      it "names it and both servers", :aggregate_failures do
        subject.send :warn_missing_workers!

        expect(subject).to have_received(:say)
          .with("WARNING: delayed_job_default0.service ran on production-app1 but is not active on production-app2.")
        expect(subject).to have_received(:say).with("Start it and read the unit logs.")
      end

      it "points at delayed_job.target" do
        subject.send :warn_missing_workers!

        expect(subject).to have_received(:say)
          .with("A deploy that restarts delayed_job with a glob skips units that are not running; restart delayed_job.target instead.")
      end
    end

    context "when only a sidekiq worker is missing" do
      let(:worker_units) { ["sidekiq.service"] }
      let(:running) { [] }

      it "warns without the delayed_job advice", :aggregate_failures do
        subject.send :warn_missing_workers!

        expect(subject).to have_received(:say)
          .with("WARNING: sidekiq.service ran on production-app1 but is not active on production-app2.")
        expect(subject).not_to have_received(:say).with(a_string_matching(/delayed_job\.target/))
      end
    end

    context "when several workers are missing" do
      let(:running) { [] }

      it "names them all", :aggregate_failures do
        subject.send :warn_missing_workers!

        expect(subject).to have_received(:say)
          .with("WARNING: delayed_job_ai1.service, delayed_job_default0.service ran on production-app1 but are not active on production-app2.")
        expect(subject).to have_received(:say).with("Start them and read the unit logs.")
      end
    end

    context "when the workers cannot be listed" do
      let(:running) { nil }

      it "warns that the check could not run, without aborting", :aggregate_failures do
        expect { subject.send :warn_missing_workers! }.not_to raise_error
        expect(subject).to have_received(:say).with(a_string_matching(/WARNING: could not list the workers running on production-app2/))
      end
    end
  end

  describe "#worker_units" do
    let(:path) { File.expand_path "tmp/subspace/production-worker-units" }

    before do
      allow(subject).to receive(:playbook) do |*, worker_units_file:, **|
        File.write worker_units_file, "delayed_job_default0.service\n"
        true
      end
    end

    it "lists the host's running workers and removes the listing", :aggregate_failures do
      expect(subject.send(:worker_units, "production-app2")).to eq ["delayed_job_default0.service"]
      expect(subject).to have_received(:playbook)
        .with("upgrade_worker_units", "production-app2", upgrade_host: "production-app2", worker_units_file: path)
      expect(File).not_to exist path
    end

    context "when the playbook fails" do
      before do
        allow(subject).to receive(:playbook) do |*, worker_units_file:, **|
          File.write worker_units_file, "delayed_job_default0.service\n"
          false
        end
      end

      it "returns nil and removes the listing", :aggregate_failures do
        expect(subject.send(:worker_units, "production-app2")).to be_nil
        expect(File).not_to exist path
      end
    end
  end

  describe "#from_instance_id" do
    let(:terraform) { double }

    before do
      Subspace::Upgrade::State.read("production").tap { |state| state["from_slot"] = "1" }.save
      allow(terraform).to receive(:output).with("instances")
        .and_return("1" => { "id" => "i-0app1" }, "2" => { "id" => "i-0app2" })
      allow(subject).to receive(:terraform).and_return terraform
    end

    it "reads the old slot's instance id from terraform" do
      expect(subject.send(:from_instance_id)).to eq "i-0app1"
    end
  end

  describe "#serves_domain?" do
    before do
      Subspace::Upgrade::State.read("production").tap { |state| state["site_response"] = "200" }.save
      allow(subject).to receive(:playbook).and_return true
    end

    it "holds the new server to the recorded response" do
      subject.send :serves_domain?, "203.0.113.2"

      expect(subject).to have_received(:playbook).with("upgrade_verify_tls", "production-app2",
        upgrade_host: "production-app2", verify_address: "203.0.113.2", expected_response: "200")
    end
  end

  describe "#copy_db" do
    it "advances to copied, leaving ssh between the servers for --finalize to close", :aggregate_failures do
      subject.copy_db

      expect(reread_phase).to eq "copied"
      expect(subject).not_to have_received :close_instance_ssh
    end

    it "opens ssh between the servers when it has been closed since --launch" do
      subject.copy_db

      expect(subject).to have_received :open_instance_ssh!
    end

    context "when --launch left ssh between the servers open" do
      let(:main_tf) do
        <<~HCL
          module workhorse {
            source = "./modules/workhorse"
            aws_region = "us-west-2"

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

      it "copies without an apply" do
        subject.copy_db

        expect(subject).not_to have_received :open_instance_ssh!
      end
    end

    it "refuses to overwrite a populated destination on the first attempt", :aggregate_failures do
      subject.copy_db

      expect(subject).to have_received(:check_db_copy!).with("production-app1", "production-app2", overwrite: false)
      expect(subject).to have_received(:db_copy!).with("production-app1", "production-app2", overwrite: false)
    end

    it "stops the new server's workers before copying, so they do not run the copied jobs", :aggregate_failures do
      subject.copy_db

      expect(subject).to have_received(:stop_application!).with("production-app1").ordered
      expect(subject).to have_received(:stop_workers!).with("production-app2").ordered
      expect(subject).to have_received(:db_copy!).ordered
    end

    it "records the site's response and checks the destination before opening the window", :aggregate_failures do
      subject.copy_db

      expect(subject).to have_received(:record_site_response!).ordered
      expect(subject).to have_received(:check_db_copy!).ordered
      expect(subject).to have_received(:maintenance_mode!).with(:on, "production-app1").ordered
    end

    it "checks the servers are on the same release before checking the copy or opening the window", :aggregate_failures do
      subject.copy_db

      expect(subject).to have_received(:verify_deployed!).ordered
      expect(subject).to have_received(:check_same_release!).ordered
      expect(subject).to have_received(:record_site_response!).ordered
      expect(subject).to have_received(:check_db_copy!).ordered
      expect(subject).to have_received(:maintenance_mode!).with(:on, "production-app1").ordered
    end

    context "when the servers are on different releases" do
      before do
        allow(subject).to receive(:check_same_release!).and_call_original
        allow(subject).to receive(:playbook).with("upgrade_release", any_args).and_return false
      end

      it "aborts before opening the window, telling the operator to deploy one commit to both stages", :aggregate_failures do
        expect { subject.copy_db }
          .to raise_error SystemExit, /same release.*newer of the two commits with both bundle exec cap production deploy and bundle exec cap production_upgrade deploy/
        expect(subject).not_to have_received :maintenance_mode!
        expect(subject).not_to have_received :check_db_copy!
        expect(Subspace::Upgrade::State.read("production")["window_open"]).to be_nil
      end

      it "compares the old and new servers" do
        expect { subject.copy_db }.to raise_error SystemExit

        expect(subject).to have_received(:playbook).with("upgrade_release", %w[production-app1 production-app2], upgrade_hosts: "production-app1,production-app2")
      end
    end

    it "records the old server's workers before asking to open the window", :aggregate_failures do
      subject.copy_db

      expect(subject).to have_received(:record_site_response!).ordered
      expect(subject).to have_received(:record_worker_units!).ordered
      expect(subject).to have_received(:ask).with("Continue? [no] ").ordered
      expect(subject).to have_received(:stop_application!).with("production-app1").ordered
    end

    it "checks the copy, which reports the database size, before asking to open the window", :aggregate_failures do
      subject.copy_db

      expect(subject).to have_received(:check_db_copy!).ordered
      expect(subject).to have_received(:ask).ordered
    end

    context "when the source cannot ssh to the destination" do
      before { allow(subject).to receive(:check_db_copy!).and_raise SystemExit }

      it "fails before opening the window", :aggregate_failures do
        expect { subject.copy_db }.to raise_error SystemExit
        expect(subject).not_to have_received :maintenance_mode!
        expect(Subspace::Upgrade::State.read("production")["window_open"]).to be_nil
      end
    end

    context "when a previous attempt started copying" do
      before { Subspace::Upgrade::State.read("production").tap { |state| state["db_copy_started"] = true }.save }

      it "overwrites whatever that attempt left on the destination", :aggregate_failures do
        subject.copy_db

        expect(subject).to have_received(:check_db_copy!).with("production-app1", "production-app2", overwrite: true)
        expect(subject).to have_received(:db_copy!).with("production-app1", "production-app2", overwrite: true)
      end
    end

    context "when the copy itself fails" do
      before { allow(subject).to receive(:db_copy!).and_raise "pg_restore failed" }

      it "stays prepared" do
        expect { subject.copy_db }.to raise_error "pg_restore failed"
        expect(reread_phase).to eq "prepared"
      end
    end
  end

  describe "#slot_summary" do
    before { allow(subject).to receive(:state).and_return(state) }

    context "with no upgrade in progress" do
      let(:state) { {} }

      it "is empty before a slot is picked" do
        expect(subject.send :slot_summary).to eq([])
      end
    end

    context "with a slot picked" do
      let(:state) do
        {
          "from_slot" => "1",
          "from_ami" => "ami-0abc",
          "to_slot" => "2",
          "to_ami" => "ami-0def"
        }
      end

      it "names both slots and their amis once one is picked" do
        expect(subject.send :slot_summary).to eq(
          ["Slots:     1 (ami-0abc) => 2 (ami-0def)"]
        )
      end
    end
  end
end
