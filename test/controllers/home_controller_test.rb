require 'test_helper'

class HomeControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = Host.create(name: 'GitHub', url: 'https://github.com', kind: 'github')
  end

  test 'renders index' do
    get root_path
    assert_response :success
    assert_template 'home/index'
  end

  test 'links and renders an atom feed of repository hosts' do
    @host.update!(repositories_count: 1, owners_count: 1)

    get root_path

    assert_response :success
    link = css_select('head link[rel="alternate"][type="application/atom+xml"]').sole

    get link['href']

    assert_response :success
    assert_equal 'application/atom+xml', response.media_type
    feed = Nokogiri::XML(response.body) { |config| config.strict }
    namespaces = { 'a' => 'http://www.w3.org/2005/Atom' }
    entries = feed.xpath('/a:feed/a:entry', namespaces)

    assert_equal ['Repository hosts'], feed.xpath('/a:feed/a:title', namespaces).map(&:text)
    assert_equal [@host.name], entries.map { |entry| entry.at_xpath('a:title', namespaces).text }
    assert_equal [host_url(@host.name)], entries.map { |entry| entry.at_xpath('a:id', namespaces).text }
  end
end