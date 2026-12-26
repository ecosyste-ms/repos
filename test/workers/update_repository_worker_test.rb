require "test_helper"

class UpdateRepositoryWorkerTest < ActiveSupport::TestCase
  test "a missing rename target keeps its history and receives only one retry" do
    repo = create(:github_repository, uuid: "1234")
    target = create(:github_org_repository, host: repo.host, uuid: "5678")
    Hosts::Github.any_instance.stubs(:fetch_repository).with(repo.uuid).returns(
      { uuid: repo.uuid, full_name: target.full_name, created_at: repo.created_at }
    )
    Hosts::Github.any_instance.stubs(:fetch_repository).with(target.uuid).raises(Octokit::NotFound)
    UpdateRepositoryWorker.expects(:perform_in).with(1.day, target.id, true).once

    original_name = repo.full_name
    UpdateRepositoryWorker.new.perform(repo.id, true)
    UpdateRepositoryWorker.new.perform(target.id, true)
    assert_equal original_name, repo.reload.full_name
    assert_equal "Removed", target.reload.status
  end

  test "a reused Bitbucket name cannot restore another project's history" do
    repo = create(:bitbucket_repository, uuid: "original", status: "Removed")
    Hosts::Bitbucket.any_instance.expects(:fetch_repository).with(repo.full_name).returns(
      { uuid: "replacement", full_name: repo.full_name, created_at: Time.current }
    )

    UpdateRepositoryWorker.new.perform(repo.id, true)
    assert_equal "Removed", repo.reload.status
    assert_equal "original", repo.uuid
  end
end
