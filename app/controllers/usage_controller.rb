class UsageController < ApplicationController
  include RankedUsage

  MAX_PAGES = 100

  def index
    return ranked_index if UsageRankings.enabled?

    @ecosystems = PackageUsage.ecosystem_counts
    expires_in 1.day, public: true
  end

  def ecosystem
    @ecosystem = params[:ecosystem]
    return ranked_ecosystem if UsageRankings.enabled?

    @scope = PackageUsage.where(ecosystem: @ecosystem).select('ecosystem,name,dependents_count,package').order('dependents_count DESC')
    @pagy, @package_usages = pagy_countless(@scope, max_pages: MAX_PAGES)
    expires_in 1.day, public: true
  end

  def show
    if UsageRankings.enabled?
      raise ActiveRecord::RecordNotFound unless params[:ecosystem] == params[:ecosystem].downcase

      @package_usage = PackageUsage.new(ecosystem: params[:ecosystem], name: params[:name], package: nil)
      return show_repositories
    end

    @package_usage = PackageUsage.find_or_initialize_by(ecosystem: params[:ecosystem], name: params[:name])
    if @package_usage.new_record? && params[:ecosystem] != params[:ecosystem].downcase
      raise ActiveRecord::RecordNotFound
    end
    return show_repositories if UsageListing.enabled?(@package_usage.ecosystem)
    raise ActiveRecord::RecordNotFound if @package_usage.new_record?

    @scope = Dependency.with_available_repository.where(ecosystem: @package_usage.ecosystem, package_name: @package_usage.name).includes(:manifest, {repository: :host})
    @pagy, @dependencies = pagy_countless(@scope, max_pages: MAX_PAGES)
    fresh_when @package_usage, public: true
    return if performed?

    @declarations = @dependencies.group_by(&:repository).except(nil)
    @repositories = @declarations.keys
  end

  def show_repositories
    return listing_error(:bad_request) if UsageListing::FILTERS.any? { |key| params.key?(key) && !params[key].is_a?(String) }

    page = pagy_get_page({})
    limit = pagy_get_limit({})
    return listing_error(:bad_request) unless page.positive? && limit.positive? && page <= MAX_PAGES

    @pagy = Pagy::Countless.new(page: page, limit: limit, max_pages: MAX_PAGES)
    @listing = UsageListing.new(@package_usage, params).load(@pagy)
    @repositories = @listing.repositories
    response.headers["CDN-Cache-Control"] = "max-age=300, must-revalidate"
  rescue ClickhouseDependentRepositories::InvalidFilter
    listing_error(:bad_request)
  rescue ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError => error
    Rails.error.report(error, handled: true)
    listing_error(:service_unavailable)
  end

  def listing_error(status)
    response.cache_control.clear
    response.headers.delete("CDN-Cache-Control")
    no_store
    message = status == :bad_request ? "Invalid repository filters or page." : "Dependent repositories are temporarily unavailable. Please try again shortly."
    render plain: message, status: status
  end
end
