require "test_helper"

class ImportanceControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = create(:github_host)
    @repo = create(:github_repository, host: @host, private: false)
    @path = repository_importance_path(@host, @repo)
    @row = { "repository_id" => @repo.id.to_s, "critical" => 1, "interesting" => 1, "top_one" => 0,
      "reasons" => 5, "attention_percent" => 0.001, "package_percent" => nil,
      "score_rank" => "4000000", "observed" => "2026-12-25" }
    @client = mock
    ClickhouseClient.stubs(:from_env).returns(@client)
  end

  test "rankings link to visible repository details and the next page" do
    hidden = create(:repository, private: true)
    @client.expects(:query).returns([@row.merge("repository_id" => hidden.id.to_s), @row, @row])
    get importance_path(per_page: 2)
    assert_response :success
    assert_select "tbody tr", count: 1
    assert_select "tbody a[href=?]", @path, text: @repo.full_name
    assert_select "tbody td:first-child", text: "2"
    assert_select "td", text: "0.001%"
    assert_select "td", text: "Unranked"
    assert_select ".pagination a", text: "2" do |links|
      uri = URI.parse(links.first["href"])
      assert_equal importance_path, uri.path
      assert_equal({ "page" => "2", "per_page" => "2" }, Rack::Utils.parse_query(uri.query))
    end
  end

  test "breakdown explains critical reasons and links to the API and repository" do
    @client.expects(:query).returns([@row.merge("package_percent" => 0)])
    get @path
    assert_response :success
    assert_select "a[href=?]", api_v1_repository_importance_path(@host, @repo)
    assert_select "a[href=?]", host_repository_path(@host, @repo)
    assert_select "li", text: /two distribution families/
    assert_select "li", text: /classifies a package/
    assert_select "dd", text: "Top 0.001%"
    assert_select "dd", text: /top 1%/, count: 0
  end

  test "tiny percentages keep their precision on hover" do
    @client.expects(:query).returns([@row.merge("attention_percent" => 0.0000699, "package_percent" => 0.00625)])
    get importance_path
    assert_select "td span[title='0.00625%']", text: "0.006%"
    assert_select "td span[title='0.0000699%']", text: "Top 0.001%"
  end

  test "interesting repositories can also rank in the global top one percent" do
    @client.expects(:query).returns([@row.merge("critical" => 0, "reasons" => 0, "top_one" => 1, "score_rank" => "90")])
    get @path
    assert_response :success
    assert_select "dd", text: /top 1%/
    assert_select "p", text: /qualifies as interesting/
    assert_select "h2", text: /critical/, count: 0
  end

  test "renames stay on HTML and missing snapshot entries have no classification" do
    @repo.update!(full_name: "org/renamed")
    get @path
    assert_redirected_to repository_importance_path(@host, @repo)
    @client.expects(:query).returns([])
    follow_redirect!
    assert_response :success
    assert_select "p", text: /no entry/
    @repo.update!(private: true)
    get @path
    assert_response :not_found
  end

  test "invalid pages and unavailable snapshots render HTML errors" do
    get importance_path(page: 101)
    assert_response :bad_request
    @client.expects(:query).raises(ClickhouseClient::Error)
    get importance_path
    assert_response :service_unavailable
    assert_select "p", text: /temporarily unavailable/
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]
  end
end
