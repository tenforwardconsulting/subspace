require 'ipaddr'
require 'net/http'
require 'subspace/upgrade/base/checks'
module Subspace
  module Upgrade
    # Shared machinery for every topology's upgrade.  Subclasses own the actual
    # sequence; nothing in here branches on the template.
    class Base < Subspace::Commands::Base
      include Checks

      TAILNET = IPAddr.new "100.64.0.0/10"

      PHASES = {
        check: :check,
        status: :status,
        revendor: :revendor,
        migrate: :migrate,
        init: :init,
        launch: :launch,
        provision: :provision,
        copy_db: :copy_db,
        cutover: :cutover,
        stop: :stop,
        finalize: :finalize,
        abort: :abort_upgrade,
        close_instance_ssh: :close_instance_ssh,
      }

      attr_reader :env, :options

      def initialize(env, options)
        @env = env
        @options = options
      end

      def template
        self.class::TEMPLATE
      end

      def check
        check!
        check_remote_storage!
        check_tailscale!
        say "#{env} is on the #{template} module from subspace #{manifest["version"]} and ready for `subspace upgrade`."
      end

      def status
        unless State.exist? env
          say "No upgrade in progress for #{env}.  Start one with `subspace upgrade #{env} --init`."
          return
        end

        say "Template:  #{state["template"]}"
        say "Phase:     #{state["phase"]}"
        slot_summary.each { |line| say line }
        say "Backup:    #{state["backup_path"]} (#{state["backup_bytes"]} bytes)" if state["backup_path"]
        state["log"].to_a.each { |entry| say "  #{entry["at"]}  #{entry["phase"]}" }
        say_status_notes

        say ""
        say "Next:      #{next_step_for state.phase}"
      end

      def init
        check!
        check_remote_storage!
        check_tailscale!
        if State.exist? env
          abort "#{State.path_for env} already exists.  `--status` to see it, or delete it to start over."
        end

        State.create(env, "template" => template,
          "started_at" => Time.now.utc.iso8601,
          "phase" => "initialized").save
        say "Wrote #{State.path_for env}.  Next: subspace upgrade #{env} --launch --ubuntu-release <release>"
      end

      def revendor
        if State.exist? env
          abort "An upgrade of #{env} is under way (#{State.path_for env}).  Finish or --abort it before re-vendoring."
        end
        modified = locally_modified_files
        unless modified.empty?
          abort <<~EOS
            #{module_dir} has been modified locally since subspace #{manifest["version"]} vendored it:
              #{modified.join("\n  ")}
            Re-vendoring would throw those changes away.  Keep what you need elsewhere, delete
            #{File.join module_dir, ModuleManifest::FILENAME}, then re-run.
          EOS
        end
        update_gitignore!
        first_vendor = manifest.nil?

        backup = "#{module_dir}.bak"
        if Dir.exist? module_dir
          FileUtils.rm_rf backup
          FileUtils.mv module_dir, backup
          say "Moved the old module to #{backup}"
        else
          FileUtils.mkdir_p File.dirname(module_dir)
        end

        say "Copying the #{template} module from subspace #{Subspace::VERSION} into #{module_dir}"
        ModuleManifest.vendor template, module_dir
        config.module_source = "./modules/#{template}"
        config.save

        return unless first_vendor
        say ""
        say migration_instructions
      end

      def terraform
        @terraform ||= Terraform.new env
      end

      def config
        @config ||= TerraformConfig.new File.join(Terraform.dir_for(env), "main.tf")
      end

      def address(resource)
        "module.#{config.module_name}.#{resource}"
      end

      def say_status_notes
      end

      # Save main.tf and apply, but only if the plan does exactly what this phase expects.
      # `expected` maps a resource address to the actions permitted for it.  Anything short
      # of an attempted apply puts main.tf back, so the next phase does not start from a
      # dirty plan.  A failed apply does not, since terraform may have applied part of it,
      # and `starting` is recorded as the phase so the step can be re-run to finish it.
      def apply!(expected, starting: nil)
        config.save
        begin
          changes = terraform.plan_changes
          unexpected = changes.reject do |change|
            permitted = expected[change["address"]]
            permitted && (change["change"]["actions"] - permitted).empty?
          end

          if unexpected.any?
            say "Refusing to apply.  This plan does things this step did not ask for:"
            unexpected.each { |change| say "  #{change["change"]["actions"].join(",")} #{change["address"]}" }
            terraform.discard_plan
            abort "Reconcile the drift and try again."
          end

          say "#{template} #{env}: terraform will"
          changes.each { |change| say "  #{change["change"]["actions"].join(",")} #{change["address"]}" }
          unless ask("Apply this plan? [no] ").downcase.start_with? "y"
            terraform.discard_plan
            abort "Aborted."
          end
        rescue StandardError, SystemExit, Interrupt
          config.revert
          raise
        end
        state.advance! starting if starting
        terraform.apply_plan
        config.mark_applied
      end

      def update_inventory!
        inventory.merge terraform.output("inventory")
        inventory.write
        @inventory = nil
      end

      def learn_host_key!(address)
        system "ssh-keygen", "-R", address
        system "ssh-keyscan -H #{address} >> ~/.ssh/known_hosts"
      end

      def add_to_group!(hostname, group)
        host = inventory.hosts.fetch hostname
        host.group_list |= [group]
        inventory.write
        @inventory = nil
      end

      def remove_from_group!(hostname, group)
        host = inventory.hosts.fetch hostname
        host.group_list -= [group]
        inventory.write
        @inventory = nil
      end

      def remove_host!(hostname)
        inventory.hosts.delete hostname
        inventory.write
        @inventory = nil
      end

      def provision!(hostnames)
        hosts = Array(hostnames).join(",")
        say "Provisioning #{hosts}"
        set_subspace_version
        unless ansible_playbook("#{env}.yml", "--limit", hosts)
          abort "Provisioning #{hosts} failed."
        end
      end

      # New servers are reached at their public IPs until they join the tailnet, so --launch
      # lets the operator's address ssh in and --provision takes it back out once they have.
      def open_operator_ssh!
        return unless config.has_argument? "ssh_cidr_blocks"

        cidr = "#{Net::HTTP.get(URI("https://checkip.amazonaws.com")).strip}/32"
        blocks = config.list_argument "ssh_cidr_blocks"
        return if blocks.include? cidr

        config.set_list_argument "ssh_cidr_blocks", blocks + [cidr]
        state["operator_ssh_cidr"] = cidr
        state.save
      end

      def close_operator_ssh!
        return unless state["operator_ssh_cidr"]

        remove_operator_ssh_cidr
        apply! operator_ssh_change
        state.data.delete "operator_ssh_cidr"
        state.save
      end

      def remove_operator_ssh_cidr
        cidr = state["operator_ssh_cidr"] or return
        config.set_list_argument "ssh_cidr_blocks", config.list_argument("ssh_cidr_blocks") - [cidr]
      end

      # The tailscale role only joins the tailnet under the tailscale_reauth tag.  Joining is
      # skipped when the server already has an address, since a reauth can hand out a new one.
      def join_tailnet!(hostname)
        address = tailscale_ip hostname
        unless address
          unless ansible_playbook("#{env}.yml", "--limit", hostname, "--tags", "tailscale_reauth")
            abort "Joining #{hostname} to the tailnet failed."
          end
          address = tailscale_ip(hostname) or abort "#{hostname} has no tailscale address after joining the tailnet."
        end

        vars = inventory.hosts.fetch(hostname).vars
        return if vars["ansible_host"] == address

        vars["ansible_host"] = address
        inventory.write
        @inventory = nil
        learn_host_key! address
        say "#{hostname} is now addressed by its tailscale IP, #{address}"
      end

      def tailscale_ip(hostname)
        stdout, _, status = Open3.capture3("ansible", hostname, "-o", "-m", "command", "-a", "tailscale ip -4",
          chdir: "config/subspace")
        stdout[/\(stdout\)\s*(\S+)/, 1] if status.success?
      end

      def verify_deployed!(hostname)
        unless playbook("upgrade_verify", hostname, upgrade_host: hostname)
          abort "#{hostname} is not ready to take traffic.  Deploy to it and verify it first."
        end
      end

      def stop_application!(hostname)
        say "Stopping puma, the workers and cron on #{hostname} (a maintenance page does not stop background jobs)"
        playbook_or_abort "upgrade_quiesce", hostname
      end

      def start_application!(hostname)
        say "Starting puma, the workers and cron back up on #{hostname}"
        playbook_or_abort "upgrade_unquiesce", hostname
      end

      def mask_cron!(hostname)
        say "Masking cron on #{hostname} until --cutover"
        playbook_or_abort "upgrade_mask_cron", hostname
      end

      def unmask_cron!(hostname)
        say "Unmasking cron on #{hostname}"
        playbook_or_abort "upgrade_unmask_cron", hostname
      end

      def capistrano_stage_path
        "config/deploy/#{env}_upgrade.rb"
      end

      def base_stage_path
        "config/deploy/#{env}.rb"
      end

      # Capistrano derives rails_env (and anything else lazily reading :stage) from the
      # stage name, so the upgrade stage claims to be the base one.
      def stage_header
        "# Generated by Subspace from #{base_stage_path}\nset :stage, :#{env}\n"
      end

      def target_ami
        options.ami || Subspace::Ami.latest(release: options.ubuntu_release, profile: aws_profile, region: config.aws_region)
      end

      def runs_redis?
        File.read("config/subspace/#{env}.yml").match?(/^\s*-\s*redis\s*$/)
      end

      def redis_drain_note(hostnames)
        <<~EOS

          Redis is not copied to the new #{hostnames.one? ? "server" : "servers"}.  Jobs still queued, scheduled or retrying
          in redis on #{hostnames.join ", "} are lost at --finalize, so check it is empty first.
        EOS
      end

      def playbook_or_abort(name, hostname, **extra_vars)
        return if playbook name, hostname, upgrade_host: hostname, **extra_vars

        abort "#{name} failed on #{hostname}."
      end

      def state
        @state ||= begin
          unless State.exist? env
            abort "No upgrade in progress for #{env}.  Start one with `subspace upgrade #{env} --init`."
          end

          State.read env
        end
      end

      def manifest
        @manifest ||= ModuleManifest.read(module_dir)
      end

      def module_dir
        File.join Terraform.dir_for(env), "modules", template
      end

      def module_source_dir
        return module_dir if Dir.exist? module_dir

        File.join Terraform.dir_for(env), ".terraform/modules", config.module_name
      end

      def aws_profile
        "subspace-#{project_name}"
      end

      def update_gitignore!
        path = "config/subspace/terraform/.gitignore"
        existing = File.exist?(path) ? File.readlines(path, chomp: true) : []
        missing = File.readlines(File.join(template_dir, "terraform/.gitignore"), chomp: true) - existing
        return if missing.empty?

        File.write path, (existing + missing).map { |line| "#{line}\n" }.join
        say "Added #{missing.join(", ")} to #{path}"
      end

      def assert_clean_git_tree!
        return if `git status --porcelain -- . ":(exclude)#{State.path_for env}"`.strip.empty?

        abort "The working tree is dirty.  Commit or stash first -- every config change an upgrade makes should be reviewable on its own."
      end

      # Ansible exits 0 on a hosts: pattern that matches nothing, so every gate built on
      # one would pass having asserted nothing.  --limit exits 1 instead.
      def playbook(name, hosts, **extra_vars)
        ansible_playbook File.join(playbook_dir, "#{name}.yml"),
          "--limit", Array(hosts).join(","),
          "-e", extra_vars.to_json
      end

      def locally_modified_files
        return [] if manifest.nil?

        ModuleManifest.modified_files module_dir
      end
    end
  end
end
