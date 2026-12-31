class Manifest < ApplicationRecord
  belongs_to :repository, optional: true
  belongs_to :tag, optional: true
  has_many :dependencies, dependent: :delete_all

  validate :repository_xor_tag

  scope :latest, -> { order("manifests.filepath, manifests.created_at DESC").select("DISTINCT on (manifests.filepath) *") }
  scope :ecosystem, ->(ecosystem) { where('lower(manifests.ecosystem) = ?', ecosystem.try(:downcase)) }
  scope :kind, ->(kind) { where(kind: kind) }

  def self.dependency_rows(ids)
    rows = ids.index_with { Set.new }
    Dependency.where(manifest_id: ids).pluck(:manifest_id, :package_name, :requirements, :kind, :direct).each do |id, *row|
      rows.fetch(id) << row
    end
    rows
  end

  def sync_dependencies(entries, source_repository_id, existing: nil)
    direct = kind == 'manifest'
    rows = entries.compact.filter_map do |dep|
      name = Dependency.package_name_for_import(dep[:name])
      [name, dep[:requirement], dep[:type], direct] if name
    end.to_set

    existing ||= dependencies.pluck(:package_name, :requirements, :kind, :direct)
    return false if existing.to_set == rows

    now = Time.current
    records = rows.map do |name, requirement, type, direct_dependency|
      {
        manifest_id: id, repository_id: source_repository_id, ecosystem: ecosystem,
        package_name: name, requirements: requirement, kind: type, direct: direct_dependency,
        created_at: now, updated_at: now
      }
    end
    transaction do
      Dependency.where(manifest_id: id).delete_all
      Dependency.insert_all(records) if records.any?
    end
    true
  end

  def repository_link
    if repository.present?
      repository.blob_url + filepath
    else
      tag.blob_url + filepath
    end
  end

  def lockfile?
    kind == 'lockfile'
  end

  def repository_xor_tag
    if repository_id.blank? && tag_id.blank?
      errors.add(:base, "Repository or Tag must be present")
    elsif repository_id.present? && tag_id.present?
      errors.add(:base, "Repository and Tag cannot both be present")
    end
  end
end
