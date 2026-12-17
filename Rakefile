require "bundler/gem_tasks"
require "rspec/core/rake_task"

RSpec::Core::RakeTask.new(:spec)

task :default => :spec

namespace :module_history do
  desc "Record the bundled terraform module as a version in the module history store"
  task :record, [:template, :label] do |_task, args|
    require "subspace/upgrade/module_history"
    Subspace::Upgrade::ModuleHistory.record args[:template], args[:label]
  end
end
