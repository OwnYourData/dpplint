# Runs a criterion with check.type json_schema ("Check types", json_schema, in
# CRITERIA-FORMAT.md of dpp-criteria): the passport against JSON Schemas
# (draft 2020-12) of a third-party artifact set (ArtifactSet), for the release
# whose content specification the passport names, and optionally whether its
# coded values are codes of their vocabularies (codes) or its IRIs of concept
# schemes are concepts of those schemes (vocabularies).
#
# The schemas describe the compressed serialization of EN 18223 (5.2), with
# the data elements as JSON members; a passport in the expanded full
# serialization (Annex A, an `elements` array) is not evaluated. Findings in
# the schemas listed under exclude_findings_of (a core schema whose header
# attributes other criteria check) are dropped. Each finding names the JSON
# Pointer of the value and, where the schema gives one, the message code of
# the publisher (under `message`, or under `errorMessage` keyed by the failing
# keyword); the alternatives of an anyOf or oneOf count as one finding.
class JsonSchemaCheck
  # artifacts: the id of the artifact set of the release the passport was
  # checked against, if it was checked.
  Outcome = Struct.new(:skipped, :code, :messages, :artifacts, keyword_init: true)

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

    set = ArtifactSet.load(@release["artifacts"], @artifacts_dir)
    missing = applicable_schemas.reject { |id| set.schema(id) }
    if missing.any?
      return Outcome.new(skipped: "#{missing.join(', ')} is not part of artifact set #{set.id}", code: "not_evaluated")
    end
    if (unknown = Array(@release["codes"]).map { |c| c["vocabulary"] }.uniq.reject { |v| set.codes.key?(v) }).any?
      return Outcome.new(skipped: "vocabulary #{unknown.join(', ')} is not part of artifact set #{set.id}", code: "not_evaluated")
    end
    if (bad = Array(@release["codes"]).map { |c| c["path"] }.reject { |p| CodePath.parse(p) }).any?
      return Outcome.new(skipped: "JSONPath #{bad.join(', ')} is not supported for codes", code: "not_evaluated")
    end

    messages = schema_messages(set)
    messages += code_messages(set)
    messages += vocabulary_messages(set) if @release["vocabularies"]
    Outcome.new(messages: messages, artifacts: [set.id])
  rescue ArtifactSet::Missing => e
    Outcome.new(skipped: e.message, code: "not_evaluated")
  end

  private

  def specifications = Array(@passport["contentSpecificationIds"]).grep(String)

  def releases = Array(@check["releases"])

  def skip_reason
    if @check["serialization"] == "compressed" && @passport["elements"].is_a?(Array)
      return "the passport is in the expanded full serialization (EN 18223 Annex A); the schemas describe the " \
             "compressed serialization (5.2)"
    end

    @release = releases.find { |r| specifications.include?(r["content_specification"]) }
    return if @release

    "contentSpecificationIds names none of #{releases.map { |r| r['content_specification'] }.join(', ')}, " \
      "the content specifications the schemas are for"
  end

  def applicable_schemas
    Array(@release["schemas"]).select { |s| s["if_content_specification"].nil? || specifications.include?(s["if_content_specification"]) }
                              .map { |s| s["schema"] }
  end

  def schema_messages(set)
    excluded = Array(@release["exclude_findings_of"])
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
  # the members, otherwise the one the schema gives for the failing keyword,
  # or the nearest one at or above the schema location.
  def message_codes(error)
    root = error["root_schema"]
    parts = pointer_parts(error["schema_pointer"])
    missing = Array(error.dig("details", "missing_keys"))
    if error["type"] == "required" && missing.any?
      node = node_at(root, parts)
      codes = missing.filter_map { |key| node.is_a?(Hash) && member_code(node.dig("properties", key)) }
      own = node.is_a?(Hash) && node["errorMessage"].is_a?(Hash) ? node["errorMessage"]["required"] : nil
      codes << own if codes.empty? && own.is_a?(String)
      return codes.uniq if codes.any?
    end
    [keyword_code(root, parts, error["type"]) || nearest_code(root, parts)].compact
  end

  # The code of a member schema: the one for its type, else the first it gives.
  def member_code(schema)
    return unless schema.is_a?(Hash)

    em = schema["errorMessage"]
    return em["type"] || em.values.grep(String).first if em.is_a?(Hash)

    schema.dig("message", "type")
  end

  # errorMessage of the schema that holds the failing keyword, keyed by the
  # keyword; a `false` subschema (if/else) is keyed "false". json_schemer
  # points either at that schema (with the keyword as error type) or at the
  # keyword itself.
  def keyword_code(root, parts, type)
    [[parts, type], [parts[0...-1], parts.last]].each do |owner_parts, keyword|
      next if keyword.nil? || owner_parts.nil?

      owner = node_at(root, owner_parts)
      em = owner.is_a?(Hash) ? owner["errorMessage"] : nil
      next unless em.is_a?(Hash)

      return em["false"] if %w[else then not].include?(keyword) && owner[keyword] == false && em["false"].is_a?(String)
      return em[keyword] if em[keyword].is_a?(String)
    end
    nil
  end

  def pointer_parts(pointer) = pointer.to_s.split("/").drop(1).map { |p| p.gsub("~1", "/").gsub("~0", "~") }

  def node_at(root, parts)
    parts.reduce(root) { |acc, key| acc.is_a?(Array) ? acc[key.to_i] : (acc.is_a?(Hash) ? acc[key] : nil) }
  end

  # The nearest code of the schema at or above the pointer: `message`
  # ({ "type": "<code>" }, release 1.0.0) or the code for `type` under
  # `errorMessage` (release 2.0.0).
  def nearest_code(root, parts)
    parts.size.downto(0) do |n|
      node = node_at(root, parts.first(n))
      next unless node.is_a?(Hash)

      code = node["message"].is_a?(Hash) ? node["message"]["type"] : nil
      code ||= node["errorMessage"]["type"] if node["errorMessage"].is_a?(Hash)
      return code if code.is_a?(String)
    end
    nil
  end

  # Values at the paths of `codes` must be codes (skos:notation) of a concept
  # of their vocabulary, compared without regard to case.
  def code_messages(set)
    Array(@release["codes"]).flat_map do |entry|
      wrong = CodePath.parse(entry["path"]).values(@passport).filter_map do |pointer, value|
        next "#{pointer} #{value.inspect}" unless value.is_a?(String)

        "#{pointer} #{value}" unless set.code?(entry["vocabulary"], value)
      end
      next [] if wrong.empty?

      code = entry["code"] ? " (#{entry['code']})" : ""
      [{ severity: "violation", message: "not a code of #{entry['vocabulary']}: #{listed(wrong)}#{code}" }]
    end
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
    when Hash then node.each { |k, v| each_string(v, "#{pointer}/#{CodePath.escape(k)}", &block) }
    end
  end

  def listed(items)
    shown = items.first(MAX_LISTED).join(", ")
    items.size > MAX_LISTED ? "#{shown} and #{items.size - MAX_LISTED} more" : shown
  end

  # The JSONPaths of `codes` (RFC 9535, a subset): `$.<member>` or
  # `$..<member>` (the member at any depth), then `[*]` (every item of an
  # array) and `.<member>` segments, e.g. `$.batteryChemistry[*].value`.
  # values yields [JSON Pointer, value] for every node the path selects.
  class CodePath
    MEMBER = /[A-Za-z_][A-Za-z0-9_]*/
    SEGMENT = /\G(?:\.(#{MEMBER})|\[\*\])/

    def self.parse(path)
      m = path.to_s.match(/\A\$(\.\.?)(#{MEMBER})/)
      return unless m

      steps = [[m[1] == ".." ? :descendant : :child, m[2]]]
      rest = m.post_match
      pos = 0
      while pos < rest.size
        seg = rest.match(SEGMENT, pos)
        return unless seg && seg.begin(0) == pos

        steps << (seg[1] ? [:child, seg[1]] : [:items])
        pos = seg.end(0)
      end
      new(steps)
    end

    def self.escape(key) = key.to_s.gsub("~", "~0").gsub("/", "~1")

    def initialize(steps)
      @steps = steps
    end

    def values(doc)
      @steps.reduce([["", doc]]) do |nodes, (kind, name)|
        nodes.flat_map do |pointer, node|
          case kind
          when :child then node.is_a?(Hash) && node.key?(name) ? [["#{pointer}/#{self.class.escape(name)}", node[name]]] : []
          when :items then node.is_a?(Array) ? node.each_with_index.map { |v, i| ["#{pointer}/#{i}", v] } : []
          when :descendant then descendants(pointer, node, name)
          end
        end
      end
    end

    private

    def descendants(pointer, node, name)
      case node
      when Hash
        own = node.key?(name) ? [["#{pointer}/#{self.class.escape(name)}", node[name]]] : []
        own + node.flat_map { |k, v| descendants("#{pointer}/#{self.class.escape(k)}", v, name) }
      when Array then node.each_with_index.flat_map { |v, i| descendants("#{pointer}/#{i}", v, name) }
      else []
      end
    end
  end
end
