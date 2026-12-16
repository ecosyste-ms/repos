class Api::V1::TopicsController < Api::V1::ApplicationController
  include TopicListing

  def index
    scope = Topic.where.not(name: Repository.blocked_topics).by_count

    @pagy, @topics = pagy(scope)
    expires_in 1.day, public: true
  end

  def show
    @topic = params[:id]
    if topic_enabled?("CLICKHOUSE_API_TOPICS") && !Repository.blocked_topics.include?(@topic)
      find_host if request.path_parameters[:host_id]
      load_topic(default: :id) unless performed?
    else
      @repositories = []
      @related_topics = []
      @pagy = Pagy.new(count: 0, page: 1)
    end
  end
end
