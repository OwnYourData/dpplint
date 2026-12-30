# A third-party artifact set baked into the image (dpp-criteria artifacts/,
# "Artifact sets" in CRITERIA-FORMAT.md): its JSON Schemas by $id, the
# concepts and codes of its SKOS concept schemes, and its release manifests.
# docker/fetch_artifacts.rb puts each set into <artifacts_dir>/<id>/: the files
# unchanged, ARTIFACTS.yaml (the description from dpp-criteria) and LICENSE
# (the licence text).
#
# Vocabularies are the Turtle files in vocabularies/ (one merged file, as for
# release 1.0.0 of the EU registry) or in any vocabs/ folder (one file per
# vocabulary, as for release 2.0.0). Release manifests are the files named
# manifest.json; each has the id of a release (a content specification).
class ArtifactSet
  class Missing < StandardError; end

  SCHEMA_GLOB = "**/*.schema.json".freeze
  VOCABULARY_GLOBS = ["vocabularies/*.ttl", "**/vocabs/*.ttl"].freeze
  MANIFEST_GLOB = "**/manifest.json".freeze

  @cache = {}
  class << self
    def load(id, dir = Rails.configuration.x.dpplint.artifacts_dir)
      key = File.join(dir, id.to_s)
      @cache[key] ||= new(id, key)
    end

    def reset! = @cache.clear
  end

  attr_reader :id, :schemas, :concepts, :codes, :manifests

  def initialize(id, root)
    raise Missing, "artifact set #{id} is not part of this image" unless id.to_s.match?(/\A[a-z0-9]+(-[a-z0-9.]+)*\z/) && File.directory?(root)

    @id = id
    @schemas = Dir.glob(File.join(root, SCHEMA_GLOB)).sort.to_h do |f|
      doc = JSON.parse(File.read(f))
      [doc["$id"].to_s, doc]
    end
    @concepts = {}
    @codes = {}
    VOCABULARY_GLOBS.flat_map { |g| Dir.glob(File.join(root, g)) }.uniq.sort.each do |f|
      self.class.skos_concepts(File.read(f, encoding: "UTF-8")).each do |scheme, list|
        list.each do |concept|
          (@concepts[scheme] ||= Set.new) << concept[:iri]
          (@codes[scheme] ||= Set.new).merge(concept[:notations].map(&:downcase))
        end
      end
    end
    @manifests = Dir.glob(File.join(root, MANIFEST_GLOB)).sort.filter_map do |f|
      doc = JSON.parse(File.read(f))
      doc if doc.is_a?(Hash) && doc["id"].is_a?(String)
    end.to_h { |m| [m["id"], m] }
  end

  def schema(id) = @schemas[id]

  # Whether a value is a code (skos:notation) of a concept of the scheme,
  # compared without regard to case. nil if the set has no such scheme.
  def code?(scheme, value)
    list = @codes[scheme]
    list && list.include?(value.to_s.downcase)
  end

  # Resolves $ref within the set only: a $ref to anything else is an error.
  def ref_resolver
    ->(uri) { @schemas.fetch(uri.to_s.sub(/#.*\z/, "")) { raise Missing, "#{uri} is not part of artifact set #{@id}" } }
  end

  # The concepts of each concept scheme in a Turtle file: the subjects typed
  # skos:Concept with their skos:inScheme and skos:notation, with the prefixes
  # of the file. The vocabularies of an artifact set are written one statement
  # per subject, as in the files of the publisher; nothing else of the file is
  # read. Returns { scheme IRI => [{ iri:, notations: [...] }] }.
  def self.skos_concepts(text)
    prefixes = text.scan(/^\s*@prefix\s+([A-Za-z0-9_-]*):\s*<([^>]+)>\s*\.\s*$/).to_h
    expand = lambda do |term|
      next term[1..-2] if term.start_with?("<")

      prefix, local = term.split(":", 2)
      prefixes.key?(prefix) ? prefixes[prefix] + local.to_s : nil
    end
    statements(text).each_with_object({}) do |statement, h|
      next unless statement.strip =~ /\A(\S+)\s+a\s+(?:[^;]*?,\s*)?skos:Concept\s*[;,.]?/

      subject = expand.call(Regexp.last_match(1))
      next unless subject

      notations = statement.scan(/skos:notation\s+"((?:[^"\\]|\\.)*)"/).flatten
      statement.scan(/skos:inScheme\s+(<[^>]+>|[A-Za-z0-9_-]*:[A-Za-z0-9_.-]*)/).flatten.each do |s|
        scheme = expand.call(s)
        (h[scheme] ||= []) << { iri: subject, notations: notations } if scheme
      end
    end
  end

  # The statements of a Turtle file: split at a full stop that ends a line
  # outside a string literal. Comment lines are dropped.
  def self.statements(text)
    out = []
    current = +""
    in_long = false
    in_short = false
    text.each_line do |line|
      next if !in_long && !in_short && line.match?(/\A\s*#/)

      i = 0
      while i < line.size
        if in_long
          if line[i, 3] == '"""'
            in_long = false
            i += 3
            next
          end
        elsif in_short
          if line[i] == "\\"
            i += 2
            next
          end
          in_short = false if line[i] == '"'
        elsif line[i, 3] == '"""'
          in_long = true
          i += 3
          next
        elsif line[i] == '"'
          in_short = true
        end
        i += 1
      end
      current << line
      next if in_long || in_short
      next unless line.rstrip.end_with?(".")

      out << current
      current = +""
    end
    out << current unless current.strip.empty?
    out
  end
end
