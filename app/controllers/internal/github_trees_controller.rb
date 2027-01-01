class Internal::GithubTreesController < ActionController::API
  def show
    response.headers["Cache-Control"] = "no-store"
    key = ENV["PARSER_TREE_SECRET"].presence
    timestamp, signature = request.headers["X-Tree-Signature"].to_s.split(":", 2)
    return head :not_found unless key && (Time.now.to_i - timestamp.to_i).abs <= 5.minutes

    expected = OpenSSL::HMAC.hexdigest("SHA256", key, "tree:#{params[:id]}:#{timestamp}")
    return head :not_found unless ActiveSupport::SecurityUtils.secure_compare(expected, signature.to_s)

    repo = Repository.visible_for_listing.find_by(id: params[:id])
    return head :not_found unless repo && repo.host.kind.casecmp?("github")

    tree = repo.host.host_instance.dependency_tree(repo)
    return head :unprocessable_entity unless tree

    render json: tree.merge(url: repo.download_url)
  end
end
