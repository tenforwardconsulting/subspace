require 'subspace/upgrade/oxenwagen/slots'
require 'subspace/upgrade/oxenwagen/load_balancer'
require 'subspace/upgrade/oxenwagen/instructions'
module Subspace
  module Upgrade
    # N web servers behind an ALB, with RDS and ElastiCache alongside.  An OS upgrade stands
    # up a full replacement set of web and worker slots outside the load balancer, provisions
    # and verifies them, hands the workers over, attaches the new web servers and waits for
    # AWS to report them healthy, drains and detaches the old ones, then destroys the old slots.
    class Oxenwagen < Base
      include Slots
      include LoadBalancer
      include Instructions

      TEMPLATE = "oxenwagen"
      KEYED_RESOURCES = ["aws_instance.web", "aws_instance.worker"]
      REQUIRED_MODULE_VARIABLES = %w[web_instances worker_instances lb_instances]
      REQUIRED_ROOT_OUTPUTS = %w[inventory web_instances worker_instances lb_instances lb_target_group_arn]
      STATE_REQUIRES = ["aws_lb.", "aws_db_instance.", "aws_instance.web"]
      STATE_FORBIDS = ["aws_instance.single"]
      SERVER_LINE = /^[ \t]*server[ \t]+.*\n/
      HEALTH_TIMEOUT = 600
      HEALTH_POLL_INTERVAL = 15

      RESOURCES_PER_SLOT = {
        "web" => ["aws_instance.web", "aws_eip.web", "aws_eip_association.eip_assoc", "aws_route53_record.web"],
        "worker" => ["aws_instance.worker", "aws_eip.worker", "aws_eip_association.worker_eip_assoc", "aws_route53_record.worker"],
        "lb" => ["aws_lb_target_group_attachment.web"],
      }

      def check
        fail_check "#{config.path} is still on #{template}'s count-based variables.\n\n#{migration_instructions}" unless converted?
        check_has_workers!
        check_elastic_ip_headroom! unless State.exist? env
        check_health_endpoint!
        super
      end

      def init
        check_health_endpoint!
        super
      end

      # Once the module source changes, terraform can no longer show the count-based state
      # that --migrate reads the slot maps from.
      def revendor
        unless converted?
          abort "Run `subspace upgrade #{env} --migrate` and paste what it prints before re-vendoring.\n\n#{migration_instructions}"
        end
        super
      end

      def migrate
        if converted?
          check_module_version!
          check_module_files!
          check_module_variables!
          apply_moves!
        else
          check_clean_plan!
          print_migration!
        end
      end

      def launch
        state.require_phase! "initialized", "launching"
        if state.phase == "initialized"
          check_ubuntu_release!
          assert_clean_git_tree!
          check_subspace_key!
          check!
          check_has_workers!
          check_elastic_ip_headroom!
          check_set_is_finalized!
          add_next_instances!
          open_operator_ssh!
        else
          check! clean_plan: false
        end

        apply!(slot_changes("web", to_slots("web"), ["create"])
          .merge(slot_changes("worker", to_slots("worker"), ["create"]))
          .merge(operator_ssh_change),
          starting: "launching")

        update_inventory!
        to_hostnames.each { |hostname| add_to_group! hostname, "upgrade" }

        state.advance! "launched"
        say_next_step "launched"
      end

      def provision
        state.require_phase! "launched", "prepared"
        check!

        # A new server's ubuntu user accepts only subspace.pem until it is on the tailnet.
        with_key_in_agent do
          to_hostnames.each { |hostname| Subspace::Commands::Bootstrap.new [hostname], options }
          provision! to_hostnames
          to_hostnames.each { |hostname| join_tailnet! hostname }
        end
        close_operator_ssh!
        to_hostnames("worker").each { |hostname| mask_cron! hostname }
        write_capistrano_stage!

        state.advance! "prepared"
        say_next_step "prepared"
      end

      def copy_db
        abort "#{env} keeps its database in RDS, which both the old and new servers share.  There is nothing to copy."
      end

      def close_instance_ssh
        abort "#{env}'s servers reach each other through #{template}'s internal security group, which an upgrade never opens or closes."
      end

      def cutover
        state.require_phase! "prepared", "cutting_over"
        if state.phase == "prepared"
          check!
          check_health_endpoint!
          to_hostnames("web").each { |hostname| verify_deployed! hostname }
          slots_for("worker").each_value { |slot| verify_worker! slot["from_hostname"], slot["to_hostname"] }
          check_same_release!
          to_hostnames("web").each { |hostname| verify_web! from_hostnames("web").first, hostname }

          say "This puts #{to_hostnames("web").join ", "} into #{env}'s load balancer, waits for AWS"
          say "to report them healthy, then drains and removes #{from_hostnames("web").join ", "}."
          say "Once this finishes there is no --abort.  Nothing is destroyed until --finalize, so the"
          say "old servers stay up, but #{env} is committed to the new set."
          abort "Aborted." unless ask("Continue? [no] ").downcase.start_with? "y"
          state.advance! "cutting_over"
        else
          check! clean_plan: false
        end

        hand_workers_over!
        attach!
        wait_until_healthy! to_instance_ids("web")
        detach!
        wait_until_drained! from_instance_ids("web") do
          "The new servers are live and serving.  Leave the old ones alone and " \
            "re-run `subspace upgrade #{env} --cutover` to finish."
        end
        promote_capistrano_stage!

        state.advance! "cutover"
        FileUtils.rm_f capistrano_stage_path
        say_next_step "cutover"
      end

      def stop
        state.require_phase! "cutover"
        check!

        old_instances = %w[web worker].flat_map { |kind| from_hostnames(kind).zip from_instance_ids(kind) }
        say "This stops these old servers without destroying them:"
        old_instances.each { |hostname, id| say "  #{hostname}  #{id}" }
        say "Anything still using them breaks now, while their disks remain and they can be started"
        say "again from the AWS console."
        abort "Aborted." unless ask("Continue? [no] ").downcase.start_with? "y"

        Ec2.stop_instances old_instances.map(&:last), profile: aws_profile, region: config.aws_region

        state.advance! "stopped"
        say_next_step "stopped"
      end

      def finalize
        state.require_phase! "stopped", "finalizing"
        if state.phase == "stopped"
          check!

          say "This permanently destroys #{from_hostnames.join ", "}."
          if runs_redis?
            say "#{env} has been running on #{to_hostnames.join ", "} since --cutover.  The database"
            say "and the S3 bucket are shared and are not touched."
            say redis_drain_note(from_hostnames("worker"))
          else
            say "#{env} has been running on #{to_hostnames.join ", "} since --cutover.  The database,"
            say "the redis cluster and the S3 bucket are shared and are not touched."
          end
          abort "Aborted." unless ask("Type the environment name to confirm: ").strip == env

          %w[web worker].each do |kind|
            from_slots(kind).each { |slot| config.remove_instance slot, "#{kind}_instances" }
          end
        else
          check! clean_plan: false
        end

        apply!(slot_changes("web", from_slots("web"), ["delete"])
          .merge(slot_changes("worker", from_slots("worker"), ["delete"])),
          starting: "finalizing")

        from_hostnames.each { |hostname| remove_host! hostname }
        to_hostnames.each { |hostname| remove_from_group! hostname, "upgrade" }

        state.advance! "finalized"
        say "#{env} is running on #{to_hostnames.join ", "} (#{state["to_ami"]}).  Commit the config diff."
      end

      def abort_upgrade
        state.require_phase! "launching", "launched", "prepared", "cutting_over", "aborting"
        check! clean_plan: false
        check_old_set_attached!
        say "This destroys #{to_hostnames.join ", "} and leaves #{env} on #{from_hostnames.join ", "}."
        abort "Aborted." unless ask("Type the environment name to confirm: ").strip == env

        detach_new!
        if state.phase == "cutting_over"
          to_hostnames("worker").each { |hostname| mask_cron_or_warn! hostname }
          from_hostnames("worker").each { |hostname| start_application! hostname }
        end

        state.advance! "aborting"
        to_hostnames.each { |hostname| remove_host! hostname }
        FileUtils.rm_f capistrano_stage_path

        %w[web worker].each do |kind|
          map = "#{kind}_instances"
          (to_slots(kind) & config.instances(map).keys).each { |slot| config.remove_instance slot, map }
        end
        remove_operator_ssh_cidr
        apply!(slot_changes("web", to_slots("web"), ["delete"])
          .merge(slot_changes("worker", to_slots("worker"), ["delete"]))
          .merge(operator_ssh_change),
          starting: "aborting")

        state.destroy
        say "Aborted the upgrade.  Commit the config diff."
      end

      private

      # The db role, and so migrations, lives on a worker, and web servers must not run
      # background work or cron.
      def check_has_workers!
        return if config.instances("worker_instances").any?

        fail_check "#{config.path} has no worker_instances.  `subspace upgrade` needs at least one worker to hold the db role."
      end

      # The load balancer and --cutover judge a web server by /up, so it has to answer the load
      # balancer's plain http request and fail when the server can't reach its database.
      def check_health_endpoint!
        fixes = []

        route = File.read("config/routes.rb")[%r{^\s*get\s+["']/?up["'].*$}]
        if route.nil? || route.include?("rails/health#show")
          fixes << <<~EOS
            Route /up to a health check that also checks the database.  In config/routes.rb:
              get "up" => "health#show", as: :rails_health_check

            And in app/controllers/health_controller.rb:
              class HealthController < Rails::HealthController
                def show
                  ActiveRecord::Base.connection.execute("SELECT 1")
                  super
                end
              end
          EOS
          if File.exist?("Gemfile.lock") && File.read("Gemfile.lock").match?(/^    redis \(/)
            fixes.last << "#{project_name} uses redis, so ping it in #show too, at the url #{project_name} connects to it with.\n"
          end
        end

        environment_path = "config/environments/#{env}.rb"
        environment = File.exist?(environment_path) ? File.read(environment_path) : ""
        if environment.match?(/^\s*config\.force_ssl\s*=\s*true/) && !environment.match?(%r{^\s*config\.ssl_options\s*=.*/up})
          fixes << <<~EOS
            #{environment_path} forces ssl, which redirects the load balancer's plain http request
            before it reaches /up.  Exempt it there:
              config.ssl_options = { redirect: { exclude: ->(request) { request.path == "/up" } } }
          EOS
        end

        unless config.lb_health_check_path == "/up"
          fixes << <<~EOS
            Once /up is deployed, point the load balancer's health check at it in #{config.path}
            and apply:
              lb_health_check_path = "/up"
          EOS
        end
        return if fixes.empty?

        fail_check <<~EOS
          #{env} has no /up health check for the load balancer and --cutover to judge its web servers by.

          #{fixes.join "\n"}
          Re-run `subspace upgrade #{env} --check` until it passes.
        EOS
      end

      # A web slot that is not attached to the load balancer is left over from an upgrade that
      # never finalized.  Starting another would stack a third set on top of it.
      def check_set_is_finalized!
        detached = config.instances("web_instances").keys - config.list_argument("lb_instances")
        return if detached.empty?

        fail_check <<~EOS
          #{config.path} has web slots that are not in lb_instances: #{detached.join ", "}.
          A previous upgrade did not finish.  Finalize or abort it before starting another.
        EOS
      end

      # Once the detach has landed the old servers are drained and out of the load balancer, so
      # backing out would empty it.  That is past the commitment; only --cutover goes on from here.
      def check_old_set_attached!
        return if (from_slots("web") - config.list_argument("lb_instances")).empty?

        fail_check <<~EOS
          #{from_hostnames("web").join ", "} #{from_hostnames("web").one? ? "is" : "are"} already out of #{env}'s load balancer and
          #{to_hostnames("web").join ", "} #{to_hostnames("web").one? ? "is" : "are"} serving.  There is no --abort from here.
          Finish with `subspace upgrade #{env} --cutover`.
        EOS
      end

      # Every instance needs an elastic IP to reach the internet at all, and an upgrade holds
      # two sets at once, so a default quota of 5 stops a 3-server environment half-applied.
      def check_elastic_ip_headroom!
        needed = new_elastic_ips
        headroom = Ec2.elastic_ip_headroom profile: aws_profile, region: config.aws_region
        return if headroom >= needed

        fail_check <<~EOS
          Upgrading #{env} needs #{needed} more elastic IPs and this region has room for #{headroom}.
          Raise the EC2-VPC Elastic IP quota before starting, or the launch stops half-applied.
        EOS
      end

      def converted?
        config.has_argument?("web_instances") && config.has_argument?("lb_instances")
      end

      def count_addresses
        resources = RESOURCES_PER_SLOT.values.flatten
        terraform.state_list.select do |address|
          resources.any? { |name| address.match?(/(\A|\.)#{Regexp.escape name}\[\d+\]\z/) }
        end
      end

      def new_elastic_ips
        config.instances("web_instances").size + config.instances("worker_instances").size
      end

      # Old first: a few seconds with no cron is safe, a few seconds with two is not.
      def hand_workers_over!
        from_hostnames("worker").each { |hostname| stop_application! hostname }
        to_hostnames("worker").each { |hostname| unmask_cron! hostname }
      end

      # An unreachable new worker must not block the abort; the destroy apply stops its cron.
      def mask_cron_or_warn!(hostname)
        return if playbook "upgrade_mask_cron", hostname, upgrade_host: hostname

        say "Could not mask cron on #{hostname}, so cron may run on both worker sets until it is destroyed."
      end

      # The ssh_cidr_blocks rule is on the internal group, which every server is in.
      def operator_ssh_change
        { address("aws_security_group.production-internal") => ["update"] }
      end

      def apply_moves!
        if count_addresses.empty?
          abort "Nothing in #{env}'s state is still keyed by count.  It looks migrated already."
        end
        check_root_outputs!

        say "The plan must only move resources and change outputs.  A slot whose subnet_id, ami,"
        say "instance_type or volume_size does not match its server shows up as a replacement,"
        say "and is refused before anything is applied."
        apply!({})
        say ""
        say "#{env} is on instance slots.  Delete the moved blocks from #{config.path},"
        say "commit the config diff, then `subspace upgrade #{env} --status`."
      end

      # Limited to both hosts, since the playbook reads which units the old worker runs.
      def verify_worker!(from_hostname, to_hostname)
        return if playbook "upgrade_verify_worker", [to_hostname, from_hostname], upgrade_host: to_hostname, from_host: from_hostname

        abort "upgrade_verify_worker failed on #{to_hostname}."
      end

      def verify_web!(from_hostname, to_hostname)
        return if playbook "upgrade_verify_web", [to_hostname, from_hostname], upgrade_host: to_hostname, from_host: from_hostname

        abort "upgrade_verify_web failed on #{to_hostname}."
      end

      def check_same_release!
        hosts = from_hostnames("web") + to_hostnames("web") + to_hostnames("worker")
        return if playbook "upgrade_release", hosts, upgrade_hosts: hosts.join(",")

        fail_check "The servers are not all on the same release, so assets would 404 during the overlap.  " \
              "Deploy the same commit with both bundle exec cap #{env} deploy and bundle exec cap #{env}_upgrade deploy."
      end

      def write_capistrano_stage!
        base_stage = File.read base_stage_path
        abort "No server line in #{base_stage_path} to replace with #{to_hostnames.join ", "}." unless base_stage.match? SERVER_LINE

        extras = server_options base_stage[SERVER_LINE]
        hosts = to_hostnames.map { |name| inventory.hosts.fetch name }
        block = Subspace::Inventory.server_lines(hosts).map { |line| "#{line.sub(" # ", "#{extras} # ")}\n" }.join
        written = false
        stage = base_stage.gsub(SERVER_LINE) do
          next "" if written

          written = true
          block
        end

        File.write capistrano_stage_path, stage_header + stage
        say <<~EOS
          Wrote #{capistrano_stage_path}.  Compare it with #{base_stage_path} line by line before deploying.
          It has one server line per new host, carrying over #{extras.empty? ? "nothing" : "`#{extras.sub(/\A,\s*/, "")}`"} from the first old
          server line, but every other old server line is gone along with its comments and options.
          Move anything missing across by hand -- --cutover copies this file over #{base_stage_path} as it stands.
        EOS
      end

      # Copied rather than regenerated, so whatever was moved across by hand after --provision survives.
      def promote_capistrano_stage!
        File.write base_stage_path, File.read(capistrano_stage_path).delete_prefix(stage_header)
        say "Pointed #{base_stage_path} at #{to_hostnames.join ", "}"
      end

      def server_options(line)
        line.chomp
          .sub(/\A[ \t]*server[ \t]+(["'])[^"']*\1/, "")
          .sub(/,[ \t]*user:[ \t]*(["'])[^"']*\1/, "")
          .sub(/,[ \t]*roles:[ \t]*(%w\{[^}]*\}|\[[^\]]*\])/, "")
          .sub(/[ \t]*#.*\z/, "")
      end
    end
  end
end
