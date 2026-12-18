require "test_helper"
require_relative "../support/topic_mirror"

class ClickhouseTopicsTest < ActiveSupport::TestCase
  include TopicMirror
  setup :setup_clickhouse
  teardown :teardown_clickhouse

  def topics(name = "ruby", **filters)
    ClickhouseTopics.new(name, client: @client, **filters)
  end

  test "counts distinct repositories and ranks related topics within the selected scope" do
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, topics, stargazers_count, fork, archived, full_name) VALUES
      (1, 1, ['ruby','ruby','rails','','c++'], 10, false, false, 'org/z'),
      (2, 1, ['ruby','rails'], 10, true, false, 'org/a'),
      (3, 2, ['ruby','cli'], 20, false, true, 'org/b'),
      (4, 1, ['ruby','blocked'], 50, false, false, 'org/hidden'),
      (5, 1, ['ruby'], NULL, false, false, 'org/c')
    SQL
    Repository.stubs(:blocked_topics).returns(["blocked"])
    rebuild

    assert_equal 4, topics.count
    assert_equal [3, 2, 1, 5], topics.ids
    assert_equal [1, 5], topics.ids(page: 2, per_page: 2)
    assert_equal [["rails", 2], ["c++", 1], ["cli", 1]], topics.related
    assert_equal [5, 2, 1], topics(host_id: 1).ids(sort: :id)
    assert_equal [["rails", 2], ["c++", 1]], topics(host_id: 1).related
    assert_equal [1, 5], topics(fork: false, archived: false).ids
    assert_equal [1], topics("c++").ids
    assert_equal 0, topics("blocked").count
    assert_empty topics("ruby' OR 1=1").ids
  end

  test "publishes the latest visible rows and retains the last good build on failure" do
    execute("INSERT INTO repositories (id, topics) VALUES (1, ['ruby']), (2, ['ruby']), (3, ['ruby']), (4, ['ruby'])")
    rebuild
    execute(<<~SQL)
      INSERT INTO repositories (id, topics, private, status, _peerdb_is_deleted, _peerdb_version) VALUES
      (1, ['go'], false, NULL, 0, 10), (2, [], false, NULL, 1, 10),
      (3, ['ruby'], true, NULL, 0, 10), (4, ['ruby'], false, 'Removed', 0, 10)
    SQL
    assert_equal 4, topics.count
    rebuild
    assert_equal 0, topics.count
    assert_equal [1], topics("go").ids
    assert_equal 4, Integer(@client.query("SELECT count() AS n FROM topic_repositories_previous").first.fetch("n"))

    execute("TRUNCATE TABLE repositories")
    error = assert_raises(Faraday::Error) { rebuild }
    assert_includes error.response_body, "Empty topic rebuild"
    assert_equal [1], topics("go").ids

    execute("INSERT INTO repositories (id, topics) VALUES (5, ['rust'])")
    rebuild
    assert_equal [5], topics("rust").ids
    assert_equal "1", @client.query("SELECT toString(id) AS previous_id FROM topic_repositories_previous").first.fetch("previous_id")
  end
end
