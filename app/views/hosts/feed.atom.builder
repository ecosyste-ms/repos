xml.instruct!
xml.feed(xmlns: "http://www.w3.org/2005/Atom") do
  feed_url = feed_listing_url(format: :atom)
  xml.id feed_url
  xml.title @feed_title
  xml.updated (@hosts.map(&:updated_at).max || Time.at(0)).utc.iso8601
  xml.author { xml.name "ecosyste.ms" }
  xml.link rel: "self", href: feed_url, type: "application/atom+xml"
  xml.link rel: "alternate", href: feed_listing_url, type: "text/html"

  @hosts.each do |host|
    url = host_url(host.name, format: nil)
    xml.entry do
      xml.id url
      xml.title host.name
      xml.link href: url
      xml.updated host.updated_at.utc.iso8601
      xml.summary "#{number_with_delimiter(host.repositories_count)} #{Repository.model_name.human(count: host.repositories_count)}"
    end
  end
end
