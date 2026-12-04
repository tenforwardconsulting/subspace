module Subspace
  module Upgrade
    class Oxenwagen < Base
      module Slots
        private

        def add_next_instances!
          state["to_ami"] = target_ami
          state["ubuntu_release"] = options.ami ? options.ubuntu_release : ubuntu_release
          %w[web worker].each { |kind| plan_slots! kind }
          state.save

          %w[web worker].each do |kind|
            slots_for(kind).each do |from_slot, slot|
              say "Upgrading #{template} #{env}: #{kind} slot #{from_slot} (#{slot["from_hostname"]}) => slot #{slot["to_slot"]} (#{slot["to_hostname"]})"
            end
          end
        end

        def plan_slots!(kind)
          map = "#{kind}_instances"
          existing = config.instances map
          taken = existing.values.map { |attributes| TerraformConfig.unquote attributes["hostname"] }
          next_key = existing.keys.map(&:to_i).max.to_i
          slots = {}

          existing.each do |from_slot, attributes|
            next_key += 1
            from_hostname = TerraformConfig.unquote attributes["hostname"]
            to_hostname = next_hostname from_hostname, taken
            taken << to_hostname
            slots[from_slot] = {
              "to_slot" => next_key.to_s,
              "from_hostname" => from_hostname,
              "to_hostname" => to_hostname,
            }
            config.add_instance next_key.to_s,
              attributes.merge("hostname" => %("#{to_hostname}"), "ami" => %("#{state["to_ami"]}")),
              map
          end

          state["#{kind}_slots"] = slots
        end

        # dev-web1 => dev-web3 when dev-web2 is taken.  The slot key and the hostname number are
        # independent, so derive the name from the host being replaced rather than from the key.
        def next_hostname(from_hostname, taken)
          abort "Could not derive a hostname from '#{from_hostname}'.  Rename it to end in a number." unless from_hostname.match?(/\d\z/)

          hostname = from_hostname
          hostname = hostname.sub(/(\d+)\z/) { $1.succ } while taken.include? hostname
          hostname
        end

        def slots_for(kind)
          state["#{kind}_slots"].to_h
        end

        def from_slots(kind)
          slots_for(kind).keys
        end

        def to_slots(kind)
          slots_for(kind).values.map { |slot| slot["to_slot"] }
        end

        def from_hostnames(*kinds)
          hostnames kinds, "from_hostname"
        end

        def to_hostnames(*kinds)
          hostnames kinds, "to_hostname"
        end

        def hostnames(kinds, key)
          kinds = %w[web worker] if kinds.empty?
          kinds.flat_map { |kind| slots_for(kind).values.map { |slot| slot[key] } }
        end

        def from_instance_ids(kind)
          instance_ids kind, from_slots(kind)
        end

        def to_instance_ids(kind)
          instance_ids kind, to_slots(kind)
        end

        def instance_ids(kind, slots)
          output = terraform.output "#{kind}_instances"
          slots.map { |slot| output.fetch(slot).fetch("id") }
        end

        def slot_changes(kind, slots, actions)
          RESOURCES_PER_SLOT.fetch(kind).product(slots).to_h do |resource, slot|
            [address(%(#{resource}["#{slot}"])), actions]
          end
        end
      end
    end
  end
end
