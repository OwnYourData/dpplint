# Runs a criterion with check.type registry ("Check types", registry, in
# CRITERIA-FORMAT.md of dpp-criteria): what the EU DPP registry requires of
# the passport it retrieves at the product identifier. `rule` selects one
# requirement:
#
# - content_specifications: contentSpecificationIds against the release
#   manifests of the artifact sets named under `artifacts` (layer, validity
#   period, compatible core releases, required and allowed subgroups);
# - redirects: at most max_redirects redirects, none from HTTPS to HTTP;
# - size: a response body of at most max_bytes bytes;
# - default_representation: without a representation parameter the answer
#   is a JSON object in the compressed serialization (no elements array);
#   HEAD that does not answer with 2xx gives a warning;
# - product_identifier: the identifier at `path` equals the product
#   identifier as requested.
#
# The retrieval rules use the same request for the passport that dpplint
# makes (Accept: application/json, cached by HttpResolver), so they add no
# request apart from HEAD.
class RegistryCheck
  # artifacts: the ids of the artifact sets whose release manifests the
  # passport was checked against (content_specifications).
  Outcome = Struct.new(:skipped, :code, :messages, :artifacts, keyword_init: true)

  RETRIEVAL = %w[redirects size default_representation product_identifier].freeze
  ACCEPT = "application/json".freeze

  def initialize(check, passport, product_id: nil, resolver: HttpResolver.new, now: Time.now.utc,
                 artifacts_dir: Rails.configuration.x.dpplint.artifacts_dir)
    @check = check
    @passport = passport
    @product_id = product_id
    @resolver = resolver
    @now = now
    @artifacts_dir = artifacts_dir
  end

  def outcome
    rule = @check["rule"]
    if RETRIEVAL.include?(rule) && @product_id.blank?
      return Outcome.new(skipped: "needs a product identifier", code: "not_evaluated")
    end

    case rule
    when "content_specifications" then content_specifications
    when "redirects" then retrieved { |res| Outcome.new(messages: redirect_messages(res)) }
    when "size" then retrieved { |res| Outcome.new(messages: size_messages(res)) }
    when "default_representation" then retrieved { |res| Outcome.new(messages: representation_messages(res)) }
    when "product_identifier" then Outcome.new(messages: identifier_messages)
    else Outcome.new(skipped: "rule #{rule} is not implemented in this version", code: "not_evaluated")
    end
  rescue ArtifactSet::Missing => e
    Outcome.new(skipped: e.message, code: "not_evaluated")
  end

  private

  def violation(text) = { severity: "violation", message: text }
  def warning(text) = { severity: "warning", message: text }

  def response = @response ||= @resolver.get(@product_id, accept: ACCEPT)

  # The answer at the product identifier; a retrieval that failed for another
  # reason than too many redirects leaves the rule not evaluated.
  def retrieved
    res = response
    if res.error && !(@check["rule"] == "redirects" && res.error.start_with?("more than"))
      return Outcome.new(skipped: "the passport could not be retrieved: #{res.error}", code: "not_evaluated")
    end

    yield res
  end

  def redirect_messages(res)
    chain = [@product_id] + Array(res.redirects)
    messages = []
    count = Array(res.redirects).size
    max = @check["max_redirects"]
    if res.error
      messages << violation("#{res.error}; the registry follows at most #{max}")
    elsif count > max
      messages << violation("#{count} redirects to the passport, the registry follows at most #{max}: #{chain.join(' -> ')}")
    end
    chain.each_cons(2) do |from, to|
      if URI(from).scheme == "https" && URI(to).scheme == "http"
        messages << violation("redirect from HTTPS to HTTP: #{from} -> #{to}")
      end
    rescue URI::InvalidURIError
      next
    end
    messages
  end

  def size_messages(res)
    bytes = res.body.to_s.bytesize
    max = @check["max_bytes"]
    bytes > max ? [violation("the passport has #{bytes} bytes, more than #{max}")] : []
  end

  def representation_messages(res)
    messages = []
    unless res.success?
      messages << violation("the product identifier answers HTTP #{res.status}")
      return messages
    end
    json = begin
      JSON.parse(res.body.to_s)
    rescue JSON::ParserError
      nil
    end
    if !json.is_a?(Hash)
      messages << violation("the answer without a representation parameter is not a JSON object (#{res.media_type.presence || 'no media type'})")
    elsif json["elements"].is_a?(Array)
      messages << violation("the answer without a representation parameter is the expanded full serialization " \
                            "(an elements array, EN 18223 Annex A), not the compressed serialization")
    end
    head = @resolver.head(@product_id)
    if head.error
      messages << warning("HEAD at the product identifier failed: #{head.error}")
    elsif !head.status.between?(200, 299)
      messages << warning("HEAD at the product identifier answers HTTP #{head.status}")
    end
    messages
  end

  def identifier_messages
    member = @check["path"].to_s.delete_prefix("$.")
    value = @passport.is_a?(Hash) ? @passport[member] : nil
    return [violation("#{@check['path']} is missing")] if value.nil?
    return [] if value == @product_id

    [violation("#{@check['path']} is #{value.to_s.inspect}, the passport was requested by #{@product_id.inspect}")]
  end

  def content_specifications
    sets = {}
    manifests = Array(@check["artifacts"]).each_with_object({}) do |id, h|
      set = ArtifactSet.load(id, @artifacts_dir)
      set.manifests.each_key { |release| sets[release] = set.id }
      h.merge!(set.manifests)
    end
    named = Array(@passport["contentSpecificationIds"]).grep(String)
    hosts = manifests.keys.map { |k| URI(k).host rescue nil }.compact.uniq
    known, other = named.partition { |id| manifests.key?(id) }
    messages = other.select { |id| hosts.include?((URI(id).host rescue nil)) }.map do |id|
      warning("#{id} is not a release in #{@check['artifacts'].join(', ')}; the registry rejects a release it does not " \
              "know or that is no longer active")
    end
    return Outcome.new(messages: messages) if known.empty?

    releases = known.map { |id| manifests[id] }
    messages += layer_messages(releases)
    messages += validity_messages(releases)
    Outcome.new(messages: messages, artifacts: known.map { |id| sets[id] }.uniq)
  end

  def layer_messages(releases)
    by_layer = releases.group_by { |m| m["layer"] }
    core = Array(by_layer["CORE"])
    products = Array(by_layer["PRODUCT_GROUP"])
    subgroups = Array(by_layer["SUB_PRODUCT_GROUP"])
    messages = []
    messages << violation("contentSpecificationIds names no core release") if core.empty?
    messages << violation("contentSpecificationIds names no product group release") if products.empty?
    by_layer.each { |layer, list| messages << violation("more than one #{layer.downcase.tr('_', ' ')} release: #{list.map { |m| m['id'] }.join(', ')}") if list.size > 1 }
    products.each do |product|
      compat = product["compatibility"] || {}
      if (range = compat["coreReleaseVersions"]) && core.any? && core.none? { |c| SemverRange.include?(range, c["releaseVersion"]) }
        messages << violation("#{product['id']} works with core releases #{range}, not #{core.map { |c| c['releaseVersion'] }.join(', ')}")
      end
      own = subgroups.select { |s| s["productGroup"] == product["productGroup"] }
      if compat["subProductGroupRequired"] && own.empty?
        messages << violation("#{product['id']} requires a subgroup release (#{Array(compat['allowedSubProductGroups']).join(', ')}); " \
                              "contentSpecificationIds names none")
      end
      own.each do |s|
        allowed = Array(compat["allowedSubProductGroups"])
        if allowed.any? && !allowed.include?(s["subProductGroup"])
          messages << violation("subgroup #{s['subProductGroup']} is not one of #{allowed.join(', ')} of #{product['id']}")
        end
        if (r = s.dig("compatibility", "productGroupReleaseVersions")) && !SemverRange.include?(r, product["releaseVersion"])
          messages << violation("#{s['id']} works with product group releases #{r}, not #{product['releaseVersion']}")
        end
      end
    end
    subgroups.reject { |s| products.any? { |p| p["productGroup"] == s["productGroup"] } }.each do |s|
      messages << violation("#{s['id']} is a subgroup of #{s['productGroup']}, whose product group release is not named")
    end
    messages
  end

  def validity_messages(releases)
    releases.filter_map do |m|
      from = time(m["validFrom"])
      to = time(m["validUntil"])
      if from && @now < from
        violation("#{m['id']} is valid only from #{m['validFrom']}")
      elsif to && @now > to
        violation("#{m['id']} was valid until #{m['validUntil']}")
      end
    end
  end

  def time(value)
    value.is_a?(String) ? Time.iso8601(value) : nil
  rescue ArgumentError
    nil
  end

  # Version ranges of the release manifests: comparisons joined by spaces,
  # e.g. ">=2.0.0 <3.0.0".
  module SemverRange
    def self.include?(range, version)
      v = parse(version)
      return false unless v

      range.to_s.split.all? do |part|
        m = part.match(/\A(>=|<=|>|<|=)?(\d+\.\d+\.\d+)\z/)
        next false unless m

        cmp = v <=> parse(m[2])
        case m[1]
        when ">=" then cmp >= 0
        when "<=" then cmp <= 0
        when ">" then cmp.positive?
        when "<" then cmp.negative?
        else cmp.zero?
        end
      end
    end

    def self.parse(version)
      m = version.to_s.match(/\A(\d+)\.(\d+)\.(\d+)\z/)
      m && m.captures.map(&:to_i)
    end
  end
end
