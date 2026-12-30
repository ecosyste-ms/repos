require 'test_helper'
require 'rake'

class GharchiveRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('gharchive:import_recent')
    @enabled = ENV.delete('OPENDIGGER_ENABLED')
    @logger = Rails.logger
    @task = Rake::Task['gharchive:import_recent']
    Rake::Task['opendigger:import'].reenable
    CronLock.stubs(:acquire).yields
    travel_to Time.utc(2026, 12, 30, 1, 5)
    GharchiveImporter.any_instance.expects(:import_hour).times(24).returns(true)
  end

  teardown do
    ENV['OPENDIGGER_ENABLED'] = @enabled
    Rails.logger = @logger
    Rake::Task['opendigger:import'].reenable
  end

  test 'only imports GH Archive by default' do
    OpenDiggerImporter.expects(:new).never
    capture_io { @task.execute }
  end

  test 'explicit false keeps OpenDigger disabled' do
    ENV['OPENDIGGER_ENABLED'] = 'false'
    OpenDiggerImporter.expects(:new).never
    capture_io { @task.execute }
  end

  test 'enabling OpenDigger imports only the latest eligible UTC hour' do
    ENV['OPENDIGGER_ENABLED'] = 'true'
    create(:github_host)
    url = 'https://gharchive.open-digger.net/2026-12-29-23.json.gz'
    stub_request(:get, url).to_return(body: ActiveSupport::Gzip.compress("{}\n"))
    key = 'opendigger:imported:2026-12-29-23.json.gz'
    REDIS.expects(:exists?).with(key).returns(false)
    REDIS.expects(:set).with(key, '1', ex: 7.days.to_i)
    capture_io { @task.execute }
    assert_requested :get, url, times: 1
  end

  test 'reports an OpenDigger failure after the usual GH Archive run' do
    ENV['OPENDIGGER_ENABLED'] = 'true'
    OpenDiggerImporter.any_instance.expects(:import).raises(Net::ReadTimeout)
    assert_raises(Net::ReadTimeout) { capture_io { @task.execute } }
  end
end
