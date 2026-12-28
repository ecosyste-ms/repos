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
        { path_with_namespace: "org/active", last_activity_at: 90.minutes.ago.iso8601 },
        { path_with_namespace: "org/old", last_activity_at: 91.minutes.ago.iso8601 }
      ]
      stub_request(:get, "https://gitlab.com/api/v4/projects")
        .with(query: hash_including("order_by" => "last_activity_at", "sort" => "desc", "page" => "1"))
        .to_return(body: projects.to_json, headers: { "Content-Type" => "application/json" })

      host.sync_recently_changed_repos_async
      assert_equal [[host.id, "org/active"]], SyncRepositoryWorker.jobs.map { |job| job["args"] }
    end
  end

  test "authenticated GitLab polls across pages until the explicit cutoff" do
    host = create(:gitlab_host)
    host.host_instance.stubs(:api_token).returns("test-token")
    stub_request(:get, %r{https://gitlab.com/api/v4/projects}).with { |request| !request.headers.key?("Private-Token") }
      .to_return(status: 401, body: "{}", headers: { "Content-Type" => "application/json" })
    [5.minutes, 20.minutes].each_with_index do |age, index|
      projects = [{ path_with_namespace: "org/project#{index}", last_activity_at: age.ago.iso8601 }]
      stub_request(:get, "https://gitlab.com/api/v4/projects")
        .with(query: hash_including("order_by" => "last_activity_at", "sort" => "desc", "page" => (index + 1).to_s),
              headers: { "Private-Token" => "test-token" })
        .to_return(body: projects.to_json, headers: { "Content-Type" => "application/json" })
    end

    host.sync_recently_changed_repos_async(15.minutes)
    assert_equal [[host.id, "org/project0"]], SyncRepositoryWorker.jobs.map { |job| job["args"] }
  end

  test "GitLab stops paging at 1,000 distinct active projects" do
    host = create(:gitlab_host)
    host.host_instance.stubs(:api_token).returns(nil)
    url = "https://gitlab.com/api/v4/projects"
    timestamp = Time.current.iso8601
    11.times do |index|
      projects = 100.times.map do |offset|
        { path_with_namespace: "org/project#{index * 99 + offset}", last_activity_at: timestamp }
      end
      stub_request(:get, url).with(query: hash_including("page" => (index + 1).to_s))
        .to_return(body: projects.to_json, headers: { "Content-Type" => "application/json" })
    end

    host.sync_recently_changed_repos_async

    assert_equal 1_000, SyncRepositoryWorker.jobs.size
    assert_equal [host.id, "org/project999"], SyncRepositoryWorker.jobs.last["args"]
    assert_requested :get, %r{https://gitlab.com/api/v4/projects}, times: 11
  end

  test "Gitea filters the boundary page and deduplicates names across pages" do
    host = create(:gitea_host)
    pages = [
      [{ full_name: "org/one", updated_at: 1.minute.ago.iso8601 }],
      [{ full_name: "org/one", updated_at: 1.minute.ago.iso8601 },
       { full_name: "org/two", updated_at: 25.minutes.ago.iso8601 },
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

  test "Forgejo includes the cutoff second and ignores invalid timestamps" do
    host = create(:forgejo_host)
    travel_to(Time.current.change(usec: 500_000), with_usec: true) do
      data = [
        { full_name: "org/missing" },
        { full_name: "org/invalid", updated_at: "bad" },
        { full_name: "org/active", updated_at: 30.minutes.ago.iso8601 },
        { full_name: "org/old", updated_at: (30.minutes.ago - 1.second).iso8601 }
      ]
      stub_request(:get, "https://codeberg.org/api/v1/repos/search")
        .with(query: { sort: "updated", order: "desc", page: 1, limit: 100 })
        .to_return(body: { data: data }.to_json, headers: { "Content-Type" => "application/json" })

      host.sync_recently_changed_repos_async
      assert_equal [[host.id, "org/active"]], SyncRepositoryWorker.jobs.map { |job| job["args"] }
    end
  end
end
