module RankedUsage
  def ranked_index
    with_rankings { @ecosystems = UsageRankings.new.counts.to_a }
  end

  def ranked_ecosystem(fallback_sort: false)
    if %i[page per_page sort].any? { |key| params.key?(key) && !params[key].is_a?(String) }
      return ranking_error(:bad_request)
    end

    @sort = params[:sort].presence || "dependents"
    @sort = "dependents" if fallback_sort && !UsageRankings::SORTS.key?(@sort)
    page = pagy_get_page({})
    limit = pagy_get_limit({})
    return ranking_error(:bad_request) unless UsageRankings::SORTS.key?(@sort) && page.positive? && limit.positive?

    with_rankings do
      rankings = UsageRankings.new
      count = rankings.counts.fetch(@ecosystem, 0)
      pagy = Pagy.new(count: count, limit: limit, page: page, max_pages: [count, 1].max)
      @package_usages = rankings.packages(@ecosystem, pagy, @sort)
      @pagy = pagy
    end
  end

  def with_rankings
    response.cache_control.clear
    expires_in 5.minutes, public: true, must_revalidate: true
    response.headers["CDN-Cache-Control"] = "max-age=300, must-revalidate"
    yield
  rescue ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError => error
    Rails.error.report(error, handled: true)
    ranking_error(:service_unavailable)
  end

  def ranking_error(status)
    response.cache_control.clear
    response.headers.delete("CDN-Cache-Control")
    no_store
    message = status == :bad_request ? "Invalid sort or page." : "Usage rankings are temporarily unavailable."
    if request.format.json?
      render json: { error: message }, status: status
    else
      render plain: message, status: status
    end
  end
end
