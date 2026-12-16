class TopicsController < ApplicationController
  include TopicListing

  VALID_TOPIC_PATTERN = %r{\A[[:alnum:]][[:alnum:]_.+#/-]*\z}

  def index
    if params[:host_id]
      @host = Host.find_by_name(params[:host_id])
      scope = @host.topics.where.not(name: Repository.blocked_topics).by_count
    else
      scope = Topic.where.not(name: Repository.blocked_topics).by_count
    end

    @pagy, @topics = pagy(scope)
    expires_in 1.day, public: true
  end

  def show
    show_html_topic(params[:id])
  end
end
