class DependencyImportAudit
  def initialize(repository)
    @repository = repository
  end

  def matches
    # Keep the lookup on manifest_id even for repositories with thousands of manifests.
    counts = <<~SQL
      JOIN LATERAL (
        SELECT count(*) AS declarations
        FROM dependencies
        WHERE dependencies.manifest_id = manifests.id
          AND (strpos(dependencies.package_name, chr(10)) > 0
            OR (lower(dependencies.ecosystem) = 'go'
                AND manifests.filepath ~ '(^|/)go[.]sum$'
                AND dependencies.package_name ~ '^(#|//)')
            OR (lower(dependencies.ecosystem) = 'alpm'
                AND manifests.filepath ~ '(^|/)PKGBUILD$'
                AND dependencies.package_name LIKE '#%'))
        HAVING count(*) > 0
      ) suspects ON true
    SQL

    @repository.manifests.where(tag_id: nil).joins(counts)
      .pluck(:id, :filepath, :sha, Arel.sql("suspects.declarations"))
      .sort_by(&:first)
      .map do |id, path, sha, count|
        { id: id, path: path, has_sha: sha.present?, declarations: count }
      end
  end
end
