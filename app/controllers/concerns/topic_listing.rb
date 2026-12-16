module TopicListing
  def topic_enabled?(setting)
    topics = ENV[setting].to_s.split(",").map(&:strip)
    topics.include?("*") || topics.include?(@topic)
  end

  def show_html_topic(topic, host: false)
    @topic = topic
    unless topic_enabled?("CLICKHOUSE_HTML_TOPICS")
      return render plain: "Topic pages have been removed", status: :gone
    end

    return head :not_found if Repository.blocked_topics.include?(@topic)
    return head :not_found unless host || @topic.match?(TopicsController::VALID_TOPIC_PATTERN)

    find_host_by_id if host
    return if performed?

    load_topic(default: host ? :updated : :stars, synced: host)
    head :not_found if !performed? && @repositories.empty?
  end

  def load_topic(default:, synced: false)
    return head :bad_request if %i[page per_page].any? { |key| params.key?(key) && !params[key].is_a?(String) }

    response.cache_control.clear
    expires_in 1.minute, public: true, must_revalidate: true
    response.headers["CDN-Cache-Control"] = "max-age=60, must-revalidate"

    page = pagy_get_page({})
    limit = pagy_get_limit({})
    return head :bad_request unless page.positive? && limit.positive?

    lookup = ClickhouseTopics.new(@topic, host_id: @host&.id, synced: synced,
                                  fork: topic_boolean(:fork), archived: topic_boolean(:archived),
                                  created_after: params[:created_after], updated_after: params[:updated_after])
    @pagy = Pagy.new(count: lookup.count, page: page, limit: limit)
    @repositories = if @pagy.from.zero?
      []
    else
      lookup.repositories(page: page, per_page: limit, default: default, sort: params[:sort], order: params[:order])
    end
    @related_topics = @pagy.count.zero? ? [] : lookup.related
  rescue ClickhouseTopics::InvalidFilter
    head :bad_request
  rescue ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError => error
    Rails.error.report(error, handled: true)
    response.headers.delete("CDN-Cache-Control")
    no_store
    head :service_unavailable
  end

  def topic_boolean(key)
    return if params[key].blank?

    case params[key].to_s.downcase
    when "true", "1" then true
    when "false", "0" then false
    else raise ClickhouseTopics::InvalidFilter
    end
  end
end
