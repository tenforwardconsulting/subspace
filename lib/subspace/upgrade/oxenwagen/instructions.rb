module Subspace
  module Upgrade
    class Oxenwagen < Base
      module Instructions
        private

        def print_migration!
          instances = terraform.resources.select { |resource| resource["type"] == "aws_instance" }
          say "#{config.path} is still on #{template}'s count-based variables.  Replace"
          say "instance_ami, web_instance_count, web_instance_type, web_volume_size and their"
          say "worker_ equivalents in the module block with:"
          say ""
          %w[web worker].each do |kind|
            say slot_map_hcl(kind, instances)
            say ""
          end
          say "Re-export the module's outputs at the root of the same file, replacing the"
          say "single `output \"inventory\" { value = module.#{config.module_name} }`:"
          say ""
          self.class::REQUIRED_ROOT_OUTPUTS.each do |name|
            say %(output "#{name}" { value = module.#{config.module_name}.#{name} })
          end
          say ""
          say "Add a moved block for every resource still keyed by count:"
          say ""
          count_addresses.each do |from|
            say "moved {"
            say "  from = #{from}"
            say "  to   = #{from.sub(/\[(\d+)\]\z/) { %(["#{$1.to_i + 1}"]) }}"
            say "}"
          end
          say ""
          say "Then `subspace upgrade #{env} --revendor`, `terraform init -upgrade`, and"
          say "`subspace upgrade #{env} --migrate` again to apply them."
        end

        def slot_map_hcl(kind, instances)
          slots = instances.select { |instance| instance["name"] == kind }.sort_by { |instance| instance["index"] }
          lines = ["  #{kind}_instances = {"]
          slots.each do |slot|
            values = slot["values"]
            lines << %(    "#{slot["index"] + 1}" = {)
            lines << %(      hostname      = "#{values["tags"]["Name"]}")
            lines << %(      ami           = "#{values["ami"]}")
            lines << %(      instance_type = "#{values["instance_type"]}")
            lines << %(      volume_size   = #{values["root_block_device"][0]["volume_size"]})
            lines << %(      subnet_id     = "#{values["subnet_id"]}")
            lines << "    }"
          end
          lines << "  }"
          lines << "  lb_instances = [#{slots.map { |slot| %("#{slot["index"] + 1}") }.join ", "}]" if kind == "web"
          lines.join "\n"
        end

        def slot_summary
          %w[web worker].flat_map do |kind|
            slots_for(kind).map do |from_slot, slot|
              "#{kind.capitalize.ljust 7} #{from_slot} (#{slot["from_hostname"]}) => #{slot["to_slot"]} (#{slot["to_hostname"]})"
            end
          end
        end

        def next_step_for(phase)
          case phase
          when "initialized" then "subspace upgrade #{env} --launch --ubuntu-release <release>"
          when "launching"
            <<~EOS
              A previous --launch did not finish.  The new servers may or may not exist yet.

                subspace upgrade #{env} --launch   # finish creating them
                subspace upgrade #{env} --abort    # or back out: destroy them

              The old set is still serving all traffic.  Nothing is at risk yet.
            EOS
          when "launched"
            <<~EOS
              The new servers are running but not provisioned yet and are out of the load balancer.
              #{redis_address_note if runs_redis?}
                1. Commit the config diff
                2. Create a reusable, tagged tailscale auth key (1-day expiry) and set tailscale_auth_key
                   in the #{env} vault, so --provision can join the new servers to the tailnet
                3. subspace upgrade #{env} --provision   # safe to re-run until it succeeds

              The old set is still serving all traffic.  Nothing is at risk yet.
            EOS
          when "prepared"
            <<~EOS
              The new servers are provisioned at their tailscale addresses:
                #{to_hostnames.map { |name| "#{name} #{inventory.hosts[name]&.vars&.dig("ansible_host")}" }.join("\n  ")}

                1. Compare #{capistrano_stage_path} with #{base_stage_path} line by line and move any
                   dropped comments or options across by hand (--cutover copies it over #{base_stage_path})
                2. bundle exec cap #{env}_upgrade deploy
                   Don't push to the branch #{env} deploys from until --cutover is done, so the new servers
                   stay on the commit the old ones run (--cutover refuses if they differ)
                3. Verify each new web server, one at a time: open a tunnel, browse http://localhost:8080,
                   then stop the tunnel before the next
                     #{to_hostnames("web").map { |name| "ssh -N -L 8080:localhost:80 ubuntu@#{inventory.hosts[name]&.vars&.dig("ansible_host")}" }.join("\n       ")}
                4. Check that jobs on #{to_hostnames("worker").join ", "} are not failing: their job logs, and the
                   retry, dead or failed queues
                5. subspace upgrade #{env} --cutover

              The old web servers are still serving all traffic, but the new workers are already
              running #{env}'s jobs alongside the old ones.
            EOS
          when "cutting_over"
            <<~EOS
              A previous --cutover did not finish.  #{State.path_for env} records the attach of
              #{to_hostnames("web").join ", "} as #{state["lb_attached"] ? "applied" : "not applied"} and the detach of #{from_hostnames("web").join ", "}
              as #{state["lb_detached"] ? "applied" : "not applied"}.  lb_instances in #{config.path} is what is really in the load balancer.

                subspace upgrade #{env} --cutover   # finish moving traffic to the new set
                subspace upgrade #{env} --abort     # or back out, until the old servers have been detached
            EOS
          when "cutover"
            <<~EOS
              The new set is serving through the load balancer and #{base_stage_path} now deploys to it.
              The old servers are still running but out of the load balancer and their background work
              is stopped.
              #{redis_drain_note(from_hostnames("worker")) if runs_redis?}
                subspace upgrade #{env} --stop       # stop the old servers, so anything still using them breaks now
            EOS
          when "stopped"
            <<~EOS
              The old servers are stopped but not destroyed.  Check that #{env} still works and that jobs
              still run; if anything broke, start the old servers again from the AWS console.
              #{redis_drain_note(from_hostnames("worker")) if runs_redis?}
                subspace upgrade #{env} --finalize    # destroy the old servers for good
            EOS
          when "finalizing"
            <<~EOS
              A previous --finalize did not finish.  Some old servers may already be destroyed.

                subspace upgrade #{env} --finalize   # finish destroying the old set
            EOS
          when "aborting"
            <<~EOS
              The old set is back in service.  The new servers have not been destroyed yet.

                subspace upgrade #{env} --abort   # destroy the new servers
            EOS
          when "finalized" then "Nothing.  This upgrade is done -- commit the config diff and delete #{State.path_for env}."
          end
        end

        def redis_address_note
          output = terraform.output "worker_instances"
          moves = slots_for("worker").map do |from_slot, slot|
            "#{output.fetch(from_slot).fetch("private_ip")} (#{slot["from_hostname"]}) => " \
              "#{output.fetch(slot["to_slot"]).fetch("private_ip")} (#{slot["to_hostname"]})"
          end

          <<~EOS

            #{env} runs redis on its workers, so the new set's redis is on a new address.  Before
            --provision, replace the old worker's private IP wherever #{env} names it (redis_bind,
            REDIS_URL, cable.yml):
              #{moves.join "\n  "}
          EOS
        end

        def migration_instructions
          <<~EOS
            To migrate #{env} (one time, no downtime):

              1. Print the slot maps, root outputs and moved blocks, read from live state:
                   subspace upgrade #{env} --migrate
              2. Paste them into #{config.path} as it says.
              3. Re-vendor and install the module:
                   subspace upgrade #{env} --revendor   # copies the module from subspace #{Subspace::VERSION}
                   terraform init -upgrade
              4. Apply the moves in one reviewed plan that must change no resource:
                   subspace upgrade #{env} --migrate
              5. Delete the moved blocks and commit the config diff.

            Or paste this into a Claude session to have it walk you through the migration:
              Follow #{MIGRATION_SKILL}
          EOS
        end
      end
    end
  end
end
