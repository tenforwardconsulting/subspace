class Subspace::Commands::Hosts < Subspace::Commands::Base
  def initialize(args, options)
    puts inventory.hosts.keys
  end
end
