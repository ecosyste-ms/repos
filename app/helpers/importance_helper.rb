module ImportanceHelper
  CRITICAL_REASONS = {
    "critical_package" => "Packages classifies a package from this repository as critical.",
    "top_package_usage" => "A package ranks in the top 1% for usage in its registry.",
    "multiple_distribution_families" => "At least two distribution families ship this project.",
    "distribution_and_high_attention" => "A distribution ships this project and it ranks in the top 1% for attention in its comparison group."
  }.freeze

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
