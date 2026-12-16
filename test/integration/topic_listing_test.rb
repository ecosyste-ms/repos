require "test_helper"
require_relative "../support/topic_mirror"

class TopicListingTest < ActionDispatch::IntegrationTest
  include TopicMirror

  setup do
    @settings = ENV.to_h.slice("CLICKHOUSE_API_TOPICS", "CLICKHOUSE_HTML_TOPICS")
    setup_clickhouse
    ClickhouseClient.stubs(:from_env).returns(@client)
    @github = create(:github_host)
    @gitlab = create(:gitlab_host)
    @first = create(:repository, host: @github, private: false, topics: %w[ruby rails], last_synced_at: Time.current)
    @second = create(:repository, host: @github, private: false, topics: %w[ruby rails], fork: true)
    @third = create(:repository, host: @gitlab, private: false, topics: %w[ruby cli], archived: true)
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, topics, stargazers_count, fork, archived, created_at, updated_at, last_synced_at) VALUES
      (#{@first.id}, #{@github.id}, ['ruby','rails'], 20, false, false, '2025-02-01', '2025-03-01', '2025-04-01'),
      (#{@second.id}, #{@github.id}, ['ruby','rails'], 30, true, false, '2025-01-01', '2025-03-01', NULL),
      (#{@third.id}, #{@gitlab.id}, ['ruby','cli'], 10, false, true, '2025-02-01', '2025-02-01', '2025-04-01')
    SQL
    rebuild
  end

  teardown do
    %w[CLICKHOUSE_API_TOPICS CLICKHOUSE_HTML_TOPICS].each { |key| ENV[key] = @settings[key] }
    teardown_clickhouse
  end

  test "API rollout keeps HTML and other topics disabled and returns ordered pages and related topic objects" do
    ENV["CLICKHOUSE_API_TOPICS"] = "python, ruby"
    get topic_path("ruby")
    assert_response :gone
    get api_v1_topic_path("rails", clickhouse: true)
    assert_equal [], response.parsed_body["repositories"]

    get api_v1_topic_path("ruby", sort: "stargazers_count", order: "asc", page: 2, per_page: 1)
    assert_response :success
    data = response.parsed_body
    assert_equal 3, data["repositories_count"]
    assert_equal [@first.full_name], data["repositories"].pluck("full_name")
    assert_equal({ "name" => "rails", "repositories_count" => 2, "topic_url" => api_v1_topic_url("rails") },
                 data["related_topics"].first)
    assert_includes response.headers["Cache-Control"], "public"

    get api_v1_host_topic_path(@github, "ruby")
    assert_equal [@second.id, @first.id], response.parsed_body["repositories"].pluck("id")
    assert_equal ["rails"], response.parsed_body["related_topics"].pluck("name")
  end

  test "global related links open topics containing punctuation and mixed case" do
    ENV["CLICKHOUSE_HTML_TOPICS"] = "*"
    labels = %w[c++ Node.js HTML/CSS c#]
    @first.update_columns(topics: ["ruby", *labels])
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, topics, _peerdb_version)
      VALUES (#{@first.id}, #{@github.id}, ['ruby','c++','Node.js','HTML/CSS','c#'], 1)
    SQL
    rebuild
    get topic_path("ruby")
    links = css_select("a.list-group-item").index_by { |link| link.text.strip.split.first }
    labels.each do |label|
      get links.fetch(label)["href"]
      assert_response :success
      assert_select "#repository_#{@first.id}"
    end
  end

  test "enabled detail routes require revalidation after one minute at browsers and shared caches" do
    ENV["CLICKHOUSE_HTML_TOPICS"] = ENV["CLICKHOUSE_API_TOPICS"] = "ruby"
    [topic_path("ruby"), topic_host_path(@github, topic: "ruby"),
     api_v1_topic_path("ruby"), api_v1_host_topic_path(@github, "ruby")].each do |path|
      get path
      assert_response :success
      %w[Cache-Control CDN-Cache-Control].each do |header|
        directives = response.headers.fetch(header).split(/,\s*/)
        assert_includes directives, "max-age=60"
        assert_includes directives, "must-revalidate"
        refute_match(/stale-/, response.headers[header])
      end
    end
  end

  test "API filters apply to totals, repositories and related topics" do
    ENV["CLICKHOUSE_API_TOPICS"] = "*"
    [{ fork: false, archived: false },
     { created_after: "2025-01-01T00:00:00Z", updated_after: "2025-02-01T01:00:00+01:00" }].each do |filters|
      get api_v1_topic_path("ruby", **filters)
      assert_response :success
      assert_equal 1, response.parsed_body["repositories_count"]
      assert_equal [@first.id], response.parsed_body["repositories"].pluck("id")
      assert_equal [1], response.parsed_body["related_topics"].pluck("repositories_count")
    end
    get api_v1_topic_path("ruby", sort: "id; SELECT 1")
    assert_response :bad_request
  end

  test "HTML ranks global results and restricts host pages to synced repositories" do
    ENV["CLICKHOUSE_HTML_TOPICS"] = "ruby"
    get topic_path("ruby")
    assert_response :success
    assert_equal [@second, @first, @third], assigns(:repositories)
    assert_select "a[href=?]", topic_path("rails")
    get topic_host_path(@github, topic: "ruby")
    assert_response :success
    assert_equal [@first], assigns(:repositories)
    assert_select "a[href=?]", topic_host_path(@github, topic: "rails")
    get api_v1_topic_path("ruby")
    assert_equal [], response.parsed_body["repositories"]
  end

  test "rechecks visibility against current Postgres rows before rendering" do
    ENV["CLICKHOUSE_API_TOPICS"] = "*"
    @first.update_columns(private: true)
    @second.update_columns(status: "Removed")
    create(:owner, host: @gitlab, login: @third.owner.upcase, hidden: true)
    get api_v1_topic_path("ruby")
    assert_response :success
    assert_empty response.parsed_body["repositories"]

    @first.update_columns(private: false, topics: ["python"])
    @second.update_columns(status: nil, topics: %w[ruby blocked])
    Repository.stubs(:blocked_topics).returns(["blocked"])
    get api_v1_topic_path("ruby")
    assert_empty response.parsed_body["repositories"]
  end

  test "missing serving table gives an uncached failure" do
    ENV["CLICKHOUSE_API_TOPICS"] = "*"
    execute("DROP TABLE topic_repositories")
    get api_v1_topic_path("ruby")
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]
  end
end
