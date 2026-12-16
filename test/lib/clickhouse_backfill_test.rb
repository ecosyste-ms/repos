require "test_helper"
require_relative "../../lib/clickhouse/backfill"

class ClickhouseBackfillTest < ActiveSupport::TestCase
  setup do
    @source = ActiveRecord::Base.connection.raw_connection
    @directory = Dir.mktmpdir
    @checkpoint = File.join(@directory, "progress.json")
    @client = ClickhouseClient.new(url: "http://clickhouse.test", database: "mirror", user: "test", password: "test", backfill: true)
  end

  teardown do
    FileUtils.remove_entry(@directory)
  end

  def loader(table = "dependencies", batch_size: 2)
    Clickhouse::Backfill.new(@source, @client, table: table, checkpoint: @checkpoint,
                              slot: "test_slot", publication: "test_publication", batch_size: batch_size)
  end

  test "requires an active slot and publication before creating a checkpoint" do
    error = assert_raises(RuntimeError) { loader.run }
    assert_match "slot or published table unavailable", error.message
    refute File.exist?(@checkpoint)
  end

  test "refuses overlapping runs on the same checkpoint" do
    File.open("#{@checkpoint}.lock", "w") do |file|
      file.flock(File::LOCK_EX)
      assert_match "already running", assert_raises(RuntimeError) { loader.run }.message
    end
  end

  test "failed insert retries the unacknowledged range with the original upper bound" do
    Dependency.insert_all!([{ id: 1, package_name: "one" }, { id: 4_000_000_000, package_name: "four" }], record_timestamps: true)
    backfill = loader(batch_size: 1)
    backfill.stubs(:verify).returns("first mirror")
    request = stub_request(:post, %r{http://clickhouse.test/}).to_return({ status: 200 }, { status: 503 }, { status: 200 })
    capture_io { assert_raises(ClickhouseClient::Error) { backfill.run } }
    assert_equal 1, JSON.parse(File.read(@checkpoint)).fetch("after")
    Dependency.insert_all!([{ id: 4_000_000_001, package_name: "five" }], record_timestamps: true)
    capture_io { backfill.run }
    assert_requested request, times: 3
    assert_equal [4_000_000_000, 2], JSON.parse(File.read(@checkpoint)).values_at("after", "rows")

    backfill.stubs(:verify).returns("replacement mirror")
    assert_match "source or mirror changed", assert_raises(RuntimeError) { backfill.run }.message
  end

  test "splits oversized batches and stops at a single oversized row" do
    Dependency.insert_all!([600, 600, 1100].each_with_index.map { |size, i| { id: i + 1, package_name: "x" * size } }, record_timestamps: true)
    backfill = loader
    backfill.stubs(:verify).returns("mirror")
    batches = []
    stub_request(:post, %r{http://clickhouse.test/}).to_return do |request|
      batches << Zlib.gunzip(request.body).lines.map { |line| JSON.parse(line).first }
      { status: 200 }
    end
    stub_const(Clickhouse::Backfill, :MAX_BATCH_BYTES, 1000) do
      capture_io do
        backfill.run(max_batches: 1)
        assert_equal 1, JSON.parse(File.read(@checkpoint)).fetch("after")
        assert_match "id 3 exceeds", assert_raises(RuntimeError) { backfill.run }.message
      end
    end
    assert_equal [[1], [2]], batches
    assert_equal 2, JSON.parse(File.read(@checkpoint)).fetch("after")
  end

  test "repository-only backfill preserves newer PeerDB changes and topic arrays" do
    skip "set CLICKHOUSE_TEST_URL to run the integration test" unless ENV["CLICKHOUSE_TEST_URL"]
    database = "repos_test_#{SecureRandom.hex(8)}"
    url = ENV.fetch("CLICKHOUSE_TEST_URL")
    WebMock.disable_net_connect!(allow: url)
    admin = Faraday.new(url: url) { |http| http.response :raise_error }
    admin.post("", "CREATE DATABASE #{database}")
    begin
      admin.post("", <<~SQL)
        CREATE TABLE #{database}.repositories (
          id Int64, host_id Nullable(Int32), uuid Nullable(String), full_name Nullable(String), owner Nullable(String),
          topics Array(String), private Nullable(Bool), status Nullable(String), fork Nullable(Bool), archived Nullable(Bool),
          language Nullable(String), stargazers_count Nullable(Int32), forks_count Nullable(Int32), open_issues_count Nullable(Int32),
          subscribers_count Nullable(Int32), tags_count Nullable(Int32), size Nullable(Int32), created_at DateTime64(6),
          updated_at DateTime64(6), pushed_at Nullable(DateTime64(6)), last_synced_at Nullable(DateTime64(6)),
          _peerdb_version UInt64, _peerdb_is_deleted UInt8, _peerdb_synced_at DateTime64(9) DEFAULT now64()
        ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id
      SQL
      admin.post("", "INSERT INTO #{database}.repositories (id, full_name, _peerdb_version, _peerdb_is_deleted) VALUES (2, 'new', 1, 0), (3, 'gone', 1, 1)")
      @source.exec(<<~SQL)
        INSERT INTO repositories (id, full_name, topics, created_at, updated_at)
        VALUES (1, 'org/repo', ARRAY['ruby', NULL, 'c++'], now(), now()),
               (2, 'old', '{}', now(), now()), (3, 'deleted', '{}', now(), now()), (4, 'empty', NULL, now(), now())
      SQL
      @client = ClickhouseClient.new(url: url, database: database, user: "default", password: "", backfill: true)
      backfill = loader("repositories")
      backfill.stubs(:source_identity).returns("active")
      capture_io { backfill.run(max_batches: 1) }
      capture_io { backfill.run }

      reader = ClickhouseClient.new(url: url, database: database, user: "default", password: "")
      rows = reader.query("SELECT full_name, topics FROM repositories FINAL WHERE _peerdb_is_deleted = {flag:UInt8} ORDER BY id", flag: 0)
      assert_equal [["org/repo", ["ruby", "c++"]], ["new", []], ["empty", []]], rows.map { |row| row.values_at("full_name", "topics") }

      admin.post("", "ALTER TABLE #{database}.repositories ADD COLUMN unexpected String")
      assert_match "column mismatch", assert_raises(RuntimeError) { backfill.run }.message
    ensure
      admin.post("", "DROP DATABASE #{database} SYNC")
    end
  ensure
    WebMock.disable_net_connect!
  end
end
