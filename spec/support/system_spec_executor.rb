# frozen_string_literal: true

# rspec-rails 8.1.1 wraps every example in Rails.application.executor when
# config.active_support.executor_around_test_case is true (default since
# load_defaults 7.0). This app also sets config.allow_concurrency = false in
# test, which registers a Monitor on that executor.
#
# The Monitor is reentrant on the test thread, so request specs and rack_test
# system specs still pass. Cuprite serves the app from a Puma thread, which
# blocks entering the Monitor held by the example. The browser then reports
# Capybara::Cuprite::PendingConnectionsError / Ferrum::TimeoutError.
#
# Skip the executor wrap for system specs so the Puma thread can enter the
# executor, matching rspec-rails 8.1.0 behavior for those examples. Keep the
# wrap for same-thread examples. CurrentAttributes still need the pre-8.1.1
# test helpers on system specs because the executor is no longer clearing them.
module SkipRailsExecutorAroundSystemSpecs
  def executor_around_test_case?
    example = RSpec.current_example
    return false if example&.metadata&.[](:type) == :system

    super
  end
end

if defined?(RSpec::Rails::RailsExampleGroup)
  RSpec::Rails::RailsExampleGroup.singleton_class.prepend(SkipRailsExecutorAroundSystemSpecs)

  RSpec.configure do |config|
    config.include ActiveSupport::CurrentAttributes::TestHelper, type: :system
    config.include ActiveSupport::ExecutionContext::TestHelper, type: :system
  end
end
