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

  test "a missing critical repository keeps its data and can recover on the scheduled retry" do
    repo = create(:github_repository, private: false, uuid: "1234", last_synced_at: 2.days.ago)
    tag = create(:tag, repository: repo)
    client = mock
    Hosts::Github.any_instance.stubs(:api_client).returns(client)
    client.expects(:repo).with(1234, anything).raises(Octokit::NotFound)
    UpdateRepositoryWorker.expects(:perform_in).with(1.day, repo.id, true).once

    SyncImportantRepositoryWorker.new.perform(repo.id, "critical")
    assert_equal "Removed", repo.reload.status
    refute Repository.visible_for_listing.exists?(repo.id)

    client.expects(:repo).with(1234, anything).returns({ id: 1234, full_name: repo.full_name,
      created_at: repo.created_at, private: false, owner: { login: repo.owner } })
    travel 1.day do
      UpdateRepositoryWorker.new.perform(repo.id, true)
    end
    assert_nil repo.reload.status
    assert Repository.visible_for_listing.exists?(repo.id)
    assert_equal tag.id, repo.tags.sole.id
  end
end
