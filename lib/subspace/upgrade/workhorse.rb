require 'digest'
require 'subspace/upgrade/workhorse/instructions'
module Subspace
  module Upgrade
    # One server, postgres and redis on the box, an elastic IP in front.  The upgrade
    # stands a second instance slot up beside the first, copies the database across in a
    # maintenance window, and moves the elastic IP.
    class Workhorse < Base
      include Instructions

      TEMPLATE = "workhorse"
      KEYED_RESOURCES = ["aws_instance.single"]
      REQUIRED_MODULE_VARIABLES = %w[instances active_instance allow_instance_ssh]
      REQUIRED_ROOT_OUTPUTS = %w[inventory instances active_instance allow_instance_ssh]
      STATE_REQUIRES = ["aws_instance.single"]
      STATE_FORBIDS = ["aws_lb", "aws_db_instance"]

      # The servers can ssh to each other from --launch until --finalize or --abort, so the
      # applies that open and close that path ride along with ones those phases already run
      # instead of landing in the maintenance window.
      INSTANCE_SSH_PHASES = %w[launching launched prepared copied cutting_over cutover stopping stopped aborting]

      def check!(clean_plan: true)
        check_instance_ssh!
        super
      end

      def migrate
        abort "#{template} environments migrate by hand.\n\n#{migration_instructions}"
      end

      def launch
        state.require_phase! "initialized", "launching"
        if state.phase == "initialized"
          check_ubuntu_release!
          assert_clean_git_tree!
          check_subspace_key!
          check!
          add_next_instance!
          open_operator_ssh!
          config.allow_instance_ssh = true
        else
          check! clean_plan: false
        end

        apply!(instance_ssh_change.merge(address(%(aws_instance.single["#{state["to_slot"]}"])) => ["create"]),
          starting: "launching")

        update_inventory!
        add_to_group! state["to_hostname"], "upgrade"

        state.advance! "launched"
        say next_step_for "launched"
      end

      def provision
        state.require_phase! "launched", "prepared"
        check!
        open_instance_ssh! unless config.allow_instance_ssh

        # A new server's ubuntu user accepts only subspace.pem until it is on the tailnet.
        with_key_in_agent do
          Subspace::Commands::Bootstrap.new [state["to_hostname"]], options
          copy_letsencrypt!
          provision! state["to_hostname"]
          copy_schema! state["from_hostname"], state["to_hostname"]
          mask_cron! state["to_hostname"]
          join_tailnet! state["to_hostname"]
        end
        close_operator_ssh!
        write_capistrano_stage!

        state.advance! "prepared"
        say next_step_for "prepared"
      end

      # Opens the maintenance window and moves the data, but leaves the elastic IP where it
      # is.  The new server is then fully loaded and reachable on its own address, so it can
      # be verified against real data while users still see the maintenance page.
      def copy_db
        state.require_phase! "prepared"
        check!
        verify_deployed! state["to_hostname"]
        check_same_release!
        record_site_response!
        record_worker_units!

        # --launch opened it; this only covers someone having closed it by hand since.
        open_instance_ssh! unless config.allow_instance_ssh
        overwrite = !!state["db_copy_started"]
        check_db_copy! state["from_hostname"], state["to_hostname"], overwrite: overwrite

        say "This opens #{env}'s maintenance window: #{state["from_hostname"]} stops serving now"
        say "and stays down until `--cutover` or `--abort`.  The elastic IP does not move yet."
        abort "Aborted." unless ask("Continue? [no] ").downcase.start_with? "y"

        # Recorded before the window opens, not after the phase completes, so an interrupted
        # --copy-db still tells --abort that the old server needs starting again.
        state["window_open"] = true
        state.save

        maintenance_mode! :on, state["from_hostname"]
        verify_maintenance_page! state["from_hostname"]
        stop_application! state["from_hostname"]
        stop_workers! state["to_hostname"]

        state["db_copy_started"] = true
        state.save

        db_copy! state["from_hostname"], state["to_hostname"], overwrite: overwrite
        state.advance! "copied"

        say next_step_for "copied"
      end

      def cutover
        state.require_phase! "copied", "cutting_over"
        if state.phase == "copied"
          check!

          unless serves_domain? to_public_ip
            abort "#{state["to_hostname"]} is not serving the site on its own address.  Nothing has moved yet."
          end

          say "This points #{env}'s elastic IP at #{state["to_hostname"]} and ends the maintenance window."
          say "After this there is no --abort: #{state["to_hostname"]} holds the only current data."
          abort "Aborted." unless ask("Continue? [no] ").downcase.start_with? "y"
        else
          check! clean_plan: false
        end

        flip_active_instance! state["to_slot"]
        promote_capistrano_stage!
        start_application! state["to_hostname"]
        unmask_cron! state["to_hostname"]

        # Recorded before the checks below: the elastic IP has moved, so the new server is
        # live and `--abort` must never be able to destroy it.
        state["window_open"] = false
        state.advance! "cutover"

        health_check!
        assert_not_in_maintenance_mode! state["to_hostname"]
        warn_missing_workers!

        say next_step_for "cutover"
      end

      def stop
        state.require_phase! "cutover", "stopping"
        if state.phase == "cutover"
          # The old server's public IP changed when the elastic IP left it, and that would
          # otherwise show up as a dirty plan.
          terraform.refresh_state
          check!
          warn_missing_workers!

          say "This dumps #{state["from_hostname"]}'s database, then stops #{state["from_hostname"]} (#{from_instance_id}) without"
          say "destroying it.  Anything still using it breaks now, while its disk remains and it can be"
          say "started again from the AWS console."
          say redis_drain_note([state["from_hostname"]]) if runs_redis?
          abort "Aborted." unless ask("Continue? [no] ").downcase.start_with? "y"

          backup_database! state["from_hostname"]
          state.advance! "stopping"
        else
          check! clean_plan: false
        end

        Ec2.stop_instances [from_instance_id], profile: aws_profile, region: config.aws_region

        state.advance! "stopped"
        say next_step_for "stopped"
      end

      def abort_upgrade
        state.require_phase! "launching", "launched", "prepared", "copied", "aborting"
        check! clean_plan: false
        say "This destroys #{state["to_hostname"]} (slot #{state["to_slot"]}) and leaves #{env} on #{state["from_hostname"]}."
        abort "Aborted." unless ask("Type the environment name to confirm: ").strip == env

        if state["window_open"]
          start_application! state["from_hostname"]
          maintenance_mode! :off, state["from_hostname"]
          assert_not_in_maintenance_mode! state["from_hostname"]
        end

        state["window_open"] = false
        state.advance! "aborting"
        remove_host! state["to_hostname"]
        FileUtils.rm_f capistrano_stage_path

        config.remove_instance state["to_slot"] if config.instances.key? state["to_slot"]
        config.allow_instance_ssh = false
        remove_operator_ssh_cidr
        apply!(instance_ssh_change.merge(address(%(aws_instance.single["#{state["to_slot"]}"])) => ["delete"]),
          starting: "aborting")

        state.destroy
        say "Aborted the upgrade.  Commit the config diff."
      end

      def finalize
        state.require_phase! "stopped", "finalizing"
        if state.phase == "stopped"
          # The old server's public IP changes when the elastic IP leaves it or it is stopped
          # and started, and that would otherwise show up as a dirty plan.
          terraform.refresh_state
          check!

          say "This permanently destroys #{state["from_hostname"]} (slot #{state["from_slot"]}) and its database."
          say "After this there is no way back, only the dump --stop took (#{state["backup_path"]}) and the"
          say "backup you took yourself at --launch."
          abort "Aborted." unless ask("Type #{state["from_hostname"]} to confirm: ").strip == state["from_hostname"]

          config.remove_instance state["from_slot"]
          config.allow_instance_ssh = false
        else
          check! clean_plan: false
        end

        apply!(instance_ssh_change.merge(address(%(aws_instance.single["#{state["from_slot"]}"])) => ["delete"]),
          starting: "finalizing")

        remove_host! state["from_hostname"]
        remove_from_group! state["to_hostname"], "upgrade"

        state.advance! "finalized"
        say "#{env} is running on #{state["to_hostname"]} (#{state["to_ami"]}).  Commit the config diff."
      end

      def close_instance_ssh
        unless config.allow_instance_ssh
          say "allow_instance_ssh is already false in #{config.path}."
          return
        end

        config.allow_instance_ssh = false
        apply! instance_ssh_change
      end

      private

      def say_status_notes
        if state["window_open"]
          say ""
          say "The maintenance window is OPEN: #{state["from_hostname"]} has puma, the workers and cron"
          say "stopped and is showing the maintenance page."
        end

        if config.allow_instance_ssh
          say ""
          if instance_ssh_phase?
            say "The servers can ssh to each other until --finalize or --abort closes it."
          else
            say "WARNING: allow_instance_ssh is still true.  Instances can ssh to each other."
            say "Close it with `subspace upgrade #{env} --close-instance-ssh`."
          end
        end
      end

      def check_instance_ssh!
        return unless config.allow_instance_ssh
        return if instance_ssh_phase?

        abort <<~EOS
          allow_instance_ssh is true in #{config.path}, which means the instances in #{env}
          can still ssh to each other.  It should only be open from --launch until --finalize.

          Close it:  subspace upgrade #{env} --close-instance-ssh
        EOS
      end

      def instance_ssh_phase?
        State.exist?(env) && INSTANCE_SSH_PHASES.include?(state.phase)
      end

      # The module toggles a self-referencing ingress rule on the server group in place.
      def instance_ssh_change
        { address("aws_security_group.single") => ["update"] }
      end

      def operator_ssh_change
        instance_ssh_change
      end

      def from_hostname
        hostname = config.hostname_for config.active_instance
        if hostname.include? "${"
          abort "Slot #{config.active_instance}'s hostname is '#{hostname}'.  Replace it in #{config.path} with " \
            "the literal name terraform gives it, then check `terraform plan` shows no changes."
        end
        hostname
      end

      def check_remote_storage!
        super
        playbook_or_abort "upgrade_local_files", from_hostname
      end

      def stop_workers!(hostname)
        say "Stopping the workers on #{hostname} so they do not run the copied jobs before --cutover"
        playbook_or_abort "upgrade_quiesce", hostname, quiesce_units: "'sidekiq*' 'resque*' 'delayed_job*'"
      end

      def from_instance_id
        terraform.output("instances").fetch(state["from_slot"]).fetch("id")
      end

      # Recorded once: a retried --copy-db finds the old server's workers already stopped.
      def record_worker_units!
        return if state["worker_units"]

        say "Recording the workers running on #{state["from_hostname"]}"
        units = worker_units(state["from_hostname"]) or abort "Could not list the workers running on #{state["from_hostname"]}."
        state["worker_units"] = units
        state.save
      end

      def warn_missing_workers!
        running = worker_units state["to_hostname"]
        unless running
          say "WARNING: could not list the workers running on #{state["to_hostname"]}, so nothing has checked"
          say "it runs the ones #{state["from_hostname"]} did."
          return
        end

        missing = state["worker_units"] - running
        return if missing.empty?

        say "WARNING: #{missing.join(", ")} ran on #{state["from_hostname"]} but #{missing.one? ? "is" : "are"} not active on #{state["to_hostname"]}."
        say "Start #{missing.one? ? "it" : "them"} and read the unit logs."
        if missing.any? { |unit| unit.start_with? "delayed_job" }
          say "A deploy that restarts delayed_job with a glob skips units that are not running; restart delayed_job.target instead."
        end
      end

      def worker_units(hostname)
        FileUtils.mkdir_p "tmp/subspace"
        path = File.expand_path File.join("tmp/subspace", "#{env}-worker-units")
        return unless playbook "upgrade_worker_units", hostname, upgrade_host: hostname, worker_units_file: path

        File.read(path).split
      ensure
        FileUtils.rm_f path if path
      end

      def add_next_instance!
        from_slot = config.active_instance
        to_slot = next_slot
        to_hostname = next_hostname
        say "Upgrading #{template} #{env}: slot #{from_slot} (#{from_hostname}) => slot #{to_slot} (#{to_hostname})"

        confirm_database_backup! from_hostname

        state["from_slot"] = from_slot
        state["to_slot"] = to_slot
        state["from_hostname"] = from_hostname
        state["to_hostname"] = to_hostname
        state["from_ami"] = TerraformConfig.unquote config.instances[from_slot]["ami"]
        state["to_ami"] = target_ami
        state["ubuntu_release"] = options.ubuntu_release
        state.save

        config.add_instance to_slot,
          "hostname" => %("#{to_hostname}"),
          "ami" => %("#{state["to_ami"]}"),
          "instance_type" => config.instances[from_slot]["instance_type"],
          "volume_size" => config.instances[from_slot]["volume_size"]
      end

      def next_slot
        (config.instances.keys.map(&:to_i).max + 1).to_s
      end

      # dev-app1 => dev-app2.  The slot key and the hostname number are independent, so
      # derive the name from the active host rather than from the key.
      def next_hostname
        hostname = from_hostname.sub(/(\d+)\z/) { $1.to_i + 1 }
        taken = config.instances.values.map { |attributes| TerraformConfig.unquote attributes["hostname"] }
        if hostname == from_hostname || taken.include?(hostname)
          abort "Could not derive a free hostname from '#{from_hostname}'.  Rename it to end in a number."
        end
        hostname
      end

      # Subspace does not take this one.  A dump nobody has restored is not a backup, and
      # verifying it means loading it somewhere only you have.
      def confirm_database_backup!(hostname)
        say "Back #{hostname}'s database up before anything else happens, and verify the dump by"
        say "restoring it locally and checking that the data is really in there.  It is the only"
        say "artifact that survives every possible mistake in the rest of this process."
        abort "Aborted." unless ask("Have you done that? [no] ").downcase.start_with? "y"
      end

      def backup_database!(hostname)
        FileUtils.mkdir_p "db/backups"
        path = File.join "db/backups", "#{hostname}-#{Time.now.utc.strftime "%Y%m%dT%H%M%SZ"}.dump"
        say "Backing #{hostname}'s database up to #{path} before anything else happens."
        playbook_or_abort "db_dump", hostname, db_dump_dest: File.expand_path(path), db_dump_key: File.expand_path(subspace_pem)

        unless File.exist?(path) && File.size(path) > 0
          abort "#{path} is missing or empty.  Refusing to continue without a database backup."
        end

        state["backup_path"] = path
        state["backup_bytes"] = File.size path
        state["backup_sha256"] = Digest::SHA256.file(path).hexdigest
        state.save
        say "#{path} (#{state["backup_bytes"]} bytes, sha256 #{state["backup_sha256"]})"
      end

      def db_copy!(source, destination, overwrite:)
        Subspace::Commands::DbCopy.new [source, destination], options, overwrite: overwrite
      end

      def check_db_copy!(source, destination, overwrite:)
        Subspace::Commands::DbCopy.new [source, destination], options, overwrite: overwrite, check_only: true
      end

      def copy_schema!(source, destination)
        Subspace::Commands::DbCopy.new [source, destination], options, schema_only: true
      end

      def check_same_release!
        hosts = [state["from_hostname"], state["to_hostname"]]
        return if playbook "upgrade_release", hosts, upgrade_hosts: hosts.join(",")

        abort "#{state["from_hostname"]} and #{state["to_hostname"]} are not on the same release, so their schemas may differ.  " \
              "Deploy the newer of the two commits with both bundle exec cap #{env} deploy and bundle exec cap #{env}_upgrade deploy."
      end

      def maintenance_mode!(on_or_off, hostname)
        say "Maintenance mode #{on_or_off} for #{hostname}"
        # Always limited: the new host shares the <env>_web group, so an unlimited call
        # would take down the server we are cutting over to.
        unless ansible_command("ansible-playbook", File.join(playbook_dir, "maintenance_mode.yml"),
          "--diff", "-e", "maintenance_hosts=#{hostname}",
          "--limit", hostname, "--tags=maintenance_#{on_or_off}")
          abort "Could not turn maintenance mode #{on_or_off} on #{hostname}."
        end
      end

      def verify_maintenance_page!(hostname)
        say "Checking that #{hostname} is serving the maintenance page"
        playbook_or_abort "upgrade_verify_maintenance", hostname
      end

      def assert_not_in_maintenance_mode!(hostname)
        return if playbook "upgrade_verify", hostname, upgrade_host: hostname

        abort "#{hostname} is serving traffic but did not pass its post-cutover check."
      end

      def to_public_ip
        terraform.output("instances").fetch(state["to_slot"]).fetch("public_ip")
      end

      # HTTP-01 validation cannot pass while the domain still resolves to the old server, so
      # the new one gets the old one's certificates before it is provisioned.
      def copy_letsencrypt!
        FileUtils.mkdir_p "tmp/subspace"
        archive = File.expand_path File.join("tmp/subspace", "#{env}-letsencrypt.tar.gz")
        say "Copying /etc/letsencrypt from #{state["from_hostname"]} to #{state["to_hostname"]}"
        playbook_or_abort "upgrade_fetch_letsencrypt", state["from_hostname"], letsencrypt_archive: archive
        playbook_or_abort "upgrade_push_letsencrypt", state["to_hostname"], letsencrypt_archive: archive
      ensure
        FileUtils.rm_f archive if archive
      end

      # Recorded once, from the old server before the window opens, so the new one is held
      # to whatever the site answers at / -- a 200, or a redirect to a login page.
      def record_site_response!
        return if state["site_response"]

        FileUtils.mkdir_p "tmp/subspace"
        path = File.expand_path File.join("tmp/subspace", "#{env}-site-response")
        say "Recording how #{state["from_hostname"]} answers at its domain name"
        playbook_or_abort "upgrade_verify_tls", state["from_hostname"], site_response_file: path
        state["site_response"] = File.read(path).strip
        state.save
        say "  #{state["site_response"]}"
      ensure
        FileUtils.rm_f path if path
      end

      # Without an address this goes through DNS, which is what users do.
      def serves_domain?(address = nil)
        say "Checking that #{state["to_hostname"]} serves the site by its domain name#{" at #{address}" if address}"
        playbook "upgrade_verify_tls", state["to_hostname"],
          **{ upgrade_host: state["to_hostname"], verify_address: address,
              expected_response: state["site_response"] }.compact
      end

      def health_check!
        return if serves_domain?

        abort <<~EOS
          The site is not being served through the elastic IP, which has already moved, so
          #{state["to_hostname"]} is live and holds the only current copy of the data.  Fix it
          there -- do not move the IP back without dealing with the data by hand first.
        EOS
      end

      def open_instance_ssh!
        config.allow_instance_ssh = true
        apply! instance_ssh_change
      end

      def flip_active_instance!(slot)
        config.active_instance = slot
        apply!({ address("aws_eip_association.eip_assoc") => %w[create update delete] }, starting: "cutting_over")
      end

      def write_capistrano_stage!
        File.write capistrano_stage_path, stage_header + stage_for_new_host
        say "Wrote #{capistrano_stage_path}"
      end

      # After the elastic IP moves, so `cap <env>` keeps deploying to the old server until then.
      def promote_capistrano_stage!
        File.write base_stage_path, stage_for_new_host
        FileUtils.rm_f capistrano_stage_path
        say "Pointed #{base_stage_path} at #{state["to_hostname"]}"
      end

      def stage_for_new_host
        server_line = /^(\s*server\s+["'])[^"']+/
        base_stage = File.read base_stage_path
        abort "No server line in #{base_stage_path} to point at #{state["to_hostname"]}." unless base_stage.match? server_line

        address = inventory.hosts.fetch(state["to_hostname"]).vars["ansible_host"]
        base_stage.gsub(server_line) { "#{$1}#{address}" }
      end
    end
  end
end
