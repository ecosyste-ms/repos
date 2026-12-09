require 'test_helper'

class HostsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = Host.create(name: 'GitHub', url: 'https://github.com', kind: 'github')
    # Create a repository with topics for testing topic routes
    @repo = @host.repositories.create!(
      full_name: 'test/repo',
      owner: 'test',
      created_at: Time.now,
      updated_at: Time.now,
      last_synced_at: Time.now,
      topics: ['ruby', 'Node.js', 'HTML/CSS', 'some/ip']
    )
  end

  test 'get a host' do
    get host_path(id: @host.name)
    assert_response :success
    assert_template 'hosts/show', file: 'hosts/show.html.erb'
  end

  test 'topic route with simple topic' do
    skip "TODO(DB_PERF): hosts#topic disabled 2026-01-10"
    get topic_host_path(id: @host.name, topic: 'ruby')
    assert_response :success
    assert_equal 'hosts', controller.controller_name
    assert_equal 'topic', controller.action_name
  end

  test 'topic route with topic containing dots' do
    skip "TODO(DB_PERF): hosts#topic disabled 2026-01-10"
    get topic_host_path(id: @host.name, topic: 'Node.js')
    assert_response :success
    assert_equal 'hosts', controller.controller_name
    assert_equal 'topic', controller.action_name
    assert_equal 'Node.js', controller.params[:topic]
  end

  test 'topic route with topic containing forward slashes' do
    skip "TODO(DB_PERF): hosts#topic disabled 2026-01-10"
    get topic_host_path(id: @host.name, topic: 'HTML/CSS')
    assert_response :success
    assert_equal 'hosts', controller.controller_name
    assert_equal 'topic', controller.action_name
    assert_equal 'HTML/CSS', controller.params[:topic]
  end

  test 'topic route with complex topic' do
    skip "TODO(DB_PERF): hosts#topic disabled 2026-01-10"
    get topic_host_path(id: @host.name, topic: 'some/ip')
    assert_response :success
    assert_equal 'hosts', controller.controller_name
    assert_equal 'topic', controller.action_name
    assert_equal 'some/ip', controller.params[:topic]
  end

  test 'repository route does not match topic route' do
    # This URL should go to repositories#show, not hosts#topic
    get "/hosts/#{@host.name}/repositories/FAvO%2Fwera"
    assert_equal 'repositories', controller.controller_name
    assert_equal 'show', controller.action_name
    assert_equal 'FAvO/wera', controller.params[:id]
  end

  test 'repository route with encoded slash does not match topic route' do
    get "/hosts/#{@host.name}/repositories/randzellcura%2Fcapstone1"
    assert_equal 'repositories', controller.controller_name
    assert_equal 'show', controller.action_name
    assert_equal 'randzellcura/capstone1', controller.params[:id]
  end

  test 'repository dependencies route does not match topic route' do
    get "/hosts/#{@host.name}/repositories/ackheron%2Fmedium/dependencies"
    assert_equal 'repositories', controller.controller_name
    assert_equal 'dependencies', controller.action_name
    assert_equal 'ackheron/medium', controller.params[:id]
  end

  test 'repository releases route does not match topic route' do
    get "/hosts/#{@host.name}/repositories/FAvO%2Fwera/releases"
    assert_equal 'repositories', controller.controller_name
    assert_equal 'releases', controller.action_name
    assert_equal 'FAvO/wera', controller.params[:id]
  end

  test 'topics index excludes blocked topics' do
    Topic.create!(host: @host, name: 'malwarebytes-unlocked-version', repositories_count: 10)
    Topic.create!(host: @host, name: 'good-topic', repositories_count: 5)

    ENV['BLOCKED_TOPICS'] = 'malwarebytes-unlocked-version,premiere-crack-2023'

    get topics_host_path(id: @host.name)
    assert_response :success

    topic_names = assigns(:topics).map(&:name)
    assert_not_includes topic_names, 'malwarebytes-unlocked-version'
    assert_not_includes topic_names, 'premiere-crack-2023'
    assert_includes topic_names, 'good-topic'

    ENV.delete('BLOCKED_TOPICS')
  end

  test 'blocked topic page returns 404' do
    skip "TODO(DB_PERF): hosts#topic disabled 2026-01-10"
    blocked_repo = @host.repositories.create!(
      full_name: 'test/blocked',
      owner: 'test',
      created_at: Time.now,
      updated_at: Time.now,
      last_synced_at: Time.now,
      topics: ['download-free-dxo-photolab']
    )
    ENV['BLOCKED_TOPICS'] = 'download-free-dxo-photolab'

    get topic_host_path(id: @host.name, topic: 'download-free-dxo-photolab')
    assert_response :not_found

    ENV.delete('BLOCKED_TOPICS')
  end

  test 'non-blocked topic page returns success' do
    skip "TODO(DB_PERF): hosts#topic disabled 2026-01-10"
    get topic_host_path(id: @host.name, topic: 'ruby')
    assert_response :success
  end

  test 'redirects from domain to canonical host name' do
    get host_path(id: 'github.com')
    assert_response :moved_permanently
    assert_redirected_to host_path(id: @host.name)
  end

  test 'redirects from domain preserves query parameters' do
    get host_path(id: 'github.com'), params: { sort: 'stars' }
    assert_response :moved_permanently
    assert_redirected_to host_path(id: @host.name, sort: 'stars')
  end

  test 'no sort dropdown offered on host pages' do
    other = Host.create(name: 'Codeberg', url: 'https://codeberg.org', kind: 'gitea')
    [@host, other].each do |host|
      get host_path(id: host.name)
      assert_response :success
      assert_no_match(/dropdown-toggle/, response.body)
    end
  end

  test 'unindexed sort falls back to full_name' do
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('repositories') }
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
      get host_path(id: @host.name), params: { sort: 'stargazers_count' }
    end
    assert_response :success
    repo_query = queries.find { |q| q =~ /ORDER BY/i }
    assert_match(/lower\(repositories\.full_name\) DESC/i, repo_query)
    refute_match(/NULLS LAST/i, repo_query)
  end

  test 'no sort defaults to full_name ascending' do
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('repositories') }
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
      get host_path(id: @host.name)
    end
    assert_response :success
    repo_query = queries.find { |q| q =~ /ORDER BY/i }
    assert_match(/lower\(repositories\.full_name\) ASC/i, repo_query)
  end

  test 'full name sort uses indexed case insensitive expression' do
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('repositories') }
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
      get host_path(id: @host.name), params: { sort: 'full_name', order: 'asc' }
    end
    assert_response :success
    repo_query = queries.find { |q| q =~ /ORDER BY/i }
    assert_match(/lower\(repositories\.full_name\) ASC/i, repo_query)
    refute_match(/NULLS LAST/i, repo_query)
  end

  test 'get a host with pagination parameters' do
    get host_path(id: @host.name), params: { page: 2, per_page: 10 }
    assert_response :success
    assert_template 'hosts/show'
  end

  test 'get a host with high page number returns bad request' do
    get host_path(id: @host.name), params: { page: 9999 }
    assert_response :bad_request
  end

  test 'links and renders an atom feed of host repositories without pagination params' do
    @repo.update!(description: 'A test repository')

    get host_path(id: @host.name), params: { page: 1, per_page: 10 }

    assert_response :success
    link = css_select('head link[rel="alternate"][type="application/atom+xml"]').sole
    assert_not_includes link['href'], 'page='
    assert_not_includes link['href'], 'per_page='

    get link['href']

    assert_response :success
    assert_equal 'application/atom+xml', response.media_type
    feed = Nokogiri::XML(response.body) { |config| config.strict }
    namespaces = { 'a' => 'http://www.w3.org/2005/Atom' }
    entries = feed.xpath('/a:feed/a:entry', namespaces)

    assert_equal ['GitHub repositories'], feed.xpath('/a:feed/a:title', namespaces).map(&:text)
    assert_equal [@repo.full_name], entries.map { |entry| entry.at_xpath('a:title', namespaces).text }
    assert_equal [@repo.description], entries.map { |entry| entry.at_xpath('a:summary', namespaces).text }
  end
end
