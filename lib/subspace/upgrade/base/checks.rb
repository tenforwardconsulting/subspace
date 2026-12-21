module Subspace
  module Upgrade
    class Base < Subspace::Commands::Base
      module Checks
        def check!(clean_plan: true)
          check_module_version!
          check_module_files!
          check_module_variables!
          check_root_outputs!
          check_state_fingerprint!
          check_clean_plan! if clean_plan
        end

        def check_module_version!
          if manifest.nil?
            fail_check <<~EOS
              #{env} is not on a #{template} module vendored by subspace: no #{ModuleManifest::FILENAME}
              in #{module_dir}.

              #{migration_instructions}
            EOS
          end

          if manifest["template"] != template
            fail_check "#{module_dir} is a #{manifest["template"]} module, not #{template}."
          end

          unless manifest.key? "files"
            fail_check <<~EOS
              #{File.join module_dir, ModuleManifest::FILENAME} predates per-file module management, so subspace can't tell which files are yours.

              Paste this into a Claude session to have it walk you through moving #{env} onto a vendored module:
                Follow #{MIGRATION_SKILL}
            EOS
          end
        end

        def check_module_files!
          return unless ModuleManifest.statuses(template, module_dir).value? :drifted

          module_files_table.each { |line| say line }
          fail_check <<~EOS
            Files in #{module_dir} have changed since subspace vendored them (drifted, above).
            Restore each one, or take it over with `subspace upgrade #{env} --own FILE`, then re-run.
          EOS
        end

        # A manifest can lie about a locally edited module, so check the source itself
        def check_module_variables!
          unless Dir.exist? module_source_dir
            fail_check "#{module_source_dir} does not exist.  Run `terraform init` in #{Terraform.dir_for env} first."
          end

          variables = Dir[File.join(module_source_dir, "*.tf")].map { |file| File.read file }.join
          missing = self.class::REQUIRED_MODULE_VARIABLES.reject do |name|
            variables =~ /^variable\s+"?#{name}"?\s/
          end
          return if missing.empty?

          fail_check <<~EOS
            #{module_source_dir} does not declare #{missing.join(", ")}, so it cannot be upgraded
            even though its manifest claims subspace #{manifest["version"]}.  It has probably been edited locally.

            #{migration_instructions}
          EOS
        end

        # `terraform output` only resolves root outputs, so a root file that does not
        # re-export the module's fails mid-phase rather than here.
        def check_root_outputs!
          source = File.read config.path
          missing = self.class::REQUIRED_ROOT_OUTPUTS.reject do |name|
            source =~ /^output\s+"#{name}"\s*\{/
          end
          return if missing.empty?

          fail_check <<~EOS
            #{config.path} does not re-export #{missing.join(", ")} from module.#{config.module_name}.
            The upgrade reads these with `terraform output`, which only sees root outputs.

            Add, for each one:

              output "inventory" {
                value = module.#{config.module_name}.inventory
              }

            #{migration_instructions}
          EOS
        end

        def check_state_fingerprint!
          addresses = terraform.state_list
          if addresses.empty?
            fail_check "`terraform state list` returned nothing in #{Terraform.dir_for env}.  Has it been applied?"
          end

          missing = self.class::STATE_REQUIRES.reject { |type| addresses.any? { |a| a.include? type } }
          present = self.class::STATE_FORBIDS.select { |type| addresses.any? { |a| a.include? type } }

          if missing.any? || present.any?
            fail_check <<~EOS
              #{env} is recorded as a #{template} environment, but its terraform state does not
              look like one.  Refusing to run a #{template} upgrade against it.

                expected but missing:  #{missing.join(", ")}
                present but forbidden: #{present.join(", ")}
            EOS
          end

          unkeyed = self.class::KEYED_RESOURCES.select do |resource|
            addresses.any? { |address| address.match?(/#{Regexp.escape resource}(\[\d+\])?\z/) }
          end
          return if unkeyed.empty?

          fail_check <<~EOS
            #{env}'s terraform state still holds an unkeyed #{unkeyed.join ", "}.
            Instance slots have to exist before anything can be added beside them.

            #{migration_instructions}
          EOS
        end

        def check_ubuntu_release!
          return if options.ami || options.ubuntu_release

          fail_check "Name the ubuntu release to build the new #{template} servers from, e.g. --ubuntu-release #{Subspace::Ami::DEFAULT_RELEASE}, or give --ami."
        end

        # EC2 only installs the key pair at launch, so a mismatch leaves the new server
        # unreachable with nothing in the plan to show it.
        def check_subspace_key!
          pem = subspace_pem
          authorized = terraform.key_pair_public_key
          fail_check "No aws_key_pair in #{env}'s terraform state to check #{pem} against." if authorized.nil?

          derived, error, status = Open3.capture3("ssh-keygen", "-y", "-P", "", "-f", pem)
          derived, error, status = Open3.capture3("ssh-keygen", "-y", "-f", pem) unless status.success?
          fail_check "Could not read a public key from #{pem}: #{error.strip}" unless status.success?
          return if derived.split[0, 2] == authorized.split[0, 2]

          fail_check <<~EOS
            The aws_key_pair in #{env}'s terraform state is not the public half of #{pem},
            so a new server would not accept it.

            Regenerate the public key and point #{config.path} at it, then apply:
              ssh-keygen -y -f #{pem} > #{pem}.pub
              subspace_public_key = file("../../subspace.pem.pub")
          EOS
        end

        # Uploads on local disk stay behind on the old server when it is destroyed
        def check_remote_storage!
          environment = File.join "config/environments", "#{env}.rb"
          return unless File.exist?(environment) && File.exist?("config/storage.yml")

          service = File.read(environment)[/^\s*config\.active_storage\.service\s*=\s*[:"']?(\w+)/, 1]
          return unless service && YAML.safe_load(File.read("config/storage.yml"), aliases: true).dig(service, "service") == "Disk"

          fail_check <<~EOS
            #{environment} stores Active Storage uploads on local disk (:#{service}).  `subspace upgrade`
            does not copy them to the new server.  Move them to S3 first.
          EOS
        end

        # Tailscale addresses belong to the machine, so the inventory and the capistrano stages
        # survive the elastic IP moving to another server.
        def check_tailscale!
          playbook_path = "config/subspace/#{env}.yml"
          unless File.read(playbook_path).match?(/^\s*-\s*(role:\s*)?tailscale\s*$/)
            fail_check "#{playbook_path} does not include the tailscale role.  `subspace upgrade` needs every server on the tailnet."
          end

          off_tailnet = inventory.groups.fetch(env).host_list.reject do |name|
            tailnet_address? inventory.hosts.fetch(name).vars["ansible_host"]
          end
          return if off_tailnet.empty?

          fail_check <<~EOS
            #{off_tailnet.join(", ")} #{off_tailnet.one? ? "is" : "are"} not addressed by tailscale IP in config/subspace/inventory.yml.
            Set ansible_host to each server's `tailscale ip -4`, and point the server lines in
            config/deploy/#{env}.rb at it too, so neither changes when the elastic IP moves.
          EOS
        end

        def tailnet_address?(address)
          TAILNET.include? IPAddr.new(address.to_s)
        rescue IPAddr::InvalidAddressError
          false
        end

        def check_clean_plan!
          status = terraform.plan_exit_status
          case status
          when 0 then nil
          when 2
            fail_check <<~EOS

              subspace: `terraform plan` for #{env} is not empty.  An upgrade started from a dirty plan
              inherits whatever drift is already there.  Reconcile it first.
            EOS
          else
            fail_check "\nsubspace: `terraform plan` for #{env} failed (exit #{status})."
          end
        end
      end
    end
  end
end
