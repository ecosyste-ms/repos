require "test_helper"
require_relative "../support/topic_mirror"

class HostPopularityTest < ActiveSupport::TestCase
  include TopicMirror
  setup :setup_clickhouse
  teardown :teardown_clickhouse

  setup do
    execute(<<~SQL)
      CREATE TABLE hosts (
        id Int64, kind Nullable(String), _peerdb_is_deleted UInt8, _peerdb_version UInt64
      ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
    execute("INSERT INTO hosts VALUES (1,'GitLab',0,1),(2,'gitlab',0,1),(3,'forgejo',0,1),(4,'bitbucket',0,1)")
  end

  def popularity(min_host: 500)
    sql = Rails.root.join("lib/clickhouse/host_popularity.sql").read
    @client.query(sql, source: @database, min_host: min_host).index_by { |row| row.values_at("host_id", "stars") }
  end

  test "switches at the host threshold and gives ties across hosts the same rank" do
    execute("INSERT INTO hosts VALUES (5,'GITLAB',0,1)")
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, full_name, stargazers_count, fork, archived) VALUES
      (1,1,'a/top',30,false,false), (2,1,'a/fork',20,true,false), (3,1,'a/old',20,false,true),
      (4,2,'b/tie',20,false,false), (5,2,'b/last',10,false,false), (6,3,'c/top',90,false,false),
      (7,5,'d/top',25,false,false), (8,5,'d/tie',20,false,false)
    SQL
    rows = popularity(min_host: 3)
    assert_equal 2, rows[[1, 20]]["repositories"].to_i
    assert_equal false, rows[[1, 20]]["use_kind"]
    assert_in_delta 100.0 / 3, rows[[1, 20]]["top_percent"]
    assert_equal true, rows[[2, 20]]["use_kind"]
    assert_equal 4, rows[[2, 20]]["kind_total"].to_i
    assert_equal 0, rows[[5, 25]]["top_percent"]
    assert_equal 25, rows[[2, 20]]["top_percent"]
    assert_equal 25, rows[[5, 20]]["top_percent"]
    assert_equal 75, rows[[2, 10]]["top_percent"]
    assert_equal 0, rows[[3, 90]]["top_percent"]

    pooled = popularity
    assert_in_delta 200.0 / 7, pooled[[1, 20]]["top_percent"]
    assert_in_delta 200.0 / 7, pooled[[2, 20]]["top_percent"]
  end

  test "the top one percent includes a whole tie that crosses the cutoff" do
    execute(<<~SQL)
      INSERT INTO repositories (id, full_name, stargazers_count)
      SELECT number, concat('org/', toString(number)), multiIf(number = 0, 30, number <= 2, 20, 10)
      FROM numbers(200)
    SQL
    rows = popularity(min_host: 200)
    assert_equal 0.5, rows[[1, 20]]["top_percent"]
    assert_equal 1.5, rows[[1, 10]]["top_percent"]
    assert_equal 3, rows.values.select { |row| row["top_percent"] < 1 }.sum { |row| row["repositories"].to_i }
  end

  test "only current public starred rows on live hosts have percentiles" do
    execute("SYSTEM STOP MERGES repositories")
    execute("SYSTEM STOP MERGES hosts")
    execute("INSERT INTO hosts VALUES (3,'forgejo',1,2)")
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, full_name, stargazers_count, _peerdb_version) VALUES
      (1,1,'a/live',12,1), (2,1,'a/private',11,1), (4,1,'a/deleted',9,1)
    SQL
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, full_name, stargazers_count, private, status, _peerdb_is_deleted, _peerdb_version) VALUES
      (1,1,'a/live',7,false,NULL,0,2), (2,1,'a/private',11,true,NULL,0,2),
      (3,1,'a/removed',10,false,'Removed',0,1), (4,1,'a/deleted',9,false,NULL,1,2),
      (5,1,'a/zero',0,false,NULL,0,1), (6,4,'b/unknown',NULL,false,NULL,0,1),
      (7,3,'c/deleted-host',8,false,NULL,0,1), (8,5,'d/missing-host',8,false,NULL,0,1)
    SQL
    rows = popularity
    assert_equal [[1, 7]], rows.keys
    assert_equal 1, rows[[1, 7]]["kind_total"].to_i
  end

  test "missing names and kinds do not contribute to the forge population" do
    execute("INSERT INTO hosts VALUES (5,NULL,0,1),(6,'',0,1)")
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, full_name, stargazers_count) VALUES
      (1,1,'a/live',7), (2,1,NULL,10), (3,1,'',10),
      (4,5,'b/null-kind',11), (5,6,'c/empty-kind',12)
    SQL
    rows = popularity
    assert_equal [[1, 7]], rows.keys
    assert_equal 0, rows[[1, 7]]["top_percent"]
  end
end
