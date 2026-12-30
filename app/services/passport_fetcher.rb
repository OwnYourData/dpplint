# Retrieves the passport for a product identifier as JSON.
#
# The passport is requested with Accept: application/json. If the answer is a
# compact JWS, its payload is the passport. Otherwise the identifier is also
# requested with the JOSE media types of VC-JOSE-COSE; a JWS delivered that
# way is kept for the integrity check (DPP-SEC-002), as are the bytes of the
# JSON answer (compared with the payloadHash of the passport DID).
#
# If the JSON answer is not the expanded full serialization (no `elements`
# array, EN 18223 Annex A), the identifier is also requested with the query
# flag representation=full (EN 18222 8.1: without it a service answers in the
# compressed representation). A full serialization delivered that way is kept
# as `full` (JSON and bytes) for the checks that need it (integrity binding,
# related resources, elementIds). If no JWS comes without the flag, the JWS is
# requested with it as well.
#
# If the time limit of the check is reached while the passport is retrieved,
# the retrieval reports that as its error. If it is reached during the JWS
# request, the passport is kept and `jws_unchecked` says why there is no JWS.
class PassportFetcher
  Result = Struct.new(:json, :info, :jws, :jws_only, :raw, :jws_unchecked, :full, keyword_init: true)
  # The passport in the expanded full serialization: JSON and bytes as delivered.
  Full = Struct.new(:json, :raw, :url, keyword_init: true)

  def initialize(resolver = HttpResolver.new)
    @resolver = resolver
  end

  def fetch(product_id)
    info = { productId: product_id, url: product_id, status: nil, contentType: nil, httpVersion: nil }
    res = @resolver.get(product_id, accept: "application/json")
    info.merge!(url: res.url, status: res.status, contentType: res.content_type, httpVersion: res.http_version)
    return Result.new(info: info.merge(error: res.error)) if res.error
    return Result.new(info: info.merge(error: "retrieval returned HTTP #{res.status}")) unless res.success?

    if (jws = jws_from(res))
      return Result.new(info: info.merge(error: "JWS payload is not a JSON object")) unless jws.payload.is_a?(Hash)

      return Result.new(json: jws.payload, jws: jws, jws_only: true, info: info.merge(securedAs: "jws"))
    end

    json = JSON.parse(res.body)
    return Result.new(info: info.merge(error: "response is not a JSON object")) unless json.is_a?(Hash)

    full, full_url = full_representation(product_id, json)
    info = info.merge(fullRepresentation: full.url) if full
    jws, unchecked = secured(product_id)
    jws, unchecked = secured(full_url) if jws.nil? && unchecked.nil? && full_url
    Result.new(json: json, raw: res.body.to_s.b, jws: jws, jws_only: false, jws_unchecked: unchecked, full: full,
               info: jws ? info.merge(securedAs: "json and jws") : info)
  rescue JSON::ParserError
    Result.new(info: info.merge(error: "response is not JSON"))
  rescue CheckDeadline::Reached => e
    Result.new(info: info.merge(error: "not retrieved: #{e.message}"))
  end

  private

  def jws_from(res)
    return unless Jws::MEDIA_TYPES.include?(res.media_type) || res.body.to_s.lstrip.start_with?("eyJ")

    Jws.parse(res.body)
  end

  # [Full or nil, URL with representation=full or nil]. Nothing is requested if
  # the passport is already in the full serialization; a time limit reached
  # here leaves the passport without its full serialization.
  def full_representation(product_id, json)
    return [nil, nil] if json["elements"].is_a?(Array)

    url = ProofCheck.full_representation(product_id)
    return [nil, nil] if url == product_id

    res = @resolver.get(url, accept: "application/json")
    return [nil, url] unless res.success?

    full = JSON.parse(res.body)
    [full.is_a?(Hash) && full["elements"].is_a?(Array) ? Full.new(json: full, raw: res.body.to_s.b, url: url) : nil, url]
  rescue JSON::ParserError
    [nil, url]
  rescue CheckDeadline::Reached
    [nil, nil]
  end

  # [JWS or nil, reason why it was not requested or nil]
  def secured(url)
    res = @resolver.get(url, accept: Jws::ACCEPT)
    [res.success? ? jws_from(res) : nil, nil]
  rescue CheckDeadline::Reached => e
    [nil, "the passport was not requested as JWS: #{e.message}"]
  end
end
