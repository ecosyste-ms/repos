xml.instruct!
xml.feed(xmlns: "http://www.w3.org/2005/Atom") do
  feed_url = feed_listing_url(format: :atom)
  xml.id feed_url
  xml.title @feed_title
  xml.updated (@repositories.map(&:updated_at).compact.max || Time.at(0)).utc.iso8601
  xml.author { xml.name "ecosyste.ms" }
  xml.link rel: "self", href: feed_url, type: "application/atom+xml"
  xml.link rel: "alternate", href: feed_listing_url, type: "text/html"

  @repositories.each do |repository|
    url = host_repository_url(repository.host, repository.full_name, format: nil)
    xml.entry do
      xml.id url
      xml.title repository.full_name
      xml.link href: url
      xml.updated (repository.updated_at || repository.created_at || Time.at(0)).utc.iso8601
      xml.published repository.created_at.utc.iso8601 if repository.created_at
      xml.summary repository.description if repository.description.present?
    end
  end
end
