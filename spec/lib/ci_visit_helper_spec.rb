# frozen_string_literal: true

require 'rails_helper'

# Parent whose visit always times out, so the helper's rescue path runs.
class CIVisitFallbackParent
  def initialize(page)
    @page = page
  end

  attr_reader :page

  def visit(_path)
    raise Ferrum::TimeoutError
  end
end

# Includes the helper above the parent so `super` is the timeout.
class CIVisitFallbackSubject < CIVisitFallbackParent
  include CIVisitHelper
end

# Ferrum 0.22 removed Browser#goto. The fallback must call Browser#go_to.
RSpec.describe CIVisitHelper do
  let(:browser) { instance_double(Ferrum::Browser) }
  let(:driver) { instance_double(Capybara::Cuprite::Driver, browser: browser) }
  let(:capybara_page) { instance_double(Capybara::Session, driver: driver) }
  let(:visitor) { CIVisitFallbackSubject.new(capybara_page) }

  before do
    allow(browser).to receive(:go_to)
    allow(capybara_page).to receive(:current_url).and_return(nil)
    allow(capybara_page).to receive(:has_css?).with('body', wait: 5).and_return(true)
    allow(Capybara).to receive(:app_host).and_return('http://127.0.0.1:3000')
  end

  it 'forces navigation with Ferrum::Browser#go_to when the visit times out' do
    visitor.visit('/dashboard')

    expect(browser).to have_received(:go_to).with('http://127.0.0.1:3000/dashboard')
  end

  it 'rejects the removed Ferrum::Browser#goto on a verifying double' do
    expect(Ferrum::Browser.public_method_defined?(:go_to)).to be(true)
    expect(Ferrum::Browser.public_method_defined?(:goto)).to be(false)
    expect { allow(browser).to receive(:goto) }.to raise_error(
      RSpec::Mocks::MockExpectationError, /does not implement the instance method: goto/
    )
  end
end
