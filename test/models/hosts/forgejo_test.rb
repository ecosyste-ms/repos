# frozen_string_literal: true

require 'test_helper'

module Hosts
  class ForgejoTest < ActiveSupport::TestCase
    context 'Codeberg rate limiting' do
      setup do
        @host = create(:host, name: 'codeberg.org', url: 'https://codeberg.org', kind: 'forgejo')
        Hosts::Forgejo.any_instance.stubs(:api_token).returns('test-token')
        @users_url = 'https://codeberg.org/api/v1/users/someone'
        stub_request(:get, @users_url).to_return(status: 429, headers: { 'Retry-After' => '60' })
      end

      should 'raise a 429 from an owner sync without sleeping in the worker thread' do
        Faraday::Request.any_instance.expects(:sleep).never

        assert_raises(CodebergRateLimitUnavailable) { SyncOwnerWorker.new.perform(@host.id, 'someone') }

        assert_requested :get, @users_url, times: 1
      end
    end
  end
end
