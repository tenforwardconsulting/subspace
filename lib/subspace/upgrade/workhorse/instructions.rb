module Subspace
  module Upgrade
    class Workhorse < Base
      module Instructions
        private

        def slot_summary
          return [] unless state["to_slot"]

          ["Slots:     #{state["from_slot"]} (#{state["from_ami"]}) => #{state["to_slot"]} (#{state["to_ami"]})"]
        end

        def next_step_for(phase)
          case phase
          when "initialized" then "subspace upgrade #{env} --launch --ubuntu-release <release>"
          when "launching"
            <<~EOS
              A previous --launch did not finish.  #{state["to_hostname"]} (slot #{state["to_slot"]}) may or may not exist yet.

                subspace upgrade #{env} --launch   # finish creating #{state["to_hostname"]}
                subspace upgrade #{env} --abort    # or back out: destroy #{state["to_hostname"]}

              #{state["from_hostname"]} is still serving all traffic.  Nothing is at risk yet.
            EOS
          when "launched"
            <<~EOS
              #{state["to_hostname"]} is running (#{state["to_ami"]}#{", ubuntu #{state["ubuntu_release"]}" if state["ubuntu_release"]}) but not provisioned yet.

                1. Commit the config diff
                2. Create a reusable, tagged tailscale auth key (1-day expiry) and set tailscale_auth_key
                   in the #{env} vault, so --provision can join #{state["to_hostname"]} to the tailnet
                3. subspace upgrade #{env} --provision   # safe to re-run until it succeeds

              #{state["from_hostname"]} is still serving all traffic.  Nothing is at risk yet.
            EOS
          when "prepared"
            return <<~EOS if state["window_open"]
              A previous --copy-db did not finish.  #{state["from_hostname"]} may have puma, the workers
              and cron stopped, it is showing the maintenance page, and #{state["to_hostname"]} may hold
              part of the copy.

                subspace upgrade #{env} --copy-db   # copy again, overwriting #{state["to_hostname"]}'s database
                subspace upgrade #{env} --abort     # or back out: destroy #{state["to_hostname"]},
                                                    # restart #{state["from_hostname"]}
            EOS

            <<~EOS
              #{state["to_hostname"]} is provisioned at #{inventory.hosts[state["to_hostname"]]&.vars&.dig("ansible_host")} (#{state["to_ami"]}#{", ubuntu #{state["ubuntu_release"]}" if state["ubuntu_release"]}).

                1. bundle exec cap #{env}_upgrade deploy
                   Don't push to the branch #{env} deploys from until --copy-db is done, so #{state["to_hostname"]}
                   stays on the commit #{state["from_hostname"]} runs (--copy-db refuses if they differ)
                2. Verify the app: ssh in, check the logs, and browse https://#{to_public_ip}/ (expect a
                   certificate warning), or map your domain to it in /etc/hosts for a faithful test
                3. subspace upgrade #{env} --copy-db

              #{state["from_hostname"]} is still serving all traffic.  Nothing is at risk yet.
            EOS
          when "copied"
            <<~EOS
              #{state["from_hostname"]}'s database is now on #{state["to_hostname"]}, which is running the
              real data on its own address.  #{state["from_hostname"]} has puma, the workers and cron
              stopped and is showing the maintenance page, so nothing is writing to either database.
              #{redis_drain_note([state["from_hostname"]]) if runs_redis?}
                1. Verify #{state["to_hostname"]} against the real data: https://#{to_public_ip}/ (expect a
                   certificate warning), or map your domain to it in /etc/hosts for a faithful test
                   Don't deploy to #{env}_upgrade until --cutover is done: a deploy restarts
                   #{state["to_hostname"]}'s workers, which would run the copied jobs early
                2. subspace upgrade #{env} --cutover   # move the elastic IP, end the window
                   subspace upgrade #{env} --abort     # or back out: destroy #{state["to_hostname"]},
                                                       # restart #{state["from_hostname"]}

              The window is open, so users are seeing the maintenance page until you do one or
              the other.  Both are still safe: nothing has written to #{state["from_hostname"]} since
              its app stopped.
            EOS
          when "cutting_over"
            <<~EOS
              A previous --cutover did not finish.  The elastic IP may already point at
              #{state["to_hostname"]}, so it may be taking writes and there is no --abort.

                subspace upgrade #{env} --cutover   # finish moving the elastic IP
            EOS
          when "cutover"
            <<~EOS
              #{state["to_hostname"]} is live on the elastic IP, and #{base_stage_path} now deploys to it.
              #{state["from_hostname"]} is still running with the data it had at cutover.
              #{redis_drain_note([state["from_hostname"]]) if runs_redis?}
                subspace upgrade #{env} --stop        # dump #{state["from_hostname"]}'s database and stop it, so anything still using it breaks now
            EOS
          when "stopping"
            <<~EOS
              A previous --stop did not finish.  #{state["from_hostname"]} may already be stopped.
              Its database was dumped to #{state["backup_path"]}.

                subspace upgrade #{env} --stop        # finish stopping #{state["from_hostname"]}
            EOS
          when "stopped"
            <<~EOS
              #{state["from_hostname"]} is stopped but not destroyed, and its database was dumped to
              #{state["backup_path"]}.  Check that #{env} still works and that jobs still run; if anything
              broke, start #{state["from_hostname"]} again from the AWS console.

                subspace upgrade #{env} --finalize    # destroy #{state["from_hostname"]} for good
            EOS
          when "finalizing"
            <<~EOS
              A previous --finalize did not finish.  #{state["from_hostname"]} may already be destroyed.
              Its database was dumped to #{state["backup_path"]}.

                subspace upgrade #{env} --finalize   # finish destroying #{state["from_hostname"]}
            EOS
          when "aborting"
            <<~EOS
              #{state["from_hostname"]} is back in service.  #{state["to_hostname"]} (slot #{state["to_slot"]}) has not been destroyed yet.

                subspace upgrade #{env} --abort   # destroy #{state["to_hostname"]}
            EOS
          when "finalized" then "Nothing.  This upgrade is done -- commit the config diff and delete #{State.path_for env}."
          end
        end

        def migration_instructions
          <<~EOS
            To migrate #{env} (one time, ~5 minutes, no downtime):

              1. Re-vendor the module:
                   subspace upgrade #{env} --revendor       # copies the module from subspace #{Subspace::VERSION}
              2. Install the vendored module:
                   terraform init -upgrade
              3. In #{config.path} replace
                   instance_ami = <your current instance_ami>
                   instance_type = <your current instance_type>
                   instance_hostname = <your current instance_hostname>
                   instance_volume_size = <your current instance_volume_size>
                 with
                   instances = {
                     "1" = {
                       hostname      = <your current instance_hostname>
                       ami           = <your current instance_ami>
                       instance_type = <your current instance_type>
                       volume_size   = <your current instance_volume_size>
                     }
                   }
                 Keep every value as it is today; only the format changes.
                   active_instance = "1"
              4. Re-export the module's outputs at the root of that same file, so
                 `terraform output` can see them:
                   output "inventory"          { value = module.#{config.module_name}.inventory }
                   output "instances"          { value = module.#{config.module_name}.instances }
                   output "active_instance"    { value = module.#{config.module_name}.active_instance }
                   output "allow_instance_ssh" { value = module.#{config.module_name}.allow_instance_ssh }
              5. Move the existing instance into its new state address:
                   terraform state mv 'module.#{config.module_name}.aws_instance.single' 'module.#{config.module_name}.aws_instance.single["1"]'
              6. terraform plan   # MUST show "No changes".  If it shows a replacement, stop
                                  # and ask -- do not apply.

            Or paste this into a Claude session to have it walk you through the migration:
              Follow #{MIGRATION_SKILL}
          EOS
        end
      end
    end
  end
end
