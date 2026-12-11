class Subspace::Commands::Completion < Subspace::Commands::Base
  def initialize(args, options)
    shell = args.first
    unless ["bash", "zsh"].include?(shell)
      say "Unsupported shell '#{shell}'. Try subspace completion [bash|zsh]"
      exit 1
    end
    commands = Commander::Runner.instance.commands.keys
    template = ERB.new File.read(File.join(gem_path, "template", "completion", "subspace.#{shell}.erb")), trim_mode: '-'
    puts template.result(binding)
  end
end
