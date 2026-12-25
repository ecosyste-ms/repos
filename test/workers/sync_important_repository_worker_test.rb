require "test_helper"

class SyncImportantRepositoryWorkerTest < ActiveSupport::TestCase
  test "a critical fork can refresh before the normal weekly cooldown" do
    repo = create(:github_repository, private: false, fork: true, last_synced_at: 2.days.ago)
    Hosts::Github.any_instance.expects(:update_from_host).with(repo)
    SyncImportantRepositoryWorker.new.perform(repo.id, "critical")
  end

  test "other interesting repositories refresh after a week" do
    repo = create(:github_repository, private: false, last_synced_at: 6.days.ago)
    worker = SyncImportantRepositoryWorker.new
    Hosts::Github.any_instance.expects(:update_from_host).with(repo).once
    worker.perform(repo.id, "interesting")
    travel 2.days do
      worker.perform(repo.id, "interesting")
    end
  end

  test "rechecks freshness and visibility when the job runs" do
    repo = create(:github_repository, private: false, last_synced_at: 1.hour.ago)
    Repository.any_instance.expects(:sync).never
    worker = SyncImportantRepositoryWorker.new
    worker.perform(repo.id, "critical")
    repo.update!(private: true, last_synced_at: nil)
    worker.perform(repo.id, "critical")
    worker.perform(-1, "critical")
  end
end
