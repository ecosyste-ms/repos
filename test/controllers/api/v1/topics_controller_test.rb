require 'test_helper'

class Api::V1::TopicsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = create(:host)
  end

  test "should get index of all topics" do
    Topic.create!(host: @host, name: 'javascript', repositories_count: 100)
    Topic.create!(host: @host, name: 'python', repositories_count: 50)

    get api_v1_topics_path
    assert_response :success

    data = JSON.parse(@response.body)
    assert data.is_a?(Array)
    assert data.length > 0
    assert_equal 'javascript', data.first['name']
  end

  test "should set cache headers for topics index" do
    get api_v1_topics_path
    assert_response :success
    
    # Should have long cache expiration
    assert_not_nil @response.headers['Cache-Control']
    assert_includes @response.headers['Cache-Control'], 'public'
    assert_includes @response.headers['Cache-Control'], 'max-age=86400' # 1 day
  end

  test "should handle non-existent topic gracefully" do
    get api_v1_topic_path('nonexistent-topic')
    assert_response :success
    
    data = JSON.parse(@response.body)
    assert data.key?('repositories')
    assert_equal [], data['repositories']
    assert data.key?('related_topics')
    assert_equal [], data['related_topics']
  end
end
