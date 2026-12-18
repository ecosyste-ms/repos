json.extract! manifest, :ecosystem, :filepath, :sha, :kind, :created_at, :updated_at, :repository_link

dependencies = manifest.dependencies.map do |dependency|
  {
    id: dependency.id,
    package_name: dependency.package_name,
    ecosystem: dependency.ecosystem,
    requirements: dependency.requirements,
    direct: dependency.direct,
    kind: dependency.kind,
    optional: dependency.optional
  }
end
json.dependencies dependencies
