require "test_helper"

class Hosts::RecentActivityTest < ActiveSupport::TestCase
  setup do
    SyncRepositoryWorker.clear
  end

  teardown do
    SyncRepositoryWorker.clear
  end

  test "GitLab queues only projects active within the window, including the cutoff" do
    host = create(:gitlab_host)
    host.host_instance.stubs(:api_token).returns(nil)
    freeze_time do
      projects = [
        { path_with_namespace: "org/active", last_activity_at: 15.minutes.ago.iso8601 },
        { path_with_namespace: "org/old", last_activity_at: 16.minutes.ago.iso8601 }
      ]
      stub_request(:get, "https://gitlab.com/api/v4/projects")
        .with(query: hash_including("order_by" => "last_activity_at", "sort" => "desc", "page" => "1"))
        .to_return(body: projects.to_json, headers: { "Content-Type" => "application/json" })

      host.sync_recently_changed_repos_async
      assert_equal [[host.id, "org/active"]], SyncRepositoryWorker.jobs.map { |job| job["args"] }
    end
  end

  test "Gitea filters the boundary page and deduplicates names across pages" do
    host = create(:gitea_host)
    pages = [
      [{ full_name: "org/one", updated_at: 1.minute.ago.iso8601 }],
      [{ full_name: "org/one", updated_at: 1.minute.ago.iso8601 },
       { full_name: "org/two", updated_at: 5.minutes.ago.iso8601 },
       { full_name: "org/old", updated_at: 1.day.ago.iso8601 }]
    ]
    pages.each_with_index do |data, index|
      stub_request(:get, "https://gitea.com/api/v1/repos/search")
        .with(query: { sort: "updated", order: "desc", page: index + 1, limit: 100 })
        .to_return(body: { data: data }.to_json, headers: { "Content-Type" => "application/json" })
    end

    host.sync_recently_changed_repos_async
    assert_equal [[host.id, "org/one"], [host.id, "org/two"]], SyncRepositoryWorker.jobs.map { |job| job["args"] }
  end

  test "Forgejo ignores missing or malformed timestamps and inactive repositories" do
    host = create(:forgejo_host)
    host.host_instance.stubs(:load_repo_names).returns([
      { "full_name" => "org/missing" },
      { "full_name" => "org/invalid", "updated_at" => "bad" },
      { "full_name" => "org/old", "updated_at" => 1.day.ago.iso8601 }
    ])

    host.sync_recently_changed_repos_async
    assert_empty SyncRepositoryWorker.jobs
  end
end
