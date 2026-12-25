module ImportanceHelper
  CRITICAL_REASONS = {
    "critical_package" => "Packages classifies a package from this repository as critical.",
    "top_package_usage" => "A package ranks in the top 1% for usage in its registry.",
    "multiple_distribution_families" => "At least two distribution families ship this project.",
    "distribution_and_high_attention" => "A distribution ships this project and it ranks in the top 1% for attention in its comparison group."
  }.freeze

  def repository_importance_visible?
    return @importance_visible if defined?(@importance_visible)

    @importance_visible = @repository.visible_for_listing?
  end

  def importance_labels(repository)
    @importance_labels ||= if @repositories
      labels = RepositoryImportance.labels(@repositories.map(&:id))
      labels.slice(*Repository.visible_for_listing.where(id: labels.keys).pluck(:id))
    else
      RepositoryImportance.labels([repository.id])
    end
    label = @importance_labels[repository.id]
    return unless label
    return unless @repositories || repository_importance_visible?

    badges = []
    badges << tag.span("Critical", class: "badge bg-primary") if label[:critical]
    if label[:tenths].positive?
      percent = number_with_precision(label[:tenths] / 10.0, precision: 1, strip_insignificant_zeros: true)
      badges << tag.span("Top #{percent}%", class: "badge bg-secondary")
    end
    link_to safe_join(badges, " "), repository_importance_path(repository.host, repository),
      class: "float-end ms-2 text-decoration-none", title: "Repository importance"
  end

  def importance_percent(value)
    return "Unranked" if value.nil?
    label = if value < 0.001
      "Top 0.001%"
    else
      number_to_percentage(value.round(3), precision: 3, significant: true, strip_insignificant_zeros: true)
    end
    tag.span(label, title: "#{value.to_d.to_s('F')}%")
  end
end
