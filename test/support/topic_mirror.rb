module TopicMirror
  def setup_clickhouse
    skip "set CLICKHOUSE_TEST_URL to run the integration test" unless ENV["CLICKHOUSE_TEST_URL"]
    url = ENV.fetch("CLICKHOUSE_TEST_URL")
    WebMock.disable_net_connect!(allow: url)
    @database = "topics_test_#{SecureRandom.hex(8)}"
    @admin = Faraday.new(url: url) { |http| http.response :raise_error }
    @admin.post("", "CREATE DATABASE #{@database}")
    @client = ClickhouseClient.new(url: url, database: @database, user: "default", password: "")
    execute(<<~SQL)
      CREATE TABLE repositories (
        id Int64, host_id Nullable(Int32) DEFAULT 1, topics Array(String), full_name Nullable(String),
        private Nullable(Bool) DEFAULT false, status Nullable(String), stargazers_count Nullable(Int32),
        pushed_at Nullable(DateTime64(6)), updated_at DateTime64(6), last_synced_at Nullable(DateTime64(6)),
        created_at DateTime64(6), forks_count Nullable(Int32), open_issues_count Nullable(Int32),
        subscribers_count Nullable(Int32), size Nullable(Int32), language Nullable(String), tags_count Nullable(Int32),
        fork Nullable(Bool) DEFAULT false, archived Nullable(Bool) DEFAULT false,
        _peerdb_is_deleted UInt8, _peerdb_version UInt64
      ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
  end

  def teardown_clickhouse
    @admin.post("", "DROP DATABASE #{@database} SYNC") if @admin
    WebMock.disable_net_connect!
  end

  def execute(sql)
    @admin.post do |request|
      request.params["database"] = @database
      request.params["param_source"] = @database
      request.body = sql
    end
  end

  def rebuild
    Rails.root.join("lib/clickhouse/rebuild_topics.sql").read.split(";").each do |sql|
      execute(sql) unless sql.blank?
    end
  end
end
