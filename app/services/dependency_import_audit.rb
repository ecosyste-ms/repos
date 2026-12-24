class DependencyImportAudit
  def initialize(repository)
    @repository = repository
  end

  def matches
    @repository.manifests.where(tag_id: nil).joins(:dependencies)
      .where(<<~SQL)
        strpos(dependencies.package_name, chr(10)) > 0
        OR (lower(dependencies.ecosystem) = 'go'
            AND manifests.filepath ~ '(^|/)go[.]sum$'
            AND dependencies.package_name ~ '^(#|//)')
        OR (lower(dependencies.ecosystem) = 'alpm'
            AND manifests.filepath ~ '(^|/)PKGBUILD$'
            AND dependencies.package_name LIKE '#%')
      SQL
      .group("manifests.id").order("manifests.id")
      .pluck("manifests.id", :filepath, :sha, Arel.sql("count(*)"))
      .map do |id, path, sha, count|
        { id: id, path: path, has_sha: sha.present?, declarations: count }
      end
  end
end
