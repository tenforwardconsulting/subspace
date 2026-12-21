module Subspace
  module Upgrade
    class Oxenwagen < Base
      module LoadBalancer
        private

        def attach!
          attached = config.list_argument "lb_instances"
          done = (to_slots("web") - attached).empty?
          check_lb_record! "lb_attached", done, to_slots("web")
          return if state["lb_attached"]

          config.set_list_argument "lb_instances", attached | to_slots("web")
          apply! slot_changes("lb", to_slots("web"), ["create"])
          record_lb! "lb_attached", true
        end

        def detach!
          attached = config.list_argument "lb_instances"
          done = (from_slots("web") & attached).empty?
          check_lb_record! "lb_detached", done, from_slots("web")
          return if state["lb_detached"]

          config.set_list_argument "lb_instances", attached - from_slots("web")
          apply! slot_changes("lb", from_slots("web"), ["delete"])
          record_lb! "lb_detached", true
        end

        def record_lb!(key, value)
          state[key] = value
          state.save
        end

        # upgrade.yml is written only after an apply lands, so it can only claim a step main.tf
        # does not show if main.tf was edited by hand.  The reverse is a failed or partial apply,
        # which re-applying finishes.
        def check_lb_record!(key, done, slots)
          return unless state[key] && !done

          fail_check <<~EOS
            #{State.path_for env} says #{key} is true, but lb_instances in #{config.path}
            says it has not happened for slot#{"s" unless slots.one?} #{slots.join ", "}.
            One of the two has been edited by hand.  Reconcile them before continuing.
          EOS
        end

        def detach_new!
          attached = config.list_argument "lb_instances"
          unless (to_slots("web") & attached).empty?
            config.set_list_argument "lb_instances", attached - to_slots("web")
            apply! slot_changes("lb", to_slots("web"), ["delete"])
            record_lb! "lb_attached", false
          end
          return unless state.phase == "cutting_over"

          wait_until_drained! to_instance_ids("web") do
            "#{from_hostnames("web").join ", "} #{from_hostnames("web").one? ? "is" : "are"} serving.  " \
              "Re-run `subspace upgrade #{env} --abort` to finish."
          end
        end

        def wait_until_healthy!(instance_ids)
          say "Waiting for AWS to report #{instance_ids.join ", "} healthy in the target group"
          attempts = HEALTH_TIMEOUT / HEALTH_POLL_INTERVAL
          loop do
            states = target_states instance_ids
            return if states.values.all? { |state| state == "healthy" }

            attempts -= 1
            if attempts.zero?
              abort <<~EOS
                AWS has not reported the new web servers healthy within #{HEALTH_TIMEOUT / 60} minutes:
                  #{states.map { |id, state| "#{id} #{state || "not registered"}" }.join "\n  "}
                They are attached but taking no traffic, and #{from_hostnames("web").join ", "}
                #{from_hostnames("web").one? ? "is" : "are"} still serving every request.  Fix them, then re-run
                `subspace upgrade #{env} --cutover` -- or `subspace upgrade #{env} --abort`.
              EOS
            end

            say "  #{states.reject { |_, state| state == "healthy" }.map { |id, state| "#{id} #{state || "not registered"}" }.join ", "}"
            sleep HEALTH_POLL_INTERVAL
          end
        end

        def wait_until_drained!(instance_ids)
          say "Waiting for #{instance_ids.join ", "} to finish draining"
          attempts = HEALTH_TIMEOUT / HEALTH_POLL_INTERVAL
          loop do
            states = target_states(instance_ids).compact
            return if states.empty?

            attempts -= 1
            if attempts.zero?
              abort <<~EOS
                #{states.keys.join ", "} #{states.one? ? "is" : "are"} still registered with the target group after
                #{HEALTH_TIMEOUT / 60} minutes.  #{yield}
              EOS
            end

            say "  #{states.map { |id, state| "#{id} #{state}" }.join ", "}"
            sleep HEALTH_POLL_INTERVAL
          end
        end

        def target_states(instance_ids)
          health = Elb.target_health terraform.output("lb_target_group_arn"), profile: aws_profile, region: config.aws_region
          instance_ids.to_h { |id| [id, health[id]] }
        end
      end
    end
  end
end
