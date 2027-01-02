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

  test 'French browsers get French by default and English when translations are disabled' do
    previous = ENV.delete('DISABLE_TRANSLATIONS')
    headers = { 'Accept-Language' => 'fr-FR,fr;q=0.9' }
    get root_path, headers: headers
    assert_response :success
    assert_select 'p.card-text', text: 'Hôtes'

    ENV['DISABLE_TRANSLATIONS'] = 'true'
    get root_path, headers: headers
    assert_response :success
    assert_select 'p.card-text', text: 'Hosts'
  ensure
    ENV['DISABLE_TRANSLATIONS'] = previous
    I18n.locale = I18n.default_locale
  end
end
