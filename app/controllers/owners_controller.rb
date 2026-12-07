class OwnersController < ApplicationController
  before_action :find_host

  def index
    scope = @host.owners.order('repositories_count DESC')
    scope = scope.has_sponsors_listing if params[:has_sponsors_listing].present?
    @pagy, @owners = pagy_countless(scope)
    expires_in 1.day, public: true
  end

  def show
    max_page = 100
    if params[:page].to_i > max_page
      render plain: "Page limit exceeded (max #{max_page})", status: :bad_request
      return
    end

    @owner = params[:id]
    @owner_record = @host.owners.find_by('lower(login) = ?', @owner.downcase)
    raise ActiveRecord::RecordNotFound if @owner_record&.hidden?
    fresh_when(@owner_record, public: true) unless request.format.atom?
    scope = @host.repositories.owner(@owner).includes(:host)

    if params[:sort].present? || params[:order].present?
      scope = scope.order(*sanitize_orders(Repository.sortable_columns, model: Repository))
    else
      scope = scope.order('updated_at desc')
    end

    @pagy, @repositories = pagy_countless(scope)
    raise ActiveRecord::RecordNotFound if @repositories.length.zero?
    @feed_title = "#{@owner} repositories on #{@host}"
    if request.format.atom?
      feed_records = [@owner_record, *@repositories].compact
      last_modified = feed_records.filter_map(&:updated_at).max
      return unless stale?(etag: feed_records, last_modified: last_modified, public: true)
      render "repositories/feed"
    end
  end

  def subgroup
    max_page = 100
    if params[:page].to_i > max_page
      render plain: "Page limit exceeded (max #{max_page})", status: :bad_request
      return
    end

    parts = "#{params[:id]}/#{params[:subgroup]}".split('/')
    @owner = parts[0]
    @subgroups = parts[1..-1]

    @pagy, @repositories = pagy_countless(@host.repositories.subgroup(@owner, @subgroups.join('/')))
    raise ActiveRecord::RecordNotFound if @repositories.length.zero?
  end
end