# Runs a criterion with check.type json_schema ("Check types", json_schema, in
# CRITERIA-FORMAT.md of dpp-criteria): the passport against JSON Schemas
# (draft 2020-12) of a third-party artifact set (ArtifactSet), and optionally
# whether the IRIs of its concept schemes that the passport uses are concepts
# of those schemes.
#
# The schemas describe the compressed serialization of EN 18223 (5.2), with
# the data elements as JSON members; a passport in the expanded full
# serialization (Annex A, an `elements` array) is not evaluated. Findings in
# the schemas listed under exclude_findings_of (a core schema whose header
# attributes other criteria check) are dropped. Each finding names the JSON
# Pointer of the value and, where the schema gives one under `message`, the
# message code of the publisher; the alternatives of an anyOf or oneOf count
# as one finding.
class JsonSchemaCheck
  Outcome = Struct.new(:skipped, :code, :messages, keyword_init: true)

  MAX_LISTED = 10

  def initialize(check, passport, artifacts_dir: Rails.configuration.x.dpplint.artifacts_dir)
    @check = check
    @passport = passport
    @artifacts_dir = artifacts_dir
  end

  def outcome
    if (reason = skip_reason)
      return Outcome.new(skipped: reason, code: "not_evaluated")
    end

    set = ArtifactSet.load(@check["artifacts"], @artifacts_dir)
    missing = applicable_schemas.reject { |id| set.schema(id) }
    if missing.any?
      return Outcome.new(skipped: "#{missing.join(', ')} is not part of artifact set #{set.id}", code: "not_evaluated")
    end

    messages = schema_messages(set)
    messages += vocabulary_messages(set) if @check["vocabularies"]
    Outcome.new(messages: messages)
  rescue ArtifactSet::Missing => e
    Outcome.new(skipped: e.message, code: "not_evaluated")
  end

  private

  def specifications = Array(@passport["contentSpecificationIds"]).grep(String)

  def skip_reason
    if @check["serialization"] == "compressed" && @passport["elements"].is_a?(Array)
      "the passport is in the expanded full serialization (EN 18223 Annex A); the schemas describe the " \
        "compressed serialization (5.2)"
    elsif !specifications.include?(@check["content_specification"])
      "contentSpecificationIds does not name #{@check['content_specification']}, the content specification " \
        "the schemas are for"
    end
  end

  def applicable_schemas
    Array(@check["schemas"]).select { |s| s["if_content_specification"].nil? || specifications.include?(s["if_content_specification"]) }
                            .map { |s| s["schema"] }
  end

  def schema_messages(set)
    excluded = Array(@check["exclude_findings_of"])
    findings = applicable_schemas.flat_map do |id|
      JSONSchemer.schema(set.schema(id), ref_resolver: set.ref_resolver, format: true).validate(@passport).to_a
    end
    findings.reject! { |e| excluded.include?(e.dig("root_schema", "$id")) }
    findings.uniq! { |e| [e.dig("root_schema", "$id"), e["data_pointer"], e["schema_pointer"], e["error"]] }
    grouped = findings.group_by { |e| [e.dig("root_schema", "$id"), e["data_pointer"], alternatives_of(e["schema_pointer"])] }
    grouped.values.map { |list| finding_message(list) }.uniq
  end

  # The schema pointer up to the anyOf or oneOf an error belongs to, so that
  # the errors of its alternatives form one finding; otherwise the pointer.
  def alternatives_of(pointer)
    pointer.to_s.sub(%r{/(anyOf|oneOf)/\d+(/.*)?\z}, '/\1')
  end

  def finding_message(errors)
    first = errors.first
    where = first["data_pointer"].to_s.empty? ? "(passport)" : first["data_pointer"]
    text = if errors.size > 1 || first["schema_pointer"].to_s.match?(%r{/(anyOf|oneOf)/\d+})
             "none of the alternatives holds: " + errors.map { |e| plain(e["error"]) }.uniq.join("; ")
           else
             plain(first["error"])
           end
    codes = errors.flat_map { |e| message_codes(e) }.uniq
    { severity: "violation", message: "#{where}: #{text}#{codes.any? ? " (#{codes.join(', ')})" : ''}" }
  end

  # json_schemer names the location in its message; the finding names it once.
  def plain(text) = text.to_s.sub(/\A(.*?)\bat (`[^`]*`|root) /, '\1').strip

  # The message codes for an error: for missing required members those of
  # the members, otherwise the nearest one at or above the schema location.
  def message_codes(error)
    missing = Array(error.dig("details", "missing_keys"))
    if error["type"] == "required" && missing.any?
      node = node_at(error["root_schema"], error["schema_pointer"])
      codes = missing.filter_map { |key| node.is_a?(Hash) && node.dig("properties", key, "message", "type") }
      return codes if codes.any?
    end
    [message_code(error["root_schema"], error["schema_pointer"])].compact
  end

  def pointer_parts(pointer) = pointer.to_s.split("/").drop(1).map { |p| p.gsub("~1", "/").gsub("~0", "~") }

  def node_at(root, pointer)
    pointer_parts(pointer).reduce(root) { |acc, key| acc.is_a?(Array) ? acc[key.to_i] : (acc.is_a?(Hash) ? acc[key] : nil) }
  end

  # The nearest `message` of the schema at or above the pointer:
  # { "type": "<code>" } in the schemas of the EU registry.
  def message_code(root, pointer)
    parts = pointer_parts(pointer)
    parts.size.downto(0) do |n|
      node = parts.first(n).reduce(root) { |acc, key| acc.is_a?(Array) ? acc[key.to_i] : (acc.is_a?(Hash) ? acc[key] : nil) }
      code = node.is_a?(Hash) && node["message"].is_a?(Hash) ? node["message"]["type"] : nil
      return code if code.is_a?(String)
    end
    nil
  end

  # Values that are IRIs <scheme>#<name> of a concept scheme of the set must be
  # concepts of that scheme. An IRI with a /vocabs/ path of a host of the set
  # whose scheme the set does not contain gives a warning.
  def vocabulary_messages(set)
    hosts = set.concepts.keys.map { |s| URI(s).host rescue nil }.compact.uniq
    unknown = []
    unknown_scheme = []
    each_string(@passport, "") do |value, pointer|
      scheme, hash, name = value.partition("#")
      next if hash.empty? || name.empty?

      if (concepts = set.concepts[scheme])
        unknown << "#{pointer} #{value}" unless concepts.include?(value)
      elsif scheme.include?("/vocabs/") && hosts.include?((URI(scheme).host rescue nil))
        unknown_scheme << "#{pointer} #{value}"
      end
    end
    messages = []
    messages << { severity: "violation", message: "not a concept of the vocabulary it names: #{listed(unknown)}" } if unknown.any?
    if unknown_scheme.any?
      messages << { severity: "warning", message: "vocabulary not part of artifact set #{set.id}: #{listed(unknown_scheme)}" }
    end
    messages
  end

  def each_string(node, pointer, &block)
    case node
    when String then yield node, pointer
    when Array then node.each_with_index { |v, i| each_string(v, "#{pointer}/#{i}", &block) }
    when Hash then node.each { |k, v| each_string(v, "#{pointer}/#{k.to_s.gsub('~', '~0').gsub('/', '~1')}", &block) }
    end
  end

  def listed(items)
    shown = items.first(MAX_LISTED).join(", ")
    items.size > MAX_LISTED ? "#{shown} and #{items.size - MAX_LISTED} more" : shown
  end
end
